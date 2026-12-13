import UIKit
import AVFoundation
import MediaPlayer
import Libmpv

/// Plays what Apple's player can't (DTS and TrueHD sound, including TrueHD inside an MP4, MKV / AVI / WebM files,
/// films with .srt subtitles beside them) with mpv's engine, behind Screenroom's own controls: the title, a scrub
/// bar, back / forward 10 s, play / pause, an Audio & subtitles menu that switches tracks while the film plays,
/// and Next episode. Reports where you are every few seconds (Continue Watching) and goes on to the next
/// episode by itself.
final class MPVPlayback: NSObject {
    static var current: MPVPlayback?
    /// Players whose engine is still shutting down (kept alive until it has).
    private static var closing: [MPVPlayback] = []

    private let queue: [[String: Any]]
    private var index = 0
    private let audioLang: String
    private let subLang: String
    private let audioTrack: Int?
    private let bridge: Bridge
    private var mpv: OpaquePointer?
    /// mpv's events are read here; anything for the screen goes back to the main thread.
    private let events = DispatchQueue(label: "screenroom.mpv.events", qos: .userInitiated)
    private let metalLayer = MPVMetalLayer()
    private var controller: PlayerScreen!
    private var progressTimer: Timer?
    private var finished = false
    private var pos = 0.0
    private var dur = 0.0
    private var paused = false
    /// Watch together: this film's fingerprint (the same file on another device has the same one)
    fileprivate var fingerprint: String?
    /// Watch together: a file being opened, or a jump just asked for (mpv says it's seeking a moment later)
    fileprivate var wtLoading = false
    fileprivate var wtSeekAsked = 0.0
    /// Watch together: mpv's pitch-keeping filter, put in once (left in, so speeding up and back doesn't restart the sound)
    fileprivate var wtTempo = false
    /// Watch together: a start at an agreed moment is coming up (a pause cancels it)
    fileprivate var wtStarting = false
    fileprivate var wtStartToken = 0

    init(queue: [[String: Any]], audioLang: String, subLang: String, audioTrack: Int?, bridge: Bridge) {
        self.queue = queue
        self.audioLang = audioLang
        self.subLang = subLang
        self.audioTrack = audioTrack
        self.bridge = bridge
        super.init()
    }

    static func start(_ opts: [String: Any], queue q: [[String: Any]], from presenter: UIViewController, bridge: Bridge) {
        current?.stop()
        VideoPlayback.current?.stop()
        MusicPlayer.shared.pauseForVideo()
        let p = MPVPlayback(queue: q, audioLang: opts["audioLang"] as? String ?? "eng", subLang: opts["subLang"] as? String ?? "",
                            audioTrack: (opts["audioTrack"] as? NSNumber)?.intValue, bridge: bridge)
        current = p
        p.present(from: presenter)
    }

    private var item: [String: Any] { queue[index] }

    // the soundtrack playing (for the Spatial Audio badge)
    private var soundAtmos = false
    private var soundSurround = false
    @objc private func routeChanged() { DispatchQueue.main.async { [weak self] in self?.showSound(); self?.applySoundTiming() } }
    private func showSound() {
        guard !finished else { return }
        controller?.setSound(atmos: soundAtmos, surround: soundSurround, appleEngine: false)
    }
    /// Which soundtrack is playing: Dolby Atmos (from the film's description), and how many channels it has.
    private func readSound() {
        let aid = Int(getString("aid") ?? "") ?? 0
        let fmt = (item["fmt"] as? [String: Any])?["audio"] as? [String: Any]
        soundAtmos = aid > 0 && (fmt?[String(aid)] as? String) == "atmos"
        soundSurround = (Int(getString("current-tracks/audio/demux-channel-count") ?? "") ?? 0) > 2
        showSound()
    }

    private func present(from presenter: UIViewController) {
        prepareFilmAudio()
        NotificationCenter.default.addObserver(self, selector: #selector(routeChanged), name: AVAudioSession.routeChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(routeChanged), name: AVAudioSession.spatialPlaybackCapabilitiesChangedNotification, object: nil)
        controller = PlayerScreen()
        controller.modalPresentationStyle = .fullScreen
        controller.loadViewIfNeeded()
        metalLayer.frame = controller.videoView.bounds
        metalLayer.contentsScale = UIScreen.main.nativeScale
        metalLayer.framebufferOnly = true
        metalLayer.backgroundColor = UIColor.black.cgColor
        controller.videoView.layer.addSublayer(metalLayer)
        controller.onLayout = { [weak self] in
            guard let self, !self.onTV else { return }
            CATransaction.begin(); CATransaction.setDisableActions(true)
            self.metalLayer.frame = self.controller.videoView.bounds
            self.fitDrawable()
            CATransaction.commit()
        }
        // a TV on an HDMI adapter (or AirPlay mirroring): the picture goes onto it, full screen and in the film's
        // own shape, instead of a copy of the phone's screen; the phone keeps the controls
        ExternalScreen.shared.onChange = { [weak self] in DispatchQueue.main.async { self?.placePicture() } }
        placePicture()
        controller.onClose = { [weak self] in self?.close() }
        controller.onFill = { [weak self] f in self?.setString("panscan", f ? "1.0" : "0.0") }
        controller.onToggle = { [weak self] in self?.togglePause() }
        controller.onSkip = { [weak self] s in self?.skip(s) }
        controller.onSeek = { [weak self] f in self?.seek(to: f) }
        controller.onNext = { [weak self] in self?.next() }
        controller.menuProvider = { [weak self] in self?.tracksMenu() }
        WatchTogether.shared.attach(self, screen: controller)
        guard startEngine() else {
            bridge.emit("playback-error", ["title": item["title"] as? String ?? "", "code": "mpv", "details": "", "message": "The player couldn't start."])
            finished = true
            if MPVPlayback.current === self { MPVPlayback.current = nil }
            return
        }
        presenter.present(controller, animated: true) { [weak self] in self?.load(0) }
        progressTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.reportProgress(done: false) }
        UIApplication.shared.isIdleTimerDisabled = true
    }

    // ---- the engine ----------------------------------------------------------------------------------------
    private func startEngine() -> Bool {
        guard let h = mpv_create() else { return false }
        mpv = h
        var layer = metalLayer
        mpv_set_option(h, "wid", MPV_FORMAT_INT64, &layer)
        let opts: [(String, String)] = [
            ("vo", "gpu-next"), ("gpu-api", "vulkan"), ("gpu-context", "moltenvk"), ("hwdec", "videotoolbox"),
            ("video-rotate", "no"), ("idle", "yes"), ("keep-open", "no"), ("input-default-bindings", "no"),
            ("sub-auto", "fuzzy"), ("audio-file-auto", "no"), ("alang", langList(audioLang)),
            ("slang", subLang.isEmpty ? "" : langList(subLang)), ("subs-fallback", "yes"),
            // every channel of the soundtrack goes to iPadOS, which turns 5.1 / 7.1 into Spatial Audio (with head
            // tracking) on AirPods and folds it down to stereo for other headphones and speakers; "exclusive"
            // makes Screenroom the app that's playing (Control Center, Spatial Audio) instead of mixing with others
            ("audio-channels", "auto"), ("audio-exclusive", "yes"), ("demuxer-max-bytes", "150MiB"),
            // the sound goes out through AVFoundation (like Apple's own player), which is what turns 5.1 / 7.1 into
            // Spatial Audio with head tracking on AirPods and shows "Multichannel" in Control Center; the older
            // audio-unit route only ever offered stereo there
            ("ao", "avfoundation,audiounit"),
            // Big films (4K HDR remuxes, usually the TrueHD / Atmos ones) kept the phone so busy drawing the picture
            // that the sound wasn't handed over in time: it stuttered on AirPods (Bluetooth leaves the least slack)
            // and slipped out of step with the picture. The lighter drawing settings free the phone up (no visible
            // difference at TV / glasses distance), and the sound now has half a second waiting instead of a fifth,
            // with ten seconds of film read ahead.
            ("profile", "fast"), ("hdr-compute-peak", "no"),
            ("audio-buffer", "0.5"), ("demuxer-readahead-secs", "10"),
        ]
        for (k, v) in opts { mpv_set_option_string(h, k, v) }
        #if DEBUG
        mpv_request_log_messages(h, "warn")
        #endif
        guard mpv_initialize(h) >= 0 else { mpv_terminate_destroy(h); mpv = nil; return false }
        mpv_observe_property(h, 1, "time-pos", MPV_FORMAT_DOUBLE)
        mpv_observe_property(h, 2, "duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(h, 3, "pause", MPV_FORMAT_FLAG)
        mpv_observe_property(h, 4, "paused-for-cache", MPV_FORMAT_FLAG)
        mpv_set_wakeup_callback(h, { ctx in
            guard let ctx else { return }
            Unmanaged<MPVPlayback>.fromOpaque(ctx).takeUnretainedValue().drain()
        }, Unmanaged.passUnretained(self).toOpaque())
        return true
    }

    /// "eng" → "eng,en" (mpv matches a track's language by either form).
    private func langList(_ lang: String) -> String {
        guard !lang.isEmpty else { return "" }
        let two = Locale(identifier: lang).language.languageCode?.identifier(.alpha2) ?? ""
        return two.isEmpty || two == lang ? lang : "\(lang),\(two)"
    }

    private func command(_ args: [String]) {
        guard let h = mpv else { return }
        var cargs: [UnsafePointer<CChar>?] = args.map { UnsafePointer(strdup($0)) }
        cargs.append(nil)
        defer { for p in cargs { free(UnsafeMutablePointer(mutating: p)) } }
        mpv_command(h, &cargs)
    }

    private func setString(_ name: String, _ value: String) {
        guard let h = mpv else { return }
        mpv_set_property_string(h, name, value)
    }

    private func getString(_ name: String) -> String? {
        guard let h = mpv, let c = mpv_get_property_string(h, name) else { return nil }
        defer { mpv_free(c) }
        return String(cString: c)
    }

    private func setFlag(_ name: String, _ on: Bool) {
        guard let h = mpv else { return }
        var v: Int32 = on ? 1 : 0
        mpv_set_property(h, name, MPV_FORMAT_FLAG, &v)
    }

    private func drain() {
        events.async { [weak self] in
            while let self, let h = self.mpv {
                guard let ev = mpv_wait_event(h, 0) else { break }
                let e = ev.pointee
                if e.event_id == MPV_EVENT_NONE { break }
                self.handle(e)
            }
        }
    }

    private func handle(_ e: mpv_event) {
        switch e.event_id {
        case MPV_EVENT_PROPERTY_CHANGE:
            guard let p = UnsafeMutablePointer<mpv_event_property>(OpaquePointer(e.data))?.pointee else { return }
            let name = String(cString: p.name)
            if p.format == MPV_FORMAT_DOUBLE, let d = UnsafePointer<Double>(OpaquePointer(p.data))?.pointee {
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.finished else { return }
                    if name == "time-pos" { self.pos = d } else if name == "duration" { self.dur = d }
                    self.controller.setTime(self.pos, duration: self.dur > 0 ? self.dur : self.listedDuration)
                }
            } else if p.format == MPV_FORMAT_FLAG, let f = UnsafePointer<Int32>(OpaquePointer(p.data))?.pointee {
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.finished else { return }
                    if name == "pause" {
                        self.paused = f != 0
                        self.controller.setPlaying(!self.paused)
                        self.updateNowPlaying()
                    }
                }
            }
        case MPV_EVENT_FILE_LOADED:
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.finished else { return }
                self.wtLoading = false
                self.controller.setPlaying(!self.paused)
                self.updateNowPlaying()
                self.readSound()
                self.applySoundTiming()
            }
        case MPV_EVENT_END_FILE:
            guard let end = UnsafeMutablePointer<mpv_event_end_file>(OpaquePointer(e.data))?.pointee else { return }
            if end.reason == MPV_END_FILE_REASON_EOF {
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.finished else { return }
                    self.ended()
                }
            } else if end.reason == MPV_END_FILE_REASON_ERROR {
                let why = String(cString: mpv_error_string(end.error))
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.finished else { return }
                    let title = self.item["title"] as? String ?? ""
                    self.bridge.emit("playback-error", ["title": title, "code": "mpv", "details": why, "message": "\(title): this file couldn't be played (\(why))."])
                    self.close()
                }
            }
        case MPV_EVENT_LOG_MESSAGE:
            #if DEBUG
            if let m = UnsafeMutablePointer<mpv_event_log_message>(OpaquePointer(e.data))?.pointee {
                let line = "[\(String(cString: m.prefix))] \(String(cString: m.level)): \(String(cString: m.text))"
                MPVPlayback.log(line)
            }
            #endif
        default:
            break
        }
    }

    #if DEBUG
    /// Test builds keep mpv's warnings in Library/Caches/mpv.log (the automated check reads it).
    static func log(_ line: String) {
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("mpv.log")
        let data = Data((line.hasSuffix("\n") ? line : line + "\n").utf8)
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(data); try? h.close() } else { try? data.write(to: url) }
    }
    #endif

    private var listedDuration: Double { (item["duration"] as? NSNumber)?.doubleValue ?? 0 }

    // ---- films ---------------------------------------------------------------------------------------------
    private func load(_ i: Int) {
        index = i
        guard let path = item["path"] as? String else { return }
        pos = 0; dur = 0
        wtLoading = true
        fingerprint = nil
        WatchTogether.fingerprint(path) { [weak self] fp in
            guard let self, (self.item["path"] as? String) == path else { return }
            self.fingerprint = fp
        }
        var fileOpts: [String] = []
        let start = (item["start"] as? NSNumber)?.doubleValue ?? 0
        if start > 0 { fileOpts.append("start=\(String(format: "%.2f", start))") }
        if let n = audioTrack, n >= 1, i == 0 { fileOpts.append("aid=\(n)") }
        fileOpts.append(subLang.isEmpty ? "sid=no" : "sid=auto")
        command(["loadfile", path, "replace", "-1", fileOpts.joined(separator: ",")])
        setFlag("pause", false)
        let title = item["title"] as? String ?? ""
        let sub = [item["sub"] as? String, item["name"] as? String].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        controller.setTitle(title, subtitle: sub)
        controller.setHasNext(index + 1 < queue.count)
        controller.setTime(start, duration: listedDuration)
        updateNowPlaying()
        #if DEBUG
        MPVPlayback.log("== playing \(URL(fileURLWithPath: path).lastPathComponent)")
        #endif
    }

    // ---- controls --------------------------------------------------------------------------------------------
    private func togglePause() {
        // watching together, following someone: they're asked to (everyone pauses or plays)
        if WatchTogether.shared.forward("toggle", from: self) { controller.poke(); return }
        // hosting: playing again starts everyone together, a moment from now
        if paused, WatchTogether.shared.hostPlay(from: self) { controller.poke(); return }
        setFlag("pause", !paused)
    }

    private func skip(_ seconds: Int) {
        if WatchTogether.shared.forward("skip", Double(seconds), from: self) { controller.poke(); return }
        command(["seek", String(seconds), "relative"])
        controller.poke()
    }

    private func seek(to fraction: Float) {
        let d = dur > 0 ? dur : listedDuration
        guard d > 0 else { return }
        if WatchTogether.shared.forward("seek", d * Double(max(0, min(1, fraction))), from: self) { return }
        command(["seek", String(format: "%.2f", d * Double(max(0, min(1, fraction)))), "absolute"])
    }

    private func next() {
        guard index + 1 < queue.count else { return }
        if WatchTogether.shared.forward("next", from: self) { return }
        reportProgress(done: true)
        load(index + 1)
    }

    private struct Track { let id: Int; let type: String; let label: String; let selected: Bool }

    private func tracks() -> [Track] {
        let n = Int(getString("track-list/count") ?? "0") ?? 0
        var out: [Track] = []
        for i in 0..<n {
            let p = "track-list/\(i)/"
            guard let type = getString(p + "type"), let id = Int(getString(p + "id") ?? "") else { continue }
            let title = getString(p + "title") ?? ""
            let lang = getString(p + "lang") ?? ""
            let codec = (getString(p + "codec") ?? "").uppercased()
            let langName = lang.isEmpty ? "" : (Locale.current.localizedString(forLanguageCode: lang) ?? lang)
            var parts: [String] = []
            if !title.isEmpty { parts.append(title) }
            if !langName.isEmpty && !title.localizedCaseInsensitiveContains(langName) { parts.append(langName) }
            var detail = codec == "DCA" ? "DTS" : codec
            if type == "audio", let ch = Int(getString(p + "demux-channel-count") ?? "") {
                detail += ch == 8 ? " 7.1" : ch == 6 ? " 5.1" : ch == 2 ? " stereo" : ch == 1 ? " mono" : " \(ch)ch"
            }
            if getString(p + "external") == "yes" { detail += " (beside the film)" }
            if !detail.isEmpty { parts.append(detail) }
            let label = parts.isEmpty ? "Track \(id)" : parts.joined(separator: " · ")
            out.append(Track(id: id, type: type, label: label, selected: getString(p + "selected") == "yes"))
        }
        return out
    }

    /// The Audio & subtitles menu: every soundtrack and subtitle in the file (and beside it), the playing ones ticked.
    private func tracksMenu() -> UIMenu {
        let all = tracks()
        let audio: [UIAction] = all.filter { $0.type == "audio" }.map { t in
            UIAction(title: t.label, state: t.selected ? .on : .off) { [weak self] _ in
                self?.setString("aid", String(t.id)); self?.controller.poke()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self?.readSound() }
            }
        }
        let texts = all.filter { $0.type == "sub" }
        var subs: [UIAction] = []
        if !texts.isEmpty {
            subs.append(UIAction(title: "Off", state: texts.contains { $0.selected } ? .off : .on) { [weak self] _ in
                self?.setString("sid", "no"); self?.controller.poke()
            })
        }
        subs += texts.map { t in
            UIAction(title: t.label, state: t.selected ? .on : .off) { [weak self] _ in
                self?.setString("sid", String(t.id)); self?.controller.poke()
            }
        }
        if subs.isEmpty { subs = [UIAction(title: "None in this file", attributes: .disabled) { _ in }] }
        return UIMenu(title: "", children: [
            UIMenu(title: "Audio", options: .displayInline, children: audio.isEmpty ? [UIAction(title: "None", attributes: .disabled) { _ in }] : audio),
            UIMenu(title: "Subtitles", options: .displayInline, children: subs),
            UIMenu(title: "", options: .displayInline, children: [soundTimingMenu()]),
        ])
    }

    // ---- progress --------------------------------------------------------------------------------------------
    private func ended() {
        reportProgress(done: true)
        // following someone: they decide what plays next (this device waits for them at the end)
        if WatchTogether.shared.isFollowing(self) { return }
        if index + 1 < queue.count { load(index + 1) } else { close() }
    }

    private func reportProgress(done: Bool) {
        guard let id = item["id"] as? String else { return }
        let d = dur > 0 ? dur : listedDuration
        guard pos > 0 || done else { return }
        bridge.emit("video-progress", ["id": id, "pos": pos, "dur": d, "done": done || (d > 0 && pos / d > 0.95)])
        updateNowPlaying()
    }

    private func updateNowPlaying() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: item["title"] as? String ?? "",
            MPNowPlayingInfoPropertyElapsedPlaybackTime: pos,
            MPMediaItemPropertyPlaybackDuration: dur > 0 ? dur : listedDuration,
            MPNowPlayingInfoPropertyPlaybackRate: paused ? 0.0 : 1.0,
        ]
    }

    private var onTV = false
    /// mpv draws at the layer's drawable size, which doesn't follow the layer by itself once set: without this the
    /// film stays drawn at the phone's size (and shape) after moving to the TV.
    private func fitDrawable() {
        let b = metalLayer.bounds.size, k = metalLayer.contentsScale
        guard b.width > 1, b.height > 1 else { return }
        metalLayer.drawableSize = CGSize(width: (b.width * k).rounded(), height: (b.height * k).rounded())
    }
    private func placePicture() {
        guard !finished else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if let tv = ExternalScreen.shared.host() {
            onTV = true
            metalLayer.removeFromSuperlayer()
            metalLayer.contentsScale = ExternalScreen.shared.scale
            metalLayer.frame = ExternalScreen.shared.bounds
            tv.layer.addSublayer(metalLayer)
            fitDrawable()
            controller?.setExternal(true, name: "the TV")
        } else {
            onTV = false
            metalLayer.removeFromSuperlayer()
            metalLayer.contentsScale = UIScreen.main.nativeScale
            metalLayer.frame = controller.videoView.bounds
            controller.videoView.layer.addSublayer(metalLayer)
            fitDrawable()
            controller?.setExternal(false, name: nil)
        }
        CATransaction.commit()
    }

    // ---- sound timing: when the sound runs ahead of or behind the picture (Bluetooth headphones, some TVs),
    // nudged from the Audio & subtitles menu and remembered for that speaker or pair of headphones ----------
    private var routeKey: String {
        let out = AVAudioSession.sharedInstance().currentRoute.outputs.first
        return "soundTiming." + (out.map { "\($0.portType.rawValue).\($0.portName)" } ?? "default")
    }
    private func applySoundTiming() {
        setString("audio-delay", String(format: "%.2f", UserDefaults.standard.double(forKey: routeKey)))
    }
    private func soundTimingMenu() -> UIMenu {
        let cur = UserDefaults.standard.double(forKey: routeKey)
        let steps: [Double] = [-0.5, -0.4, -0.3, -0.2, -0.1, 0, 0.1, 0.2, 0.3, 0.4, 0.5]
        let actions = steps.map { v -> UIAction in
            let title = v == 0 ? "In time (no change)" : v < 0 ? String(format: "Sound %.1f s earlier", -v) : String(format: "Sound %.1f s later", v)
            return UIAction(title: title, state: abs(v - cur) < 0.01 ? .on : .off) { [weak self] _ in
                guard let self else { return }
                UserDefaults.standard.set(v, forKey: self.routeKey)
                self.applySoundTiming(); self.controller.poke()
            }
        }
        return UIMenu(title: "Sound timing", subtitle: cur == 0 ? "In time" : String(format: "%@%.1f s", cur < 0 ? "Earlier " : "Later ", abs(cur)), children: actions)
    }

    private func close() {
        stop()
        controller?.dismiss(animated: true)
    }

    func stop() {
        guard !finished else { return }
        WatchTogether.shared.detach(self)
        finished = true
        reportProgress(done: false)
        progressTimer?.invalidate(); progressTimer = nil
        ExternalScreen.shared.onChange = nil
        ExternalScreen.shared.release()
        NotificationCenter.default.removeObserver(self, name: AVAudioSession.routeChangeNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: AVAudioSession.spatialPlaybackCapabilitiesChangedNotification, object: nil)
        UIApplication.shared.isIdleTimerDisabled = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        bridge.emit("video-ended", [:])
        if MPVPlayback.current === self { MPVPlayback.current = nil }
        #if DEBUG
        // test builds note whether sound was decoded and played (the automated check reads it)
        MPVPlayback.log("== stats \(item["title"] as? String ?? "?"): audio=\(getString("audio-codec-name") ?? "-") audio-pts=\(getString("audio-pts") ?? "-") time=\(getString("time-pos") ?? "-") ao=\(getString("current-ao") ?? "-") out-channels=\(getString("audio-out-params/channel-count") ?? "-") session-max=\(AVAudioSession.sharedInstance().maximumOutputNumberOfChannels) vo=\(getString("current-vo") ?? "-") hwdec=\(getString("hwdec-current") ?? "-")")
        #endif
        // shut the engine down off the main thread; this player stays alive until it has
        if let h = mpv {
            mpv_set_wakeup_callback(h, nil, nil)
            MPVPlayback.closing.append(self)
            events.async { [weak self] in
                self?.mpv = nil
                mpv_terminate_destroy(h)
                DispatchQueue.main.async { MPVPlayback.closing.removeAll { $0 === self } }
            }
        }
    }
}

// ---- Watch together: what the timing (WatchTogetherCore.swift) asks of mpv's engine ---------------------------------
extension MPVPlayback: WTPlayer {
    private func getDouble(_ name: String) -> Double? {
        guard let h = mpv else { return nil }
        var v = 0.0
        return mpv_get_property(h, name, MPV_FORMAT_DOUBLE, &v) >= 0 ? v : nil
    }
    var wtPosition: Double? { wtLoading ? nil : getDouble("time-pos") }
    // "core-idle": paused, or waiting for the file / a jump
    var wtAdvancing: Bool { !wtLoading && getString("core-idle") == "no" }
    var wtBusy: Bool {
        wtLoading || wtStarting || ProcessInfo.processInfo.systemUptime - wtSeekAsked < 0.12 || getString("seeking") == "yes"
            || getString("paused-for-cache") == "yes"
    }
    var wtFingerprint: String? { fingerprint }
    var wtTitle: String { item["title"] as? String ?? "" }
    func wtPlay() { setFlag("pause", false) }
    func wtPlay(after delay: Double) {
        wtStartToken += 1
        let token = wtStartToken
        wtStarting = true
        let d = max(0, delay)
        DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in
            guard let self, self.wtStartToken == token else { return }
            self.setFlag("pause", false)
        }
        // (counted as busy until a moment after it has started: the sound takes a moment to get going)
        DispatchQueue.main.asyncAfter(deadline: .now() + d + 0.3) { [weak self] in
            guard let self, self.wtStartToken == token else { return }
            self.wtStarting = false
        }
    }
    func wtPause() {
        wtStartToken += 1
        wtStarting = false
        setFlag("pause", true)
    }
    func wtSeek(to seconds: Double, thenPlay: Bool) {
        wtSeekAsked = ProcessInfo.processInfo.systemUptime
        if !thenPlay { setFlag("pause", true) }
        command(["seek", String(format: "%.3f", max(0, seconds)), "absolute+exact"])
        if thenPlay { setFlag("pause", false) }
    }
    func wtSetRate(_ rate: Double) {
        // the pitch stays put; mpv would put its filter in and take it out each time the speed left or came back to
        // 1 (which restarts the sound), so it goes in once and stays
        if !wtTempo, rate != 1 { wtTempo = true; command(["af", "add", "@wt:scaletempo2"]) }
        setString("speed", String(format: "%.4f", rate))
    }
    func wtHostCommand(_ command: String, _ value: Double) {
        switch command {
        case "play": setFlag("pause", false)
        case "pause": wtPause()
        case "seek": self.command(["seek", String(format: "%.3f", max(0, value)), "absolute+exact"])
        case "skip": skip(Int(value))
        case "next": next()
        default: break
        }
        controller?.poke()
    }
    func wtFollow(fingerprint fp: String, title: String) -> Bool {
        guard let i = queue.indices.first(where: { n in
            guard let path = queue[n]["path"] as? String else { return false }
            return WatchTogether.fingerprint(path) == fp
        }) else { return false }
        reportProgress(done: false)
        load(i)
        fingerprint = fp
        setFlag("pause", true)
        return true
    }
}

/// The layer mpv draws the picture into (through MoltenVK).
final class MPVMetalLayer: CAMetalLayer {
    // MoltenVK sometimes sets the drawable to 1×1 to finish presenting; that would leave a tiny or flickering
    // picture (https://github.com/mpv-player/mpv/pull/13651).
    override var drawableSize: CGSize {
        get { super.drawableSize }
        set { if Int(newValue.width) > 1 && Int(newValue.height) > 1 { super.drawableSize = newValue } }
    }

    // turning on the screen's HDR mode only works from the main thread
    override var wantsExtendedDynamicRangeContent: Bool {
        get { super.wantsExtendedDynamicRangeContent }
        set {
            if Thread.isMainThread { super.wantsExtendedDynamicRangeContent = newValue }
            else { DispatchQueue.main.sync { super.wantsExtendedDynamicRangeContent = newValue } }
        }
    }
}
