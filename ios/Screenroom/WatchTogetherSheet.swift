import UIKit

/// The Watch together sheet (from the button on the player): host the film that's playing, or join someone nearby
/// who's hosting the same film; then who's watching and whether this device is in step.
final class WatchTogetherSheet: UIViewController {
    private let ink = UIColor(red: 0.086, green: 0.067, blue: 0.051, alpha: 1)
    private let cream = UIColor(red: 0.953, green: 0.914, blue: 0.863, alpha: 1)
    private let muted = UIColor(red: 0.804, green: 0.741, blue: 0.675, alpha: 1)
    private let edge = UIColor(red: 0.353, green: 0.275, blue: 0.212, alpha: 1)
    private let amber = PlayerScreen.accent ?? UIColor(red: 0.941, green: 0.655, blue: 0.227, alpha: 1)

    private let stack = UIStackView()
    private let statusLabel = UILabel()
    private let detailLabel = UILabel()
    private let mainButton = UIButton(type: .system)
    private let nearbyHeader = UILabel()
    private let nearbyList = UIStackView()
    private let wt = WatchTogether.shared

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        UIDevice.current.userInterfaceIdiom == .phone ? .landscape : .all
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = ink

        let title = UILabel()
        title.text = "Watch together"
        title.font = UIFont(descriptor: UIFont.systemFont(ofSize: 24, weight: .semibold).fontDescriptor.withDesign(.serif)!, size: 24)
        title.textColor = cream
        title.accessibilityTraits = .header

        let done = UIButton(type: .system)
        var dc = UIButton.Configuration.plain()
        var dt = AttributedString("Done"); dt.font = .systemFont(ofSize: 16, weight: .semibold)
        dc.attributedTitle = dt
        dc.baseForegroundColor = amber
        done.configuration = dc
        done.addAction(UIAction { [weak self] _ in self?.dismiss(animated: true) }, for: .touchUpInside)
        let top = UIStackView(arrangedSubviews: [title, UIView(), done])
        top.alignment = .center

        let intro = UILabel()
        intro.text = "Watch this film in step with someone nearby, each of you with your own headphones and Spatial Audio. "
            + "No Wi-Fi network needed, so it works on a plane: just keep Wi-Fi and Bluetooth switched on (they can stay on in Airplane Mode)."
        intro.font = .systemFont(ofSize: 15)
        intro.textColor = muted
        intro.numberOfLines = 0

        statusLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        statusLabel.textColor = cream
        statusLabel.numberOfLines = 0
        statusLabel.accessibilityIdentifier = "together-status"
        detailLabel.font = .systemFont(ofSize: 15)
        detailLabel.textColor = muted
        detailLabel.numberOfLines = 0

        mainButton.addAction(UIAction { [weak self] _ in self?.mainTapped() }, for: .touchUpInside)

        nearbyHeader.text = "NEARBY"
        nearbyHeader.font = .systemFont(ofSize: 12, weight: .semibold)
        nearbyHeader.textColor = muted
        nearbyList.axis = .vertical
        nearbyList.spacing = 8

        for v in [top, intro, statusLabel, detailLabel, mainButton, nearbyHeader, nearbyList] { stack.addArrangedSubview(v) }
        stack.axis = .vertical
        stack.spacing = 14
        stack.setCustomSpacing(4, after: statusLabel)
        stack.setCustomSpacing(18, after: mainButton)
        stack.setCustomSpacing(8, after: nearbyHeader)

        let scroll = UIScrollView()
        scroll.alwaysBounceVertical = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        scroll.addSubview(stack)
        let g = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: g.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: g.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: view.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 22),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -24),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -48),
        ])

        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: WatchTogether.changed, object: nil)
        refresh()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if wt.engine.role != .host { wt.browse(true) }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        wt.browse(false)
    }

    private func mainTapped() {
        switch wt.engine.role {
        case .idle:
            wt.browse(false)
            wt.host()
        case .host, .guest:
            wt.stop()
            wt.browse(true)
        }
        refresh()
    }

    @objc private func refresh() {
        let s = wt.engine.status
        let problem = s.problem ?? wt.linkProblem
        switch s.role {
        case .idle:
            statusLabel.text = problem ?? "Host this film, or join someone near you who's hosting it."
            detailLabel.text = "The other person opens the same film on their device (their own copy of the same file), taps Watch together, then joins you."
            style(mainButton, "Host this film", filled: true, id: "together-host")
        case .host:
            if s.guests.isEmpty {
                statusLabel.text = "Hosting. Waiting for others to join…"
                detailLabel.text = "On the other device: open the same film, tap Watch together, then tap \(UIDevice.current.name) under Nearby."
            } else {
                statusLabel.text = "Watching together with \(WatchTogether.list(s.guests))"
                detailLabel.text = "Play, pause and skip work from any device. Everyone follows this one."
            }
            if let problem { detailLabel.text = problem }
            style(mainButton, "Stop watching together", filled: false, id: "together-stop")
        case .guest:
            let h = s.hostName.isEmpty ? "the host" : s.hostName
            if !s.joined {
                statusLabel.text = "Joining \(h)…"
                detailLabel.text = problem ?? "Keep the devices near each other."
            } else {
                statusLabel.text = "Watching together with \(h)"
                var line = s.inStep ? "In step" : "Catching up"
                if let d = s.drift, s.inStep { line += String(format: " (within %.0f ms)", max(1, abs(d) * 1000)) }
                detailLabel.text = problem ?? line + ". Play, pause and skip here work for everyone."
            }
            style(mainButton, "Leave", filled: false, id: "together-leave")
        }

        // devices around that are hosting (only while not watching together already)
        let showNearby = s.role == .idle
        nearbyHeader.isHidden = !showNearby
        nearbyList.isHidden = !showNearby
        for v in nearbyList.arrangedSubviews { v.removeFromSuperview() }
        guard showNearby else { return }
        if wt.nearby.isEmpty {
            let l = UILabel()
            l.text = "Looking for iPhones and iPads hosting a film…"
            l.font = .systemFont(ofSize: 15)
            l.textColor = muted
            l.numberOfLines = 0
            nearbyList.addArrangedSubview(l)
        }
        for n in wt.nearby {
            let same = wt.sameFilm(n)
            let b = UIButton(type: .system)
            var c = UIButton.Configuration.plain()
            var t = AttributedString(n.name); t.font = .systemFont(ofSize: 16, weight: .semibold)
            c.attributedTitle = t
            var sub = AttributedString((n.title.isEmpty ? "A film" : n.title) + (same ? " · the same film · tap to join" : " · a different film from this one"))
            sub.font = .systemFont(ofSize: 13)
            c.attributedSubtitle = sub
            c.titleAlignment = .leading
            c.image = UIImage(systemName: same ? "person.2.fill" : "exclamationmark.circle")
            c.imagePadding = 12
            c.baseForegroundColor = same ? cream : muted
            c.background.backgroundColor = edge.withAlphaComponent(0.35)
            c.background.strokeColor = same ? amber : edge
            c.background.strokeWidth = 1.2
            c.background.cornerRadius = 14
            c.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16)
            b.configuration = c
            b.contentHorizontalAlignment = .leading
            b.accessibilityIdentifier = "together-nearby"
            b.addAction(UIAction { [weak self] _ in self?.wt.join(n); self?.refresh() }, for: .touchUpInside)
            nearbyList.addArrangedSubview(b)
        }
    }

    private func style(_ b: UIButton, _ title: String, filled: Bool, id: String) {
        var c = UIButton.Configuration.plain()
        var t = AttributedString(title); t.font = .systemFont(ofSize: 16, weight: .semibold)
        c.attributedTitle = t
        c.baseForegroundColor = filled ? ink : cream
        c.background.backgroundColor = filled ? amber : .clear
        c.background.strokeColor = filled ? .clear : edge
        c.background.strokeWidth = filled ? 0 : 1.2
        c.background.cornerRadius = 22
        c.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 22, bottom: 12, trailing: 22)
        b.configuration = c
        b.accessibilityLabel = title
        b.accessibilityIdentifier = id
    }
}
