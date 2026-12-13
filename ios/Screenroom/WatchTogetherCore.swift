import Foundation

// Watch together: two or more iPhones / iPads playing the same film file in step, each with its own headphones (so
// each keeps Spatial Audio). Nothing but small timing messages goes between them, so it works without Wi-Fi or the
// internet (on a plane): the films are already on each device.
//
// This file is the timing only (Foundation, no iOS): who leads, the shared clock, and how a device that has drifted
// gets back in step. WatchTogether.swift carries the messages between devices (Multipeer Connectivity) and connects
// it to the players; ios/WatchTogetherSim runs it against simulated devices in the automated check.
//
// How it works:
// • One device hosts (the one that started it); the others follow it. Play, pause, seek and skip on any device go to
//   the host, which does them; the others follow what the host's film does.
// • The followers work out the difference between their clock and the host's from a ping now and then (the reply
//   that came back quickest gives the truest difference), so "the host was at 1:02:03.40 at host-time X" means the
//   same moment on every device, however long the message took to arrive.
// • A follower that is a little ahead or behind plays a touch slower or faster (up to 3%, pitch kept) until it's
//   back in step; one that's far off (or was paused) jumps to where the host is, a moment ahead to allow for the
//   jump itself (learnt from how long its jumps take).

/// What the timing needs from a player (Apple's engine or mpv's).
protocol WTPlayer: AnyObject {
    /// Where the film is now, in seconds (nil before it's loaded).
    var wtPosition: Double? { get }
    /// Actually playing (not paused, not waiting for the file).
    var wtAdvancing: Bool { get }
    /// Busy getting somewhere (a jump or a new file): not worth measuring until it's done.
    var wtBusy: Bool { get }
    /// The film's fingerprint (the same file on another device has the same one); nil until it's worked out.
    var wtFingerprint: String? { get }
    var wtTitle: String { get }
    func wtPlay()
    func wtPause()
    func wtSeek(to seconds: Double, thenPlay: Bool)
    /// 1 = normal speed; a little above or below to catch up or fall back (the pitch stays put).
    func wtSetRate(_ rate: Double)
    /// The host doing what someone asked for: "play", "pause", "seek" (to v seconds), "skip" (by v seconds), "next".
    func wtHostCommand(_ command: String, _ value: Double)
    /// A follower: the host went on to another file (the next episode). Find it in this device's own queue and play
    /// it; false when it isn't there.
    func wtFollow(fingerprint: String, title: String) -> Bool
}

final class WTEngine {
    enum Role: Equatable { case idle, host, guest }

    struct Params {
        var tick = 0.25              // how often tick() runs (the device's timer)
        var pingFast = 0.5           // pings while the clocks are first being compared
        var pingSlow = 2.0           // and after that
        var pingWindow = 16          // the clock difference comes from the quickest of the last this-many replies
        var maxRTT = 0.5             // replies slower than this are ignored
        var smoothing = 0.5          // how much each new measurement of the drift counts
        var jumpAbove = 0.3          // seconds off: jump rather than catch up
        var correctAbove = 0.04      // start catching up
        var correctBelow = 0.012     // stop catching up
        var gain = 0.5               // how hard to catch up (speed change per second off)
        var maxRateChange = 0.03     // never more than 3% faster or slower
        var settle = 1.0             // after a jump, wait this long before measuring
        var helloEvery = 1.0         // a follower asks to join until the host answers
        var hostQuiet = 6.0          // a follower that hears nothing from the host for this long is out of touch
    }

    /// Something to show: where things stand.
    struct Status: Equatable {
        var role: Role = .idle
        var hostName = ""
        var guests: [String] = []
        var joined = false           // a follower the host has let in
        var inStep = false           // a follower within a few hundredths of a second of the host
        var drift: Double?           // a follower: seconds ahead (+) or behind (−) the host
        var problem: String?         // why joining didn't work, or why it's waiting
    }

    let params: Params
    /// This device's clock in seconds (steady: not the time of day).
    private let now: () -> Double
    /// Sends a message to one device (id) or to everyone (nil). Unreliable = may be dropped (only the latest matters).
    private let send: (_ message: [String: Any], _ to: String?, _ reliable: Bool) -> Void
    weak var player: WTPlayer?
    var myName: String
    var onChange: (() -> Void)?
    /// A follower turned away (a different film) or told the host stopped: the device link can be closed.
    var onEnded: (() -> Void)?

    private(set) var status = Status() { didSet { if status != oldValue { onChange?() } } }
    var role: Role { status.role }

    init(params: Params = Params(), name: String, now: @escaping () -> Double,
         send: @escaping (_ message: [String: Any], _ to: String?, _ reliable: Bool) -> Void) {
        self.params = params
        self.myName = name
        self.now = now
        self.send = send
    }

    // ---- hosting ----------------------------------------------------------------------------------------------
    private var guestIds: [String: String] = [:] // id → name
    private var lastSentPlaying: Bool?
    private var lastSentFingerprint: String?

    func startHosting() {
        reset()
        status = Status(role: .host)
    }

    // ---- following --------------------------------------------------------------------------------------------
    private var hostId: String?
    private var connected = false
    private var welcomed = false
    private var lastHello = -1e9
    private var lastPing = -1e9
    private var pings = 0
    private var samples: [(rtt: Double, offset: Double)] = []
    private var state: [String: Any]?
    private var heardAt = -1e9
    private var settleUntil = -1e9
    private var lead = 0.15
    private var justJumped = false
    private var filtered: Double?
    private var correcting = false
    private var rate = 1.0
    private var following: String?   // the file the host moved on to, being found and loaded here

    /// Asked to follow the device `id` (the link to it may not be up yet).
    func join(host id: String, name: String) {
        reset()
        hostId = id
        status = Status(role: .guest, hostName: name)
    }

    /// Stop (either side). The others are told.
    func stop() {
        if status.role == .host { send(["t": "bye"], nil, true) }
        if status.role == .guest, let h = hostId { send(["t": "leave"], h, true) }
        reset()
        status = Status()
    }

    private func reset() {
        if rate != 1 { player?.wtSetRate(1) }
        rate = 1
        guestIds = [:]; lastSentPlaying = nil; lastSentFingerprint = nil
        hostId = nil; connected = false; welcomed = false; lastHello = -1e9; lastPing = -1e9; pings = 0
        samples = []; state = nil; heardAt = -1e9; settleUntil = -1e9; justJumped = false
        filtered = nil; correcting = false; following = nil
    }

    // ---- the device link --------------------------------------------------------------------------------------
    func peerConnected(_ id: String) {
        if status.role == .guest, id == hostId {
            connected = true
            lastHello = -1e9
            tick()
        }
    }

    func peerDisconnected(_ id: String) {
        if status.role == .host, guestIds.removeValue(forKey: id) != nil {
            status.guests = guestIds.values.sorted()
        } else if status.role == .guest, id == hostId {
            // out of touch (gone out of range, or the app went to the background): carry on alone at normal speed
            // until the link is back
            connected = false; welcomed = false
            setRate(1)
            status.joined = false; status.inStep = false; status.drift = nil
        }
    }

    func receive(_ m: [String: Any], from id: String) {
        guard let type = m["t"] as? String else { return }
        switch (status.role, type) {
        // the host
        case (.host, "hello"):
            let name = m["name"] as? String ?? "Someone"
            guard let mine = player?.wtFingerprint else { return } // (not worked out yet: they'll ask again)
            if m["fp"] as? String == mine {
                guestIds[id] = name
                status.guests = guestIds.values.sorted()
                send(["t": "welcome", "ok": true, "name": myName], id, true)
                sendState(to: id, reliable: true)
            } else {
                send(["t": "welcome", "ok": false, "name": myName, "title": player?.wtTitle ?? ""], id, true)
            }
        case (.host, "ping"):
            guard let a = m["a"] as? Double else { return }
            send(["t": "pong", "a": a, "b": now()], id, false)
        case (.host, "cmd"):
            guard guestIds[id] != nil, let c = m["c"] as? String else { return }
            player?.wtHostCommand(c, m["v"] as? Double ?? 0)
            sendState(to: nil, reliable: true)
        case (.host, "leave"):
            if guestIds.removeValue(forKey: id) != nil { status.guests = guestIds.values.sorted() }

        // a follower
        case (.guest, _) where id != hostId:
            return
        case (.guest, "welcome"):
            heardAt = now()
            if m["ok"] as? Bool == true {
                welcomed = true
                status.hostName = m["name"] as? String ?? status.hostName
                status.joined = true
                status.problem = nil
            } else {
                let host = m["name"] as? String ?? status.hostName
                let title = m["title"] as? String ?? ""
                let problem = title.isEmpty
                    ? "\(host) is playing a different file. Open the same film here to join."
                    : "\(host) is watching “\(title)”. Open the same film here to join."
                reset()
                status = Status(role: .idle, problem: problem)
                onEnded?()
            }
        case (.guest, "pong"):
            guard let a = m["a"] as? Double, let b = m["b"] as? Double else { return }
            let t1 = now(), rtt = t1 - a
            guard rtt >= 0, rtt < params.maxRTT else { return }
            samples.append((rtt, b - (a + t1) / 2))
            if samples.count > params.pingWindow { samples.removeFirst(samples.count - params.pingWindow) }
            heardAt = t1
        case (.guest, "state"):
            heardAt = now()
            // a newer one only (unreliable messages can arrive out of order)
            if let old = state?["at"] as? Double, let new = m["at"] as? Double, new < old { return }
            state = m
            follow()
        case (.guest, "bye"):
            let host = status.hostName
            reset()
            status = Status(role: .idle, problem: "\(host.isEmpty ? "The host" : host) stopped watching together.")
            onEnded?()
        default:
            break
        }
    }

    /// The host's clock minus this device's (nil until there are enough pings back).
    var clockOffset: Double? {
        guard samples.count >= 3 else { return nil }
        return samples.min { $0.rtt < $1.rtt }?.offset
    }

    // ---- every quarter second ----------------------------------------------------------------------------------
    func tick() {
        switch status.role {
        case .idle: return
        case .host: hostTick()
        case .guest: guestTick()
        }
    }

    private func hostTick() {
        guard !guestIds.isEmpty, let p = player else { return }
        // a change (paused, played, another file) goes out reliably; otherwise the latest position, which may be dropped
        let changed = p.wtAdvancing != lastSentPlaying || p.wtFingerprint != lastSentFingerprint
        sendState(to: nil, reliable: changed)
    }

    private func sendState(to id: String?, reliable: Bool) {
        guard let p = player, let pos = p.wtPosition, let fp = p.wtFingerprint else { return }
        let playing = p.wtAdvancing && !p.wtBusy
        lastSentPlaying = p.wtAdvancing
        lastSentFingerprint = fp
        send(["t": "state", "fp": fp, "title": p.wtTitle, "playing": playing, "pos": pos, "at": now(), "n": guestIds.count],
             id, reliable)
    }

    private func guestTick() {
        let t = now()
        guard connected, let h = hostId else { return }
        if !welcomed {
            if t - lastHello >= params.helloEvery, let fp = player?.wtFingerprint {
                lastHello = t
                send(["t": "hello", "fp": fp, "name": myName], h, true)
            }
            return
        }
        if t - lastPing >= (pings < 10 ? params.pingFast : params.pingSlow) {
            lastPing = t; pings += 1
            send(["t": "ping", "a": t], h, false)
        }
        if t - heardAt > params.hostQuiet {
            setRate(1)
            status.inStep = false
            status.problem = "Can't reach \(status.hostName.isEmpty ? "the host" : status.hostName). Keep the devices near each other."
            return
        } else if status.problem?.hasPrefix("Can't reach") == true {
            status.problem = nil
        }
        follow()
    }

    /// A follower: get to where the host is.
    private func follow() {
        guard status.role == .guest, welcomed, let p = player, let st = state, let offset = clockOffset else { return }
        let t = now()
        guard let fp = st["fp"] as? String, let hostPos = st["pos"] as? Double, let at = st["at"] as? Double else { return }
        let hostPlaying = st["playing"] as? Bool ?? false

        // the host went on to another file (the next episode)
        if let mine = p.wtFingerprint, mine != fp {
            if following != fp {
                following = fp
                filtered = nil; correcting = false; setRate(1)
                let title = st["title"] as? String ?? ""
                if p.wtFollow(fingerprint: fp, title: title) {
                    status.problem = nil
                } else {
                    p.wtPause()
                    status.problem = title.isEmpty ? "The host went on to a file that isn't on this device."
                                                   : "The host went on to “\(title)”, which isn't on this device."
                }
                status.inStep = false
            }
            return
        }
        if following != nil { following = nil; status.problem = nil }
        guard !p.wtBusy, let pos = p.wtPosition else { return }

        if !hostPlaying {
            correcting = false; filtered = nil
            setRate(1)
            if p.wtAdvancing { p.wtPause() }
            if abs(pos - hostPos) > 0.15 { p.wtSeek(to: hostPos, thenPlay: false) }
            report(drift: pos - hostPos)
            return
        }
        let expected = hostPos + (t + offset - at)
        guard t >= settleUntil else { return }
        if !p.wtAdvancing {
            jump(to: expected, p, t)
            return
        }
        let d = pos - expected
        if justJumped {
            // how long the jump took: next time, jump that much further ahead
            lead = min(max(lead - d * 0.8, 0), 1.0)
            justJumped = false
        }
        let f = filtered.map { $0 + params.smoothing * (d - $0) } ?? d
        filtered = f
        if abs(f) > params.jumpAbove {
            jump(to: expected, p, t)
            return
        }
        if !correcting && abs(f) > params.correctAbove { correcting = true }
        if correcting && abs(f) < params.correctBelow { correcting = false }
        setRate(correcting ? 1 - max(-params.maxRateChange, min(params.maxRateChange, f * params.gain)) : 1)
        report(drift: f)
    }

    private func jump(to expected: Double, _ p: WTPlayer, _ t: Double) {
        setRate(1)
        filtered = nil; correcting = false
        p.wtSeek(to: max(0, expected + lead), thenPlay: true)
        settleUntil = t + params.settle
        justJumped = true
        status.inStep = false
    }

    private func setRate(_ r: Double) {
        guard abs(r - rate) > 0.0005 else { return }
        rate = r
        player?.wtSetRate(r)
    }

    private func report(drift: Double) {
        status.drift = (drift * 1000).rounded() / 1000
        status.inStep = abs(drift) < 0.06
    }

    // ---- this device's own controls ----------------------------------------------------------------------------
    /// A follower's play / pause / seek / skip / next goes to the host instead (true: sent; the player does nothing
    /// itself). "toggle" becomes play or pause, by what the host is doing.
    func request(_ command: String, _ value: Double = 0) -> Bool {
        guard status.role == .guest, let h = hostId else { return false }
        var c = command
        if c == "toggle" { c = (state?["playing"] as? Bool ?? false) ? "pause" : "play" }
        send(["t": "cmd", "c": c, "v": value], h, true)
        return true
    }
}
