import Foundation
import UIKit
import CryptoKit
import MultipeerConnectivity

/// Watch together, on the device: finds nearby iPhones and iPads running Screenroom (Multipeer Connectivity, over
/// peer-to-peer Wi-Fi and Bluetooth, so no Wi-Fi network or internet is needed — it works on a plane), carries the
/// timing messages between them, and connects the timing (WatchTogetherCore.swift) to the film that's playing.
///
/// One device hosts the film it's playing; the others open the same film (any copy of the same file, whatever it's
/// called) and join. Each device plays its own copy with its own headphones, so each keeps Spatial Audio.
final class WatchTogether: NSObject {
    static let shared = WatchTogether()
    /// Sent (NotificationCenter) whenever anything to show changes: the player's badge and the sheet redraw.
    static let changed = Notification.Name("WatchTogetherChanged")
    private static let service = "sr-watch" // (_sr-watch._tcp / _udp in Info.plist)

    private let me = MCPeerID(displayName: WatchTogether.shortName(UIDevice.current.name))

    /// A device's name as others see it (the link allows 63 bytes).
    static func shortName(_ name: String) -> String {
        var out = ""
        for ch in name where (out + String(ch)).utf8.count <= 63 { out.append(ch) }
        return out.isEmpty ? "iPhone or iPad" : out
    }
    private lazy var session: MCSession = {
        let s = MCSession(peer: me, securityIdentity: nil, encryptionPreference: .required)
        s.delegate = self
        return s
    }()
    private var advertiser: MCNearbyServiceAdvertiser?
    private var browser: MCNearbyServiceBrowser?
    private var timer: Timer?
    private(set) lazy var engine: WTEngine = {
        let e = WTEngine(name: me.displayName, now: { ProcessInfo.processInfo.systemUptime }) { [weak self] m, to, reliable in
            self?.deliver(m, to: to, reliable: reliable)
        }
        e.onChange = { [weak self] in self?.changedSoon() }
        e.onEnded = { [weak self] in self?.ended() }
        return e
    }()

    /// The film player on screen (Apple's engine or mpv's) and its screen.
    private weak var player: WTPlayer?
    private weak var screen: PlayerScreen?

    /// Devices around that are hosting.
    struct Nearby { let id: String; let name: String; let title: String; let fingerprint: String; let room: String }
    private(set) var nearby: [Nearby] = []
    /// Every device seen (an id for each, as the link only hands back MCPeerID objects).
    private var peers: [(id: String, peer: MCPeerID)] = []
    /// This device's hosting session (so a follower that drops out can find the same one again).
    private var room = ""
    /// A follower: the host's session to get back to if the link drops.
    private var followingRoom: String?
    private var browsing = false
    /// When this follower last asked a host to let it in (an invitation lasts 20 s).
    fileprivate var invitedAt = -1e9
    /// Why the last attempt didn't work, when it wasn't the timing's doing (the link itself).
    private(set) var linkProblem: String?

    // ---- the film player ---------------------------------------------------------------------------------------
    /// A film player opened: its Watch together button works now.
    func attach(_ p: WTPlayer, screen s: PlayerScreen) {
        player = p
        screen = s
        engine.player = p
        s.onTogether = { [weak self, weak s] in
            guard let self, let s else { return }
            self.showSheet(from: s)
        }
        changedSoon()
    }

    /// The film player closed: watching together ends with it (a host's followers carry on alone).
    func detach(_ p: AnyObject) {
        guard player === p else { return }
        stop()
        linkProblem = nil
        player = nil
        engine.player = nil
        screen = nil
    }

    /// A follower's own controls: true when the host was asked instead (the player itself does nothing).
    func forward(_ command: String, _ value: Double = 0, from p: AnyObject) -> Bool {
        guard player === p else { return false }
        return engine.request(command, value)
    }

    /// The host playing again: true when everyone is started together instead (the player does nothing itself).
    func hostPlay(from p: AnyObject) -> Bool {
        guard player === p else { return false }
        return engine.hostPlay()
    }

    /// A follower waits at the end of a film for the host (the host decides what plays next).
    func isFollowing(_ p: AnyObject) -> Bool { player === p && engine.role == .guest }

    // ---- hosting and joining -------------------------------------------------------------------------------------
    func host() {
        guard let p = player, let fp = p.wtFingerprint else {
            linkProblem = "One moment: Screenroom is still reading the film."
            changedSoon()
            return
        }
        stop()
        linkProblem = nil
        room = randomHex(6)
        engine.startHosting()
        let info = ["fp": fp, "title": String(p.wtTitle.prefix(60)), "room": room]
        let a = MCNearbyServiceAdvertiser(peer: me, discoveryInfo: info, serviceType: WatchTogether.service)
        a.delegate = self
        a.startAdvertisingPeer()
        advertiser = a
        startTimer()
        changedSoon()
    }

    func join(_ n: Nearby) {
        guard let target = peer(n.id) else { return }
        stop()
        linkProblem = nil
        followingRoom = n.room
        engine.join(host: n.id, name: n.name)
        invitedAt = ProcessInfo.processInfo.systemUptime
        browser?.invitePeer(target, to: session, withContext: nil, timeout: 20)
        startTimer()
        changedSoon()
    }

    /// Stop hosting, or leave.
    func stop() {
        let wasOn = engine.role != .idle
        engine.stop() // (tells the others)
        advertiser?.stopAdvertisingPeer(); advertiser = nil
        followingRoom = nil
        room = ""
        timer?.invalidate(); timer = nil
        // the link closes once that message is on its way (unless watching together started again meanwhile)
        if wasOn {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self, self.engine.role == .idle else { return }
                self.session.disconnect()
            }
        } else {
            session.disconnect()
        }
        changedSoon()
    }

    /// The sheet is open: look for devices that are hosting (and stop looking when it closes, unless following).
    func browse(_ on: Bool) {
        if on, !browsing {
            browsing = true
            let b = MCNearbyServiceBrowser(peer: me, serviceType: WatchTogether.service)
            b.delegate = self
            b.startBrowsingForPeers()
            browser = b
        } else if !on, browsing, followingRoom == nil {
            browsing = false
            browser?.stopBrowsingForPeers(); browser = nil
            nearby = []
        }
    }

    private func ended() {
        // turned away, or the host stopped: the link closes; still looking around if the sheet is open
        followingRoom = nil
        session.disconnect()
        if engine.role == .idle { timer?.invalidate(); timer = nil }
        if screen?.presentedViewController == nil { browse(false) }
        changedSoon()
    }

    private func startTimer() {
        timer?.invalidate()
        let t = Timer(timeInterval: engine.params.tick, repeats: true) { [weak self] _ in self?.engine.tick() }
        RunLoop.main.add(t, forMode: .common) // (keeps ticking while a menu is open or the slider is dragged)
        timer = t
    }

    // ---- what to show ----------------------------------------------------------------------------------------------
    /// The line under the film's title (nil: nothing to show).
    var badge: (text: String, lit: Bool)? {
        let s = engine.status
        if let p = s.problem ?? linkProblem { return (p, false) }
        switch s.role {
        case .idle: return nil
        case .host:
            if s.guests.isEmpty { return ("Watch together · waiting for others to join", false) }
            return ("Watching together with \(WatchTogether.list(s.guests))", true)
        case .guest:
            let h = s.hostName.isEmpty ? "the host" : s.hostName
            if !s.joined { return ("Joining \(h)…", false) }
            return (s.inStep ? "Watching together with \(h) · in step" : "Watching together with \(h) · catching up", true)
        }
    }

    static func list(_ names: [String]) -> String {
        switch names.count {
        case 0: return ""
        case 1: return names[0]
        case 2: return "\(names[0]) and \(names[1])"
        default: return names.dropLast().joined(separator: ", ") + " and " + names.last!
        }
    }

    /// Is a nearby host playing the same file as this device?
    func sameFilm(_ n: Nearby) -> Bool { player?.wtFingerprint == n.fingerprint }

    private var pending = false
    private func changedSoon() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.async {
            self.pending = false
            if let b = self.badge { self.screen?.setTogether(b.text, lit: b.lit) } else { self.screen?.setTogether(nil, lit: false) }
            NotificationCenter.default.post(name: WatchTogether.changed, object: self)
        }
    }

    func showSheet(from presenter: UIViewController) {
        let sheet = WatchTogetherSheet()
        if let s = sheet.sheetPresentationController {
            s.detents = [.medium(), .large()]
            s.prefersGrabberVisible = true
        }
        presenter.present(sheet, animated: true)
    }

    // ---- the link ----------------------------------------------------------------------------------------------
    private func id(_ peer: MCPeerID) -> String {
        if let known = peers.first(where: { $0.peer == peer }) { return known.id }
        let id = randomHex(6)
        peers.append((id, peer))
        return id
    }
    private func peer(_ id: String) -> MCPeerID? { peers.first { $0.id == id }?.peer }

    private func deliver(_ m: [String: Any], to: String?, reliable: Bool) {
        guard let data = try? JSONSerialization.data(withJSONObject: m) else { return }
        var targets = session.connectedPeers
        if let to {
            guard let p = peer(to) else { return }
            targets = [p]
        }
        let live = targets.filter { session.connectedPeers.contains($0) }
        guard !live.isEmpty else { return }
        try? session.send(data, toPeers: live, with: reliable ? .reliable : .unreliable)
    }

    // ---- fingerprints: the same file has the same one on every device, whatever it's called ----------------------
    private static var fingerprints: [String: String] = [:]
    private static let fingerprintLock = NSLock()

    /// The file's size and a hash of its first and last megabyte (quick, even for a 60 GB film).
    static func fingerprint(_ path: String) -> String? {
        let url = URL(fileURLWithPath: path)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = (attrs[.size] as? NSNumber)?.uint64Value else { return nil }
        let modified = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let key = "\(path)|\(size)|\(modified)"
        fingerprintLock.lock(); let known = fingerprints[key]; fingerprintLock.unlock()
        if let known { return known }
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        let chunk: UInt64 = 1 << 20
        var hasher = SHA256()
        hasher.update(data: Data(String(size).utf8))
        if let head = try? h.read(upToCount: Int(chunk)) { hasher.update(data: head) }
        if size > chunk {
            try? h.seek(toOffset: size - chunk)
            if let tail = try? h.read(upToCount: Int(chunk)) { hasher.update(data: tail) }
        }
        let fp = hasher.finalize().prefix(12).map { String(format: "%02x", $0) }.joined()
        fingerprintLock.lock(); fingerprints[key] = fp; fingerprintLock.unlock()
        return fp
    }

    /// Works the fingerprint out away from the screen, then hands it over (on the main thread).
    static func fingerprint(_ path: String, then done: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let fp = fingerprint(path)
            DispatchQueue.main.async { done(fp) }
        }
    }
}

extension WatchTogether: MCSessionDelegate {
    func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        DispatchQueue.main.async {
            let pid = self.id(peerID)
            switch state {
            case .connected:
                self.linkProblem = nil
                self.engine.peerConnected(pid)
            case .notConnected:
                let wasJoining = self.engine.role == .guest && !self.engine.status.joined
                self.invitedAt = -1e9 // (asking again is fine now)
                self.engine.peerDisconnected(pid)
                if wasJoining, self.followingRoom != nil, !self.nearby.contains(where: { $0.room == self.followingRoom }) {
                    self.linkProblem = "Couldn't connect. Keep the devices close, with Wi-Fi and Bluetooth on."
                }
                // a follower that dropped out looks for the host again (and rejoins when it's found)
                if self.followingRoom != nil { self.browse(true); self.retry() }
            default:
                break
            }
            self.changedSoon()
        }
    }

    func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        guard let m = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        DispatchQueue.main.async { self.engine.receive(m, from: self.id(peerID)) }
    }

    func session(_ session: MCSession, didReceive stream: InputStream, withName streamName: String, fromPeer peerID: MCPeerID) {}
    func session(_ session: MCSession, didStartReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, with progress: Progress) {}
    func session(_ session: MCSession, didFinishReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, at localURL: URL?, withError error: Error?) {}

    /// A follower out of touch: ask the host again (when it's around, and not while an invitation is still out).
    fileprivate func retry() {
        guard let r = followingRoom, engine.role == .guest,
              let n = nearby.first(where: { $0.room == r }), let p = peer(n.id),
              !session.connectedPeers.contains(p),
              ProcessInfo.processInfo.systemUptime - invitedAt > 21, let browser else { return }
        invitedAt = ProcessInfo.processInfo.systemUptime
        browser.invitePeer(p, to: session, withContext: nil, timeout: 20)
    }
}

extension WatchTogether: MCNearbyServiceAdvertiserDelegate {
    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didReceiveInvitationFromPeer peerID: MCPeerID, withContext context: Data?,
                    invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        DispatchQueue.main.async {
            // (the film is checked once they're connected: a different copy is turned away with a reason)
            let ok = self.engine.role == .host
            invitationHandler(ok, ok ? self.session : nil)
        }
    }

    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didNotStartAdvertisingPeer error: Error) {
        DispatchQueue.main.async {
            self.linkProblem = "Can't look for others: allow Screenroom to find devices on your local network in Settings › Privacy & Security › Local Network."
            self.changedSoon()
        }
    }
}

extension WatchTogether: MCNearbyServiceBrowserDelegate {
    func browser(_ browser: MCNearbyServiceBrowser, foundPeer peerID: MCPeerID, withDiscoveryInfo info: [String: String]?) {
        DispatchQueue.main.async {
            guard let info, let fp = info["fp"], let room = info["room"] else { return }
            let pid = self.id(peerID)
            self.nearby.removeAll { $0.id == pid || $0.room == room }
            self.nearby.append(Nearby(id: pid, name: peerID.displayName, title: info["title"] ?? "", fingerprint: fp, room: room))
            // a follower that dropped out finds its host again
            if room == self.followingRoom { self.retry() }
            self.changedSoon()
        }
    }

    func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {
        DispatchQueue.main.async {
            let pid = self.id(peerID)
            self.nearby.removeAll { $0.id == pid }
            self.changedSoon()
        }
    }

    func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: Error) {
        DispatchQueue.main.async {
            self.linkProblem = "Can't look for others: allow Screenroom to find devices on your local network in Settings › Privacy & Security › Local Network."
            self.changedSoon()
        }
    }
}
