import AVFoundation
import AVKit
import UIKit
import MediaPlayer

/// The player screen: the picture, and Screenroom's controls over it (they fade after a few seconds; a tap
/// brings them back).
final class PlayerScreen: UIViewController {
    let videoView = UIView()
    var onClose: (() -> Void)?
    var onToggle: (() -> Void)?
    var onSkip: ((Int) -> Void)?
    var onSeek: ((Float) -> Void)?
    var onNext: (() -> Void)?
    var menuProvider: (() -> UIMenu?)?
    /// The Watch together button (opens its sheet).
    var onTogether: (() -> Void)?
    /// Called when the screen changes size (the mpv picture layer follows it).
    var onLayout: (() -> Void)?
    /// iPad: pinch out to fill the screen edge to edge (cropping the picture), pinch in to fit it again.
    var onFill: ((Bool) -> Void)?
    private(set) var fill = false

    // iOS 27: an app only gets a scene on a TV / monitor / XR glasses (to draw the film on, full screen) after a
    // view controller on screen registers a "scene accessory" for it; the Info.plist entry alone no longer does it.
    // Registered by the player while it's showing, so the TV shows the film while one plays and mirrors the phone
    // the rest of the time. (Kept as AnyObject: the type only exists on iOS 27.)
    private var tvAccessory: AnyObject?

    // ---- AirPods and Control Center: a press on the AirPods' stem (or Play / Pause in Control Center, on the Lock
    // Screen, or on a Bluetooth remote) pauses and plays the film; a double press skips ahead 10 seconds and a
    // triple press back 10, like the buttons on screen. Only while the player is showing. ------------------------
    /// true while a film's player is on screen (Parlor's music player leaves these presses to it then)
    static private(set) var showing = false
    private var remoteTargets: [(MPRemoteCommand, Any)] = []

    private func takeRemote() {
        guard remoteTargets.isEmpty else { return }
        PlayerScreen.showing = true
        let c = MPRemoteCommandCenter.shared()
        let on = { (cmd: MPRemoteCommand, run: @escaping (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus) in
            cmd.isEnabled = true
            self.remoteTargets.append((cmd, cmd.addTarget(handler: run)))
        }
        on(c.togglePlayPauseCommand) { [weak self] _ in self?.onToggle?(); return .success }
        on(c.pauseCommand) { [weak self] _ in if self?.playing == true { self?.onToggle?() }; return .success }
        on(c.playCommand) { [weak self] _ in if self?.playing == false { self?.onToggle?() }; return .success }
        on(c.nextTrackCommand) { [weak self] _ in self?.onSkip?(10); return .success }
        on(c.previousTrackCommand) { [weak self] _ in self?.onSkip?(-10); return .success }
        c.skipForwardCommand.preferredIntervals = [10]; c.skipBackwardCommand.preferredIntervals = [10]
        on(c.skipForwardCommand) { [weak self] _ in self?.onSkip?(10); return .success }
        on(c.skipBackwardCommand) { [weak self] _ in self?.onSkip?(-10); return .success }
        on(c.changePlaybackPositionCommand) { [weak self] e in
            guard let self, let e = e as? MPChangePlaybackPositionCommandEvent, self.duration > 0 else { return .commandFailed }
            self.onSeek?(Float(e.positionTime / self.duration))
            return .success
        }
    }

    private func giveBackRemote() {
        for (cmd, target) in remoteTargets { cmd.removeTarget(target) }
        remoteTargets = []
        PlayerScreen.showing = false
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        takeRemote()
        if #available(iOS 27.0, *), tvAccessory == nil {
            let c = UISceneConfiguration(name: "External", sessionRole: .windowExternalDisplayNonInteractive)
            c.delegateClass = MirrorSceneDelegate.self
            let reg = registerSceneAccessory(UISceneAccessory.externalNonInteractive(sceneConfiguration: c))
            reg.isEnabled = true
            tvAccessory = reg
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        giveBackRemote()
        if #available(iOS 27.0, *), let reg = tvAccessory as? UISceneAccessoryRegistration {
            reg.isEnabled = false
            unregisterSceneAccessory(reg)
            tvAccessory = nil
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // The picture stays clear of the notch, the Dynamic Island and the rounded corners unless you pinch to fill.
        videoView.frame = fill ? view.bounds : view.bounds.inset(by: view.safeAreaInsets)
        fitTogetherButton()
        onLayout?()
    }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        guard g.state == .ended else { return }
        let want = g.scale > 1
        guard want != fill else { return }
        fill = want
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        UIView.animate(withDuration: 0.25) {
            self.view.setNeedsLayout()
            self.view.layoutIfNeeded()
        }
        onFill?(fill)
    }

    private let ink = UIColor(red: 0.086, green: 0.067, blue: 0.051, alpha: 1)
    private let cream = UIColor(red: 0.953, green: 0.914, blue: 0.863, alpha: 1)
    private let muted = UIColor(red: 0.804, green: 0.741, blue: 0.675, alpha: 1)
    /// The accent colour picked in Settings (amber unless changed), for the progress bar and the play button.
    static var accent: UIColor?
    private let amber = PlayerScreen.accent ?? UIColor(red: 0.941, green: 0.655, blue: 0.227, alpha: 1)
    static func color(hex: String) -> UIColor? {
        var h = hex.trimmingCharacters(in: .whitespaces)
        if h.hasPrefix("#") { h.removeFirst() }
        if h.count == 3 { h = h.map { "\($0)\($0)" }.joined() }
        guard h.count == 6, let v = UInt32(h, radix: 16) else { return nil }
        return UIColor(red: CGFloat((v >> 16) & 255) / 255, green: CGFloat((v >> 8) & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
    }
    private let edge = UIColor(red: 0.353, green: 0.275, blue: 0.212, alpha: 1)

    /// Lets taps through where there's no control, so they reach the catcher underneath.
    private let overlay = PassthroughView()
    /// Fills the screen under the controls: a tap on the picture shows or hides them. (A plain control rather than
    /// a gesture recogniser, so nothing else on the screen can swallow the tap.)
    private let catcher = UIControl()
    private let panel = UIView()
    private let titleLabel = UILabel()
    private let subLabel = UILabel()
    private let soundBadge = BadgeLabel()
    /// Watching together: who with, and whether this device is in step
    private let togetherBadge = BadgeLabel()
    private let togetherButton = UIButton(type: .system)
    private let elapsed = UILabel()
    private let remaining = UILabel()
    private let slider = UISlider()
    private let playButton = UIButton(type: .system)
    private let nextButton = UIButton(type: .system)
    private let tracksButton = MenuButton(type: .system)
    /// AirPlay: send the film itself to an Apple TV or AirPlay TV (full screen, in the film's own shape), shown for
    /// the films Apple's engine plays
    private let airplay = AVRoutePickerView()
    /// "Playing on <TV>" over the black picture while the film plays on the TV
    private let externalView = UIStackView()
    private let externalLabel = UILabel()
    private var menuOpen = false
    private var playing = true
    private var hideTimer: Timer?
    private var scrubbing = false
    private var duration: Double = 0

    override var prefersStatusBarHidden: Bool { true }
    // on an iPhone a film plays on its side, whichever way the phone is held; an iPad turns freely
    private var phone: Bool { UIDevice.current.userInterfaceIdiom == .phone }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { phone ? .landscape : .all }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { phone ? .landscapeRight : super.preferredInterfaceOrientationForPresentation }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        videoView.backgroundColor = .black
        videoView.isUserInteractionEnabled = false
        videoView.frame = view.bounds
        videoView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(videoView)

        catcher.frame = view.bounds
        catcher.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        catcher.backgroundColor = .clear
        catcher.isAccessibilityElement = true
        catcher.accessibilityLabel = "Show or hide the controls"
        catcher.addTarget(self, action: #selector(tapped), for: .touchUpInside)
        // (no pinch to fill the screen on the phone any more: it blew the film up and pushed it off to the left)
        if !phone { view.addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))) }
        view.addSubview(catcher)
        overlay.frame = view.bounds
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(overlay)

        let close = roundButton(symbol: "xmark", size: 40, filled: false)
        close.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .touchUpInside)
        close.accessibilityLabel = "Close"

        airplay.prioritizesVideoDevices = true
        airplay.tintColor = cream
        airplay.activeTintColor = amber
        airplay.backgroundColor = ink.withAlphaComponent(0.6)
        airplay.layer.cornerRadius = 20
        airplay.layer.borderWidth = 1.2
        airplay.layer.borderColor = edge.cgColor
        airplay.isHidden = true
        airplay.accessibilityLabel = "AirPlay"
        airplay.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(airplay)

        let tv = UIImageView(image: UIImage(systemName: "tv", withConfiguration: UIImage.SymbolConfiguration(pointSize: 56, weight: .light)))
        tv.tintColor = muted
        externalLabel.font = UIFont(descriptor: UIFont.systemFont(ofSize: 22, weight: .semibold).fontDescriptor.withDesign(.serif)!, size: 22)
        externalLabel.textColor = cream
        externalLabel.textAlignment = .center
        externalLabel.numberOfLines = 2
        externalView.addArrangedSubview(tv)
        externalView.addArrangedSubview(externalLabel)
        externalView.axis = .vertical; externalView.alignment = .center; externalView.spacing = 14
        externalView.isHidden = true
        externalView.isUserInteractionEnabled = false
        externalView.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(externalView, aboveSubview: videoView)

        panel.backgroundColor = ink.withAlphaComponent(0.82)
        titleLabel.font = UIFont(descriptor: UIFont.systemFont(ofSize: 21, weight: .semibold).fontDescriptor.withDesign(.serif)!, size: 21)
        titleLabel.textColor = cream
        subLabel.font = .systemFont(ofSize: 14)
        subLabel.textColor = muted
        for l in [elapsed, remaining] { l.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular); l.textColor = muted }
        slider.minimumTrackTintColor = amber
        slider.maximumTrackTintColor = edge
        slider.thumbTintColor = cream
        slider.addTarget(self, action: #selector(scrubStart), for: .touchDown)
        slider.addTarget(self, action: #selector(scrubMove), for: .valueChanged)
        slider.addTarget(self, action: #selector(scrubEnd), for: [.touchUpInside, .touchUpOutside, .touchCancel])

        let back = roundButton(symbol: "gobackward.10", size: 42, filled: false)
        back.addAction(UIAction { [weak self] _ in self?.onSkip?(-10) }, for: .touchUpInside)
        back.accessibilityLabel = "Back 10 seconds"
        let fwd = roundButton(symbol: "goforward.10", size: 42, filled: false)
        fwd.addAction(UIAction { [weak self] _ in self?.onSkip?(10) }, for: .touchUpInside)
        fwd.accessibilityLabel = "Forward 10 seconds"
        styleRound(playButton, symbol: "pause.fill", size: 54, filled: true)
        sizeRound(playButton, 54)
        playButton.addAction(UIAction { [weak self] _ in self?.onToggle?() }, for: .touchUpInside)

        stylePill(tracksButton, title: "Audio & subtitles")
        tracksButton.showsMenuAsPrimaryAction = true
        // the controls stay while the menu is open, and fade again a few seconds after it closes
        tracksButton.onOpen = { [weak self] in self?.menuOpen = true; self?.hideTimer?.invalidate() }
        tracksButton.onClose = { [weak self] in self?.menuOpen = false; self?.poke() }
        tracksButton.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] done in
            done(self?.menuProvider?()?.children ?? [])
        }])
        fitTogetherButton()
        togetherButton.accessibilityLabel = "Watch together"
        togetherButton.addAction(UIAction { [weak self] _ in self?.onTogether?(); self?.poke() }, for: .touchUpInside)
        stylePill(nextButton, title: "Next episode")
        nextButton.addAction(UIAction { [weak self] _ in self?.onNext?() }, for: .touchUpInside)

        soundBadge.font = .systemFont(ofSize: 12, weight: .semibold)
        soundBadge.layer.cornerRadius = 9
        soundBadge.layer.masksToBounds = true
        soundBadge.isHidden = true
        togetherBadge.font = .systemFont(ofSize: 12, weight: .semibold)
        togetherBadge.layer.cornerRadius = 9
        togetherBadge.layer.masksToBounds = true
        togetherBadge.lineBreakMode = .byTruncatingTail // (the whole story is in the Watch together sheet)
        togetherBadge.isHidden = true
        togetherBadge.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) // (it's the one that gives way)
        let badges = UIStackView(arrangedSubviews: [soundBadge, togetherBadge])
        badges.spacing = 8; badges.alignment = .center
        let titles = UIStackView(arrangedSubviews: [titleLabel, subLabel, badges])
        titles.axis = .vertical; titles.spacing = 2; titles.alignment = .leading
        titles.setCustomSpacing(8, after: subLabel)
        let bar = UIStackView(arrangedSubviews: [elapsed, slider, remaining])
        bar.spacing = 12; bar.alignment = .center
        let transport = UIStackView(arrangedSubviews: [back, playButton, fwd])
        transport.spacing = 22; transport.alignment = .center
        let right = UIStackView(arrangedSubviews: [togetherButton, nextButton, tracksButton])
        right.spacing = 10; right.alignment = .center

        for v in [close, panel] as [UIView] { v.translatesAutoresizingMaskIntoConstraints = false; overlay.addSubview(v) }
        for v in [titles, bar, transport, right] as [UIView] { v.translatesAutoresizingMaskIntoConstraints = false; panel.addSubview(v) }
        let g = overlay.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            close.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 22),
            close.topAnchor.constraint(equalTo: g.topAnchor, constant: 16),
            airplay.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -22),
            airplay.topAnchor.constraint(equalTo: g.topAnchor, constant: 16),
            airplay.widthAnchor.constraint(equalToConstant: 40),
            airplay.heightAnchor.constraint(equalToConstant: 40),
            externalView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            externalView.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: -30),
            externalView.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.8),
            panel.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
            panel.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
            panel.bottomAnchor.constraint(equalTo: overlay.bottomAnchor),
            titles.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 28),
            titles.trailingAnchor.constraint(lessThanOrEqualTo: g.trailingAnchor, constant: -28),
            titles.topAnchor.constraint(equalTo: panel.topAnchor, constant: 14),
            bar.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 28),
            bar.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -28),
            bar.topAnchor.constraint(equalTo: titles.bottomAnchor, constant: 8),
            transport.centerXAnchor.constraint(equalTo: panel.centerXAnchor),
            transport.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 6),
            transport.bottomAnchor.constraint(equalTo: g.bottomAnchor, constant: -10),
            right.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -28),
            right.centerYAnchor.constraint(equalTo: transport.centerYAnchor),
            right.leadingAnchor.constraint(greaterThanOrEqualTo: transport.trailingAnchor, constant: 20),
        ])
        setTime(0, duration: 0)
        poke()
    }

    private func roundButton(symbol: String, size: CGFloat, filled: Bool) -> UIButton {
        let b = UIButton(type: .system)
        styleRound(b, symbol: symbol, size: size, filled: filled)
        sizeRound(b, size)
        return b
    }

    private func styleRound(_ b: UIButton, symbol: String, size: CGFloat, filled: Bool) {
        var c = UIButton.Configuration.plain()
        c.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: size * 0.36, weight: .semibold))
        c.baseForegroundColor = filled ? ink : cream
        c.background.backgroundColor = filled ? amber : ink.withAlphaComponent(0.6)
        c.background.strokeColor = filled ? .clear : edge
        c.background.strokeWidth = filled ? 0 : 1.2
        c.background.cornerRadius = size / 2
        b.configuration = c
    }

    private func sizeRound(_ b: UIButton, _ size: CGFloat) {
        b.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([b.widthAnchor.constraint(equalToConstant: size), b.heightAnchor.constraint(equalToConstant: size)])
    }

    /// The Watch together button says so in words only where there's room across (an iPad held sideways); a phone,
    /// or an iPad held upright, shows just its picture, so the other buttons keep their words on one line.
    private var togetherWords: Bool?
    private func fitTogetherButton() {
        let words = !phone && view.bounds.width >= 1100
        guard words != togetherWords else { return }
        togetherWords = words
        stylePill(togetherButton, title: words ? "Watch together" : "", symbol: "person.2.fill")
    }

    private func stylePill(_ b: UIButton, title: String, symbol: String? = nil) {
        var c = UIButton.Configuration.plain()
        var t = AttributedString(title); t.font = .systemFont(ofSize: 14, weight: .medium)
        c.attributedTitle = t
        if let symbol {
            c.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold))
            c.imagePadding = title.isEmpty ? 0 : 7
        }
        c.baseForegroundColor = cream
        c.background.backgroundColor = .clear
        c.background.strokeColor = edge
        c.background.strokeWidth = 1.2
        c.background.cornerRadius = 18
        c.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16)
        c.titleLineBreakMode = .byTruncatingTail // (never broken over several lines)
        b.configuration = c
        b.setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    func setTitle(_ title: String, subtitle: String) {
        titleLabel.text = title
        subLabel.text = subtitle
        subLabel.isHidden = subtitle.isEmpty
    }

    func setHasNext(_ has: Bool) { nextButton.isHidden = !has }

    /// Watching together: a line under the title (lit while it's working; grey while waiting or for a problem).
    func setTogether(_ text: String?, lit: Bool) {
        togetherBadge.text = text
        togetherBadge.isHidden = text == nil
        togetherBadge.textColor = lit ? ink : cream
        togetherBadge.backgroundColor = lit ? amber : edge.withAlphaComponent(0.9)
        togetherBadge.accessibilityLabel = text
        togetherBadge.accessibilityIdentifier = "together-badge"
    }

    /// The AirPlay button (films Apple's engine plays; the others can only be mirrored).
    func setAirPlayAvailable(_ on: Bool) { airplay.isHidden = !on }

    /// The film is playing on a TV: the phone shows where, and keeps the controls (it's the remote now).
    func setExternal(_ on: Bool, name: String?) {
        externalView.isHidden = !on
        externalLabel.text = on ? "Playing on \(name?.isEmpty == false ? name! : "the TV")" : nil
        if on { poke() }
    }

    /// What the soundtrack reaches your ears as: amber when it's Spatial Audio (AirPods, Beats), grey when not.
    func setSound(atmos: Bool, surround: Bool, appleEngine: Bool) {
        let (text, spatial) = PlayerScreen.soundText(atmos: atmos, surround: surround, appleEngine: appleEngine)
        soundBadge.text = text
        soundBadge.isHidden = text.isEmpty
        soundBadge.textColor = spatial ? ink : cream
        soundBadge.backgroundColor = spatial ? amber : edge.withAlphaComponent(0.9)
        soundBadge.accessibilityLabel = text
    }

    /// iOS plays sound as Spatial Audio only on headphones that do it (AirPods, Beats) with it switched on; the film's
    /// own Dolby Atmos reaches them only through Apple's engine (mpv's plays the surround channels under it).
    static func soundText(atmos: Bool, surround: Bool, appleEngine: Bool) -> (String, Bool) {
        let spatial = AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.isSpatialAudioEnabled }
        if spatial {
            if atmos && appleEngine { return ("Spatial Audio · Dolby Atmos", true) }
            if atmos || surround { return ("Spatial Audio · Surround", true) }
            return ("Spatial Audio · from Stereo", true)
        }
        if atmos { return ("Dolby Atmos · Spatial Audio off", false) }
        if surround { return ("Surround · Spatial Audio off", false) }
        return ("Stereo", false)
    }

    func setPlaying(_ playing: Bool) {
        trace("setPlaying(\(playing))")
        self.playing = playing
        styleRound(playButton, symbol: playing ? "pause.fill" : "play.fill", size: 54, filled: true)
        playButton.accessibilityLabel = playing ? "Pause" : "Play"
        if !playing { show(true) } else { poke() }
    }

    func setTime(_ pos: Double, duration d: Double) {
        duration = d
        elapsed.text = fmt(pos)
        remaining.text = "−" + fmt(max(0, d - pos))
        if !scrubbing && d > 0 { slider.value = Float(pos / d) }
    }

    private func fmt(_ t: Double) -> String {
        let s = Int(max(0, t)), h = s / 3600, m = s % 3600 / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }

    @objc private func scrubStart() { scrubbing = true; hideTimer?.invalidate() }
    @objc private func scrubMove() { if duration > 0 { elapsed.text = fmt(Double(slider.value) * duration) } }
    @objc private func scrubEnd() { scrubbing = false; onSeek?(slider.value); poke() }

    @objc private func tapped() {
        trace("tap (shown=\(shown), alpha=\(overlay.alpha), hidden=\(overlay.isHidden))")
        if shown { show(false) } else { poke() }
    }

    /// Show the controls for a few seconds.
    func poke() {
        show(true)
        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: false) { [weak self] _ in
            guard let self else { return }
            if self.scrubbing || self.menuOpen { self.poke(); return } // still in use: look again later
            if !self.playing { return } // paused: the controls stay up
            self.show(false)
        }
    }

    private var shown = true

    /// Hidden controls are taken out of the way entirely (not just faded), so the next tap always lands on the
    /// catcher and brings them back.
    private func show(_ on: Bool) {
        if on != shown { trace(on ? "show" : "hide") }
        shown = on
        if !on { hideTimer?.invalidate() }
        if on { overlay.isHidden = false }
        UIView.animate(withDuration: 0.25, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.overlay.alpha = on ? 1 : 0
        } completion: { _ in
            if !self.shown { self.overlay.isHidden = true }
        }
    }
}

/// Test builds note what the controls did (Library/Caches/ui.log, read by the automated check).
func trace(_ line: String) {
    #if DEBUG
    let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("ui.log")
    let data = Data("\(String(format: "%.2f", CACurrentMediaTime())) \(line)\n".utf8)
    if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(data); try? h.close() } else { try? data.write(to: url) }
    #endif
}

/// A view that only takes touches meant for what's on it.
final class PassthroughView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let v = super.hitTest(point, with: event)
        return v === self ? nil : v
    }
}

/// A button whose menu tells us when it opens and closes.
final class MenuButton: UIButton {
    var onOpen: (() -> Void)?
    var onClose: (() -> Void)?

    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration,
                                         animator: UIContextMenuInteractionAnimating?) {
        super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
        onOpen?()
    }

    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration,
                                         animator: UIContextMenuInteractionAnimating?) {
        super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
        onClose?()
    }
}

/// A small rounded badge with room around its words.
final class BadgeLabel: UILabel {
    private let pad = UIEdgeInsets(top: 3, left: 9, bottom: 3, right: 9)
    override func drawText(in rect: CGRect) { super.drawText(in: rect.inset(by: pad)) }
    override var intrinsicContentSize: CGSize {
        let s = super.intrinsicContentSize
        return CGSize(width: s.width + pad.left + pad.right, height: s.height + pad.top + pad.bottom)
    }
}
