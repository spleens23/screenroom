import AVKit
import UIKit

/// Plays the films Apple's engine handles (MP4 / MOV with AAC, AC-3 or E-AC-3 sound; keeps HDR and Dolby Vision),
/// behind the same Screenroom controls as the mpv films: title, scrub bar, back / forward 10 s, play / pause,
/// an Audio & subtitles menu and Next episode. Reports where you are every few seconds (Continue Watching) and
/// goes on to the next episode by itself.
final class VideoPlayback: NSObject {
    static var current: VideoPlayback?

    private let queue: [[String: Any]]
    private var index = 0
    private let audioLang: String
    private let subLang: String
    private let audioTrack: Int?
    private let bridge: Bridge
    private let player = AVPlayer()
    private var controller: PlayerScreen!
    private let layerView = PlayerLayerView()
    private var timeObserver: Any?
    private var tickObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var statusObserver: NSKeyValueObservation?
    private var rateObserver: NSKeyValueObservation?
    private var externalObserver: NSKeyValueObservation?
    private var audioGroup: AVMediaSelectionGroup?
    private var subGroup: AVMediaSelectionGroup?
    private var finished = false
    /// Watch together: this film's fingerprint (the same file on another device has the same one)
    fileprivate var fingerprint: String?
    /// Watch together: a jump the host asked for is under way
    fileprivate var wtSeeking = false
    /// Watch together: a start at an agreed moment is coming up (a pause cancels it)
    fileprivate var wtStarting = false
    fileprivate var wtStartToken = 0

    init(queue: [[String: Any]], audioLang: String, subLang: String, audioTrack: Int?, bridge: Bridge) {
        self.queue = queue
        self.audioLang = audioLang
        self.subLang = subLang
        self.audioTrack = audioTrack
        self.bridge = bridge
    }

    static func start(_ opts: [String: Any], from presenter: UIViewController, bridge: Bridge) throws {
        guard let q = opts["queue"] as? [[String: Any]], !q.isEmpty else { throw ScreenroomError("Nothing to play.") }
        current?.stop()
        MPVPlayback.current?.stop()
        MusicPlayer.shared.pauseForVideo()
        let p = VideoPlayback(queue: q, audioLang: opts["audioLang"] as? String ?? "eng", subLang: opts["subLang"] as? String ?? "",
                              audioTrack: (opts["audioTrack"] as? NSNumber)?.intValue, bridge: bridge)
        current = p
        p.present(from: presenter)
    }

    // the soundtrack playing (for the Spatial Audio badge)
    private var soundAtmos = false
    private var soundSurround = false
    private func soundPicked(_ o: AVMediaSelectionOption, in g: AVMediaSelectionGroup) {
        let fmt = (item["fmt"] as? [String: Any])?["audio"] as? [String: Any]
        soundAtmos = (fmt?[String((g.options.firstIndex(of: o) ?? 0) + 1)] as? String) == "atmos"
        soundSurround = surroundRank(o) >= 2
        showSound()
    }
    @objc private func routeChanged() { DispatchQueue.main.async { [weak self] in self?.showSound() } }
    private func showSound() {
        guard !finished else { return }
        controller?.setSound(atmos: soundAtmos, surround: soundSurround, appleEngine: true)
    }

    private func present(from presenter: UIViewController) {
        prepareFilmAudio()
        // headphones on or off, Spatial Audio switched on or off in Control Center: the badge follows
        NotificationCenter.default.addObserver(self, selector: #selector(routeChanged), name: AVAudioSession.routeChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(routeChanged), name: AVAudioSession.spatialPlaybackCapabilitiesChangedNotification, object: nil)
        controller = PlayerScreen()
        controller.modalPresentationStyle = .fullScreen
        controller.loadViewIfNeeded()
        layerView.frame = controller.videoView.bounds
        layerView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        layerView.isUserInteractionEnabled = false
        layerView.playerLayer.player = player
        layerView.playerLayer.videoGravity = .resizeAspect
        controller.videoView.addSubview(layerView)
        // a TV on an HDMI adapter: the film goes onto it, full screen in its own shape, instead of a copy of the
        // phone's screen (the phone keeps the controls)
        ExternalScreen.shared.onChange = { [weak self] in DispatchQueue.main.async { self?.placePicture() } }
        placePicture()
        controller.onClose = { [weak self] in self?.close() }
        controller.onFill = { [weak self] f in self?.layerView.playerLayer.videoGravity = f ? .resizeAspectFill : .resizeAspect }
        controller.onToggle = { [weak self] in self?.togglePause() }
        controller.onSkip = { [weak self] s in self?.skip(s) }
        controller.onSeek = { [weak self] f in self?.seek(to: f) }
        controller.onNext = { [weak self] in self?.next() }
        controller.menuProvider = { [weak self] in self?.tracksMenu() }
        WatchTogether.shared.attach(self, screen: controller)
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 5, preferredTimescale: 1), queue: .main) { [weak self] _ in
            self?.reportProgress(done: false)
        }
        tickObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 2), queue: .main) { [weak self] t in
            guard let self, let cur = self.player.currentItem else { return }
            var d = cur.duration.seconds
            if !d.isFinite || d <= 0 { d = (self.item["duration"] as? NSNumber)?.doubleValue ?? 0 }
            self.controller.setTime(t.seconds.isFinite ? t.seconds : 0, duration: d)
        }
        rateObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            DispatchQueue.main.async {
                guard let self, !self.finished, p.timeControlStatus != .waitingToPlayAtSpecifiedRate else { return }
                self.controller.setPlaying(p.timeControlStatus == .playing)
            }
        }
        // AirPlay: the film itself goes to the TV (full screen, in the film's own shape, at full quality), from the
        // AirPlay button or by itself while the phone's screen is mirrored, rather than a copy of the phone's screen
        player.allowsExternalPlayback = true
        player.usesExternalPlaybackWhileExternalScreenIsActive = !onTV
        controller.setAirPlayAvailable(true)
        externalObserver = player.observe(\.isExternalPlaybackActive, options: [.initial, .new]) { [weak self] p, _ in
            DispatchQueue.main.async {
                guard let self, !self.finished, !self.onTV else { return }
                let name = AVAudioSession.sharedInstance().currentRoute.outputs.first { $0.portType == .airPlay }?.portName
                self.controller.setExternal(p.isExternalPlaybackActive, name: name)
            }
        }
        UIApplication.shared.isIdleTimerDisabled = true
        load(0)
        presenter.present(controller, animated: true) { [weak self] in self?.player.play() }
    }

    private var item: [String: Any] { queue[index] }

    private func load(_ i: Int) {
        index = i
        let entry = queue[i]
        guard let path = entry["path"] as? String else { return }
        audioGroup = nil; subGroup = nil
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        let pi = AVPlayerItem(asset: asset)
        pi.externalMetadata = metadata(entry)
        pi.allowedAudioSpatializationFormats = .monoStereoAndMultichannel // Spatial Audio on AirPods, stereo films too
        pi.audioTimePitchAlgorithm = .spectral // (watching together: catching up a little faster keeps the pitch)
        fingerprint = nil
        WatchTogether.fingerprint(path) { [weak self] fp in
            guard let self, (self.item["path"] as? String) == path else { return }
            self.fingerprint = fp
        }
        statusObserver = pi.observe(\.status, options: [.new]) { [weak self] it, _ in
            guard let self else { return }
            if it.status == .failed { DispatchQueue.main.async { self.failed(it.error) } }
            if it.status == .readyToPlay { DispatchQueue.main.async { self.chooseTracks(it) } }
        }
        if let o = endObserver { NotificationCenter.default.removeObserver(o) }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: pi, queue: .main) { [weak self] _ in
            self?.ended()
        }
        player.replaceCurrentItem(with: pi)
        let start = (entry["start"] as? NSNumber)?.doubleValue ?? 0
        if start > 0 { player.seek(to: CMTime(seconds: start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) }
        let title = entry["title"] as? String ?? ""
        let sub = [entry["sub"] as? String, entry["name"] as? String].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        controller.setTitle(title, subtitle: sub)
        controller.setHasNext(i + 1 < queue.count)
        controller.setTime(start, duration: (entry["duration"] as? NSNumber)?.doubleValue ?? 0)
    }

    // ---- controls ---------------------------------------------------------------------------------------
    private func togglePause() {
        // watching together, following someone: they're asked to (everyone pauses or plays)
        if WatchTogether.shared.forward("toggle", from: self) { controller.poke(); return }
        // hosting: playing again starts everyone together, a moment from now
        if player.timeControlStatus == .paused, WatchTogether.shared.hostPlay(from: self) { controller.poke(); return }
        if player.timeControlStatus == .paused { player.play() } else { player.pause() }
    }

    private func skip(_ seconds: Int) {
        if WatchTogether.shared.forward("skip", Double(seconds), from: self) { controller.poke(); return }
        let t = player.currentTime().seconds
        guard t.isFinite else { return }
        player.seek(to: CMTime(seconds: max(0, t + Double(seconds)), preferredTimescale: 600))
        controller.poke()
    }

    private func seek(to fraction: Float) {
        guard let d = player.currentItem?.duration.seconds, d.isFinite, d > 0 else { return }
        if WatchTogether.shared.forward("seek", d * Double(max(0, min(1, fraction))), from: self) { return }
        player.seek(to: CMTime(seconds: d * Double(max(0, min(1, fraction))), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func next() {
        guard index + 1 < queue.count else { return }
        if WatchTogether.shared.forward("next", from: self) { return }
        reportProgress(done: true)
        load(index + 1)
        player.play()
    }

    private func close() {
        stop()
        controller?.dismiss(animated: true)
    }

    /// The Audio & subtitles menu: every soundtrack and subtitle Apple's engine sees in the file, the playing ones ticked.
    private func tracksMenu() -> UIMenu {
        guard let pi = player.currentItem else { return UIMenu(children: []) }
        var audio: [UIAction] = []
        if let g = audioGroup {
            let cur = pi.currentMediaSelection.selectedMediaOption(in: g)
            for o in g.options {
                audio.append(UIAction(title: o.displayName, state: o == cur ? .on : .off) { [weak self] _ in
                    pi.select(o, in: g); self?.controller.poke()
                    self?.soundPicked(o, in: g)
                })
            }
        }
        var subs: [UIAction] = []
        if let g = subGroup {
            let cur = pi.currentMediaSelection.selectedMediaOption(in: g)
            if g.allowsEmptySelection {
                subs.append(UIAction(title: "Off", state: cur == nil ? .on : .off) { [weak self] _ in
                    pi.select(nil, in: g); self?.controller.poke()
                })
            }
            for o in g.options {
                subs.append(UIAction(title: o.displayName, state: o == cur ? .on : .off) { [weak self] _ in
                    pi.select(o, in: g); self?.controller.poke()
                })
            }
        }
        if subs.isEmpty { subs = [UIAction(title: "None in this file", attributes: .disabled) { _ in }] }
        return UIMenu(title: "", children: [
            UIMenu(title: "Audio", options: .displayInline, children: audio.isEmpty ? [UIAction(title: "None", attributes: .disabled) { _ in }] : audio),
            UIMenu(title: "Subtitles", options: .displayInline, children: subs),
        ])
    }

    private func metadata(_ e: [String: Any]) -> [AVMetadataItem] {
        func item(_ id: AVMetadataIdentifier, _ value: Any?) -> AVMetadataItem? {
            let m = AVMutableMetadataItem()
            m.identifier = id
            if let s = value as? String {
                guard !s.isEmpty else { return nil }
                m.value = s as NSString
            } else if let d = value as? NSData {
                m.value = d
            } else {
                return nil
            }
            m.extendedLanguageTag = "und"
            return m
        }
        let title = e["title"] as? String ?? ""
        let sub = [e["sub"] as? String, e["name"] as? String].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        var art: Data?
        if let p = e["art"] as? String, !p.isEmpty, let img = UIImage(contentsOfFile: p) { art = img.jpegData(compressionQuality: 0.8) }
        return [
            item(.commonIdentifierTitle, title),
            item(.iTunesMetadataTrackSubTitle, sub),
            item(.commonIdentifierDescription, e["desc"] as? String),
            item(.commonIdentifierArtwork, art.map { $0 as NSData }),
        ].compactMap { $0 }
    }

    /// The soundtrack in your language (or the one picked on the film's page), subtitles if you want them.
    private func chooseTracks(_ pi: AVPlayerItem) {
        Task { @MainActor in
            let asset = pi.asset
            if let group = try? await asset.loadMediaSelectionGroup(for: .audible) {
                audioGroup = group
                var pick: AVMediaSelectionOption?
                if let n = audioTrack, n >= 1, n <= group.options.count { pick = group.options[n - 1] }
                // in your language, the richest soundtrack first: Dolby Digital Plus (which carries Atmos), then
                // Dolby Digital 5.1, then stereo AAC — surround is what lets AirPods play Spatial Audio
                if pick == nil {
                    let mine = group.options.filter { matches($0, audioLang) }
                    pick = (mine.isEmpty ? group.options : mine).max { surroundRank($0) < surroundRank($1) }
                }
                if let p = pick {
                    pi.select(p, in: group)
                    // which soundtrack it is: Dolby Atmos (from the film's description), surround (Dolby Digital / Plus)
                    let n = (group.options.firstIndex(of: p) ?? 0) + 1
                    let fmt = (item["fmt"] as? [String: Any])?["audio"] as? [String: Any]
                    soundAtmos = (fmt?[String(n)] as? String) == "atmos"
                    soundSurround = surroundRank(p) >= 2
                }
                showSound()
            }
            if let group = try? await asset.loadMediaSelectionGroup(for: .legible) {
                subGroup = group
                if subLang.isEmpty {
                    if group.allowsEmptySelection { pi.select(nil, in: group) }
                } else if let p = group.options.first(where: { matches($0, subLang) }) {
                    pi.select(p, in: group)
                }
            }
        }
    }

    private func surroundRank(_ o: AVMediaSelectionOption) -> Int {
        let fourCCs = o.mediaSubTypes.map { $0.uint32Value }
        func cc(_ s: String) -> UInt32 { s.utf8.reduce(0) { $0 << 8 | UInt32($1) } }
        if fourCCs.contains(cc("ec-3")) { return 3 }
        if fourCCs.contains(cc("ac-3")) { return 2 }
        if fourCCs.contains(cc("alac")) || fourCCs.contains(cc("lpcm")) { return 1 }
        return 0
    }

    private func matches(_ o: AVMediaSelectionOption, _ lang: String) -> Bool {
        guard !lang.isEmpty, let tag = o.extendedLanguageTag ?? o.locale?.identifier else { return false }
        let want = Locale(identifier: lang).language.languageCode?.identifier(.alpha2) ?? lang
        let have = Locale(identifier: tag).language.languageCode?.identifier(.alpha2) ?? tag
        return want.lowercased() == have.lowercased()
    }

    // ---- progress -----------------------------------------------------------------------------------------
    private func reportProgress(done: Bool) {
        guard let id = item["id"] as? String, let cur = player.currentItem else { return }
        let pos = player.currentTime().seconds
        var dur = cur.duration.seconds
        if !dur.isFinite || dur <= 0 { dur = (item["duration"] as? NSNumber)?.doubleValue ?? 0 }
        guard pos.isFinite, pos > 0 || done else { return }
        let finishedIt = done || (dur > 0 && pos / dur > 0.95)
        bridge.emit("video-progress", ["id": id, "pos": pos, "dur": dur, "done": finishedIt])
    }

    private func ended() {
        reportProgress(done: true)
        // following someone: they decide what plays next (this device waits for them at the end)
        if WatchTogether.shared.isFollowing(self) { return }
        if index + 1 < queue.count {
            load(index + 1)
            player.play()
        } else {
            close()
        }
    }

    private func failed(_ error: Error?) {
        let title = item["title"] as? String ?? ""
        let msg = (error as NSError?)?.localizedDescription ?? "That file could not be played."
        bridge.emit("playback-error", ["title": title, "code": String((error as NSError?)?.code ?? 0),
                                       "details": String(describing: error), "message": "\(title): \(msg)"])
        close()
    }

    private var onTV = false
    private func placePicture() {
        guard !finished, let controller else { return }
        if let tv = ExternalScreen.shared.host() {
            onTV = true
            player.usesExternalPlaybackWhileExternalScreenIsActive = false // (drawn on the TV by Screenroom itself)
            layerView.removeFromSuperview()
            layerView.frame = tv.bounds
            tv.addSubview(layerView)
            controller.setExternal(true, name: "the TV")
        } else {
            let was = onTV
            onTV = false
            player.usesExternalPlaybackWhileExternalScreenIsActive = true
            layerView.removeFromSuperview()
            layerView.frame = controller.videoView.bounds
            controller.videoView.addSubview(layerView)
            if was { controller.setExternal(player.isExternalPlaybackActive, name: nil) }
        }
    }

    func stop() {
        guard !finished else { return }
        WatchTogether.shared.detach(self)
        finished = true
        reportProgress(done: false)
        player.pause()
        if onTV { ExternalScreen.shared.onChange = nil; ExternalScreen.shared.release(); layerView.removeFromSuperview() }
        if let t = timeObserver { player.removeTimeObserver(t); timeObserver = nil }
        if let t = tickObserver { player.removeTimeObserver(t); tickObserver = nil }
        rateObserver = nil
        externalObserver = nil
        UIApplication.shared.isIdleTimerDisabled = false
        if let o = endObserver { NotificationCenter.default.removeObserver(o); endObserver = nil }
        NotificationCenter.default.removeObserver(self, name: AVAudioSession.routeChangeNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: AVAudioSession.spatialPlaybackCapabilitiesChangedNotification, object: nil)
        statusObserver = nil
        player.replaceCurrentItem(with: nil)
        bridge.emit("video-ended", [:])
        if VideoPlayback.current === self { VideoPlayback.current = nil }
    }

}

/// A view whose layer shows an AVPlayer's picture.
final class PlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

/// The audio setup for films (both engines): a film soundtrack that may have 5.1 / 7.1 channels. Telling iPadOS the
/// app plays multichannel sound is what lets it offer Spatial Audio with head tracking on AirPods (and Dolby Atmos
/// for Atmos tracks Apple's engine plays).
func prepareFilmAudio() {
    let s = AVAudioSession.sharedInstance()
    try? s.setCategory(.playback, mode: .moviePlayback)
    try? s.setSupportsMultichannelContent(true)
    try? s.setActive(true)
    // ask for as many channels as the route can take (AirPods with Spatial Audio take more than two)
    try? s.setPreferredOutputNumberOfChannels(s.maximumOutputNumberOfChannels)
}

// ---- Watch together: what the timing (WatchTogetherCore.swift) asks of Apple's engine -------------------------------
extension VideoPlayback: WTPlayer {
    var wtPosition: Double? {
        let t = player.currentTime().seconds
        return t.isFinite && player.currentItem != nil ? t : nil
    }
    var wtAdvancing: Bool { player.timeControlStatus == .playing }
    var wtBusy: Bool { wtSeeking || wtStarting || player.currentItem?.status != .readyToPlay }
    var wtFingerprint: String? { fingerprint }
    var wtTitle: String { item["title"] as? String ?? "" }
    func wtPlay() { player.play() }
    func wtPlay(after delay: Double) {
        wtStartToken += 1
        let token = wtStartToken
        wtStarting = true
        let d = max(0, delay)
        if player.isExternalPlaybackActive {
            // (AirPlay: the TV keeps its own time, so just start then)
            DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in
                guard let self, self.wtStartToken == token else { return }
                self.player.play()
            }
        } else {
            // Apple's engine can start at an exact moment, allowing for the headphones' own delay itself
            player.automaticallyWaitsToMinimizeStalling = false // (required for that; the film is on the device)
            let clock = CMClockGetHostTimeClock()
            let when = CMTimeAdd(CMClockGetTime(clock), CMTime(seconds: d, preferredTimescale: 1_000_000_000))
            player.setRate(player.defaultRate, time: .invalid, atHostTime: when)
        }
        // (counted as busy until a moment after it has started)
        DispatchQueue.main.asyncAfter(deadline: .now() + d + 0.3) { [weak self] in
            guard let self, self.wtStartToken == token else { return }
            self.wtStarting = false
        }
    }
    func wtPause() {
        wtStartToken += 1
        wtStarting = false
        player.pause()
    }
    func wtSeek(to seconds: Double, thenPlay: Bool) {
        wtSeeking = true
        if !thenPlay { player.pause() }
        player.seek(to: CMTime(seconds: max(0, seconds), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, !self.finished else { return }
                self.wtSeeking = false
                if thenPlay { self.player.play() }
            }
        }
    }
    func wtSetRate(_ rate: Double) {
        // play() starts at the default rate; one already playing changes straight away
        player.defaultRate = Float(rate)
        if player.rate != 0 { player.rate = Float(rate) }
    }
    func wtHostCommand(_ command: String, _ value: Double) {
        switch command {
        case "play": player.play()
        case "pause": wtPause()
        case "seek":
            player.seek(to: CMTime(seconds: max(0, value), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        case "skip": skip(Int(value))
        case "next": next()
        default: break
        }
        controller?.poke()
    }
    func wtFollow(fingerprint fp: String, title: String) -> Bool {
        // (the host's next episode is almost always in this device's queue too, when both opened the same series)
        guard let i = queue.indices.first(where: { n in
            guard let path = queue[n]["path"] as? String else { return false }
            return WatchTogether.fingerprint(path) == fp
        }) else { return false }
        reportProgress(done: false)
        load(i)
        fingerprint = fp
        player.pause()
        return true
    }
}
