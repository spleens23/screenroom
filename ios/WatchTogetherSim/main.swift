import Foundation

// The automated check for Watch together's timing (ios.yml compiles this with WatchTogetherCore.swift and runs it on
// the Mac): a host and three followers in a simulated room. Each device has its own clock (set differently, and
// running a little fast or slow), its own film clock (sound cards drift too), jumps that take a while and land a
// little off, and messages that take 2–80 ms, now and then much longer, with some of the quick ones lost.
// It plays half an hour of someone's evening: joining, pausing from a follower's phone, playing again from another,
// the host jumping ahead, the next episode, someone with a different copy of the film trying to join, the host
// stopping. It fails (exit 1) when the devices aren't within 60 ms of each other when they should be.

struct RNG {
    var s: UInt64
    mutating func next() -> Double { s = s &* 6364136223846793005 &+ 1442695040888963407; return Double(s >> 11) / Double(1 << 53) }
    mutating func uniform(_ a: Double, _ b: Double) -> Double { a + (b - a) * next() }
    mutating func gauss(_ m: Double, _ sd: Double) -> Double {
        let u = max(next(), 1e-12), v = next()
        return m + sd * (-2 * log(u)).squareRoot() * cos(2 * .pi * v)
    }
}
var rng = RNG(s: 20261213)
var simTime = 0.0 // true time, seconds

final class FakePlayer: WTPlayer {
    let name: String
    var queue: [(fp: String, title: String, length: Double)]
    var index = 0
    var pos = 0.0
    var playing = false
    var rate = 1.0
    let filmClockPPM: Double
    let frame: Double?        // mpv reports the frame on screen (24 fps), Apple's engine the exact time
    var pending: (until: Double, to: Double, play: Bool)?
    var fingerprintReady = true
    var commands: [String] = []

    init(name: String, queue: [(String, String, Double)], frame: Double?) {
        self.name = name
        self.queue = queue.map { (fp: $0.0, title: $0.1, length: $0.2) }
        self.filmClockPPM = rng.uniform(-40, 40)
        self.frame = frame
    }
    func step(_ dt: Double) {
        if let s = startAt, simTime >= s, pending == nil { startAt = nil; playing = true }
        if let p = pending {
            if simTime >= p.until { pos = p.to + rng.gauss(0, 0.01); playing = p.play; pending = nil }
            return
        }
        if playing { pos += dt * rate * (1 + filmClockPPM * 1e-6) }
    }
    var wtPosition: Double? { frame.map { (pos / $0).rounded(.down) * $0 + $0 / 2 } ?? pos }
    var wtAdvancing: Bool { playing && pending == nil }
    var wtBusy: Bool { pending != nil || startAt != nil }
    var wtFingerprint: String? { fingerprintReady ? queue[index].fp : nil }
    var wtTitle: String { queue[index].title }
    func wtPlay() { pending = (simTime + rng.uniform(0.05, 0.15), pos, true) }
    // (starting on time: the engine's own start-up takes 30–80 ms, which the timing has to learn)
    func wtPlay(after delay: Double) { startAt = simTime + delay + rng.uniform(0.03, 0.08) }
    var startAt: Double?
    func wtPause() { playing = false; pending = nil; startAt = nil }
    func wtSeek(to s: Double, thenPlay: Bool) { playing = false; startAt = nil; pending = (simTime + rng.uniform(0.05, 0.35), s, thenPlay) }
    func wtSetRate(_ r: Double) { rate = r }
    func wtHostCommand(_ c: String, _ v: Double) {
        commands.append(c)
        switch c {
        case "play": wtPlay()
        case "pause": wtPause()
        case "seek": wtSeek(to: v, thenPlay: playing)
        case "skip": wtSeek(to: pos + v, thenPlay: playing)
        case "next": next()
        default: break
        }
    }
    func next() { index += 1; wtSeek(to: 0, thenPlay: true) }
    func wtFollow(fingerprint: String, title: String) -> Bool {
        guard let i = queue.firstIndex(where: { $0.fp == fingerprint }) else { return false }
        index = i; wtSeek(to: 0, thenPlay: false)
        return true
    }
}

final class Device {
    let id: String
    let player: FakePlayer
    let clockSkew = rng.uniform(-60, 60) * 1e-6
    let clockStart = rng.uniform(-10000, 10000)
    var engine: WTEngine!
    var nextTick = 0.0
    var clock: Double { simTime * (1 + clockSkew) + clockStart }
    init(_ id: String, _ player: FakePlayer) { self.id = id; self.player = player }
}

struct Message { let at: Double; let from: String; let to: String; let data: Data }
var inFlight: [Message] = []
var devices: [String: Device] = [:]
var links: Set<String> = [] // "a|b" pairs that are connected
var sent = 0, lost = 0

func latency() -> Double {
    max(0.002, rng.gauss(0.02, 0.015)) + (rng.next() < 0.05 ? rng.uniform(0.05, 0.3) : 0)
}
func linked(_ a: String, _ b: String) -> Bool { links.contains(a < b ? "\(a)|\(b)" : "\(b)|\(a)") }

func makeDevice(_ id: String, _ player: FakePlayer) -> Device {
    let d = Device(id, player)
    d.engine = WTEngine(name: id, now: { [unowned d] in d.clock }) { message, to, reliable in
        // (only what JSON can carry: the real link sends it as JSON too)
        guard let data = try? JSONSerialization.data(withJSONObject: message) else { fatalError("not JSON: \(message)") }
        let targets = to.map { [$0] } ?? devices.keys.filter { $0 != id && linked(id, $0) }
        for t in targets where linked(id, t) {
            sent += 1
            if !reliable && rng.next() < 0.05 { lost += 1; continue }
            inFlight.append(Message(at: simTime + latency(), from: id, to: t, data: data))
        }
    }
    d.engine.player = player
    devices[id] = d
    return d
}
func connect(_ a: String, _ b: String) {
    links.insert(a < b ? "\(a)|\(b)" : "\(b)|\(a)")
    devices[a]?.engine.peerConnected(b); devices[b]?.engine.peerConnected(a)
}
func disconnect(_ a: String, _ b: String) {
    links.remove(a < b ? "\(a)|\(b)" : "\(b)|\(a)")
    devices[a]?.engine.peerDisconnected(b); devices[b]?.engine.peerDisconnected(a)
}

let episodes: [(String, String, Double)] = [("fp-ep1", "Episode 1", 3600), ("fp-ep2", "Episode 2", 3600)]
let host = makeDevice("host", FakePlayer(name: "host", queue: episodes, frame: nil))
let apple = makeDevice("apple", FakePlayer(name: "apple", queue: episodes, frame: nil))
let mpv = makeDevice("mpv", FakePlayer(name: "mpv", queue: episodes, frame: 1.0 / 24))
let other = makeDevice("other", FakePlayer(name: "other", queue: [("fp-different", "Episode 1", 3600)], frame: nil))
let followers = [apple, mpv]

host.player.pos = 600; host.player.playing = true
host.engine.startHosting()
apple.player.pos = 0    // opened the same film, at the start
mpv.player.pos = 1500   // opened it further on

var failures: [String] = []
func check(_ ok: Bool, _ what: String) {
    print((ok ? "  ok   " : "  FAIL ") + what)
    if !ok { failures.append(what) }
}
func apart(_ d: Device) -> Double { abs(d.player.pos - host.player.pos) }

// what happens when (seconds)
var script: [(Double, String, () -> Void)] = [
    (2, "apple joins", { apple.engine.join(host: "host", name: "host"); connect("apple", "host") }),
    (5, "mpv joins (24 fps)", { mpv.engine.join(host: "host", name: "host"); connect("mpv", "host") }),
    (300, "apple asks to pause", { _ = apple.engine.request("toggle") }),
    (320, "mpv asks to play", { _ = mpv.engine.request("toggle") }),
    (500, "host jumps 20 minutes ahead", { host.player.wtSeek(to: host.player.pos + 1200, thenPlay: true) }),
    (600, "apple skips back 10 s", { _ = apple.engine.request("skip", -10) }),
    (700, "apple drops out of range", { disconnect("apple", "host") }),
    (730, "apple is back in range", { connect("apple", "host") }),
    (900, "host goes to the next episode", { host.player.next() }),
    (1000, "someone with a different copy tries to join", { other.engine.join(host: "host", name: "host"); connect("other", "host") }),
    (1800, "host stops", { host.engine.stop() }),
]

// samples of how far apart the followers are while everyone is playing in step (after settling in)
var steady: [Double] = []
var quietUntil = 15.0
var checks: [(Double, () -> Void)] = [
    (300.8, {
        check(!host.player.playing && followers.allSatisfy { !$0.player.playing }, "a follower's pause stops everyone within 0.8 s")
        check(followers.allSatisfy { apart($0) < 0.2 }, "paused at the same moment (apart: \(followers.map { String(format: "%.3f", apart($0)) }))")
    }),
    (323, {
        check(host.player.playing && followers.allSatisfy { $0.player.playing && apart($0) < 0.06 }, "playing again together within 3 s (apart: \(followers.map { String(format: "%.3f", apart($0)) }))")
    }),
    (503, { check(followers.allSatisfy { apart($0) < 0.06 }, "followers caught up with the host's jump within 3 s (apart: \(followers.map { String(format: "%.3f", apart($0)) }))") }),
    (604, { check(followers.allSatisfy { apart($0) < 0.06 } && host.player.commands.contains("skip"), "a follower's skip moves everyone (apart: \(followers.map { String(format: "%.3f", apart($0)) }))") }),
    (736, { check(apart(apple) < 0.06 && apple.engine.status.joined, "back in step within 6 s of coming back in range (apart \(String(format: "%.3f", apart(apple))))") }),
    (905, {
        check(followers.allSatisfy { $0.player.index == 1 }, "followers went on to the next episode with the host")
        check(followers.allSatisfy { apart($0) < 0.06 }, "and are in step in it within 5 s (apart: \(followers.map { String(format: "%.3f", apart($0)) }))")
    }),
    (1005, {
        check(!host.engine.status.guests.contains("other") && other.engine.status.role == .idle
              && (other.engine.status.problem ?? "").contains("Open the same film"), "a different copy of the film is turned away: “\(other.engine.status.problem ?? "")”")
    }),
    (1802, {
        check(followers.allSatisfy { $0.engine.role == .idle && $0.player.rate == 1 }, "when the host stops, followers carry on alone at normal speed")
        check((apple.engine.status.problem ?? "").contains("stopped"), "and are told: “\(apple.engine.status.problem ?? "")”")
    }),
]

let dt = 0.002
let end = 1810.0
while simTime < end {
    for d in devices.values { d.player.step(dt) }
    while let (i, _) = script.enumerated().first(where: { $0.element.0 <= simTime }) {
        print(String(format: "%7.2f  %@", simTime, script[i].1))
        script[i].2()
        script.remove(at: i)
        quietUntil = simTime + 6
    }
    // deliver what has arrived (and only between devices still linked)
    // (taken out of the queue first: answers sent while these are handled join the queue)
    let due = inFlight.filter { $0.at <= simTime }
    if !due.isEmpty {
        inFlight.removeAll { $0.at <= simTime }
        for m in due.sorted(by: { $0.at < $1.at }) {
            guard linked(m.from, m.to), let dict = try? JSONSerialization.jsonObject(with: m.data) as? [String: Any] else { continue }
            devices[m.to]?.engine.receive(dict, from: m.from)
        }
    }
    for d in devices.values where simTime >= d.nextTick {
        d.engine.tick()
        d.nextTick = simTime + d.engine.params.tick
    }
    if let (i, _) = checks.enumerated().first(where: { $0.element.0 <= simTime }) { checks[i].1(); checks.remove(at: i) }
    if [10.0, 60.0].contains(where: { abs($0 - simTime) < dt / 2 }) {
        for f in followers {
            print(String(format: "%7.2f  %@: %@ offset=%@ pos=%.3f playing=%@ rate=%.4f host=%.3f", simTime, f.id, String(describing: f.engine.status),
                         String(describing: f.engine.clockOffset), f.player.pos, String(f.player.playing), f.player.rate, host.player.pos))
        }
    }
    // in step while everyone plays the same film, after the first seconds and away from the moments things change
    if simTime > quietUntil, simTime < 1800, host.player.wtAdvancing,
       followers.allSatisfy({ $0.player.wtAdvancing && $0.player.index == host.player.index && linked($0.id, "host") }) {
        for f in followers { steady.append(apart(f)) }
    }
    simTime += dt
}

steady.sort()
func pct(_ p: Double) -> Double { steady.isEmpty ? .infinity : steady[min(steady.count - 1, Int(Double(steady.count) * p))] }
print(String(format: "steady: %d samples; median %.1f ms, 95%% %.1f ms, 99%% %.1f ms, worst %.1f ms", steady.count,
             pct(0.5) * 1000, pct(0.95) * 1000, pct(0.99) * 1000, (steady.last ?? .infinity) * 1000))
print("messages: \(sent) sent, \(lost) lost; learnt jump lead etc. — followers' clock offsets: " +
      followers.map { String(format: "%.4f", ($0.engine.clockOffset ?? .nan)) }.joined(separator: ", "))
check(pct(0.95) < 0.045, "95% of the time within 45 ms")
check(pct(0.99) < 0.06, "99% of the time within 60 ms")
check(steady.count > 100_000, "measured for long enough")
if failures.isEmpty { print("Watch together timing: all good") } else { print("Watch together timing: \(failures.count) failed"); exit(1) }
