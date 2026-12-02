import UIKit
import WebKit
import AVFoundation

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        Storage.shared.prepare()
        _ = ExternalScreen.shared // listening for a TV / glasses from the start
        return true
    }

    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        // A TV on an HDMI adapter (or a mirrored screen): no second Screenroom on it. With no window of the app's
        // own there, iOS mirrors the phone, and a playing film is sent to the TV full screen by itself.
        if session.role != .windowApplication {
            let c = UISceneConfiguration(name: "External", sessionRole: session.role)
            c.delegateClass = MirrorSceneDelegate.self
            return c
        }
        let c = UISceneConfiguration(name: "Default", sessionRole: session.role)
        c.delegateClass = SceneDelegate.self
        return c
    }
}

/// The scene iOS offers for a TV or monitor (an HDMI adapter, or a mirrored screen). Normally left empty, so the
/// TV shows the phone, and films Apple's player plays go to it full screen by themselves. Films the other engine
/// (mpv) plays are drawn straight onto it, full screen, while they play (ExternalScreen).
final class MirrorSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        if let ws = scene as? UIWindowScene { ExternalScreen.shared.connected(ws) }
    }
    func sceneDidDisconnect(_ scene: UIScene) { ExternalScreen.shared.disconnected(scene) }
}

/// The TV, while one is connected: a full-screen black window on it for a film's picture, only while a film
/// plays there (otherwise the TV mirrors the phone).
final class ExternalScreen {
    static let shared = ExternalScreen()
    private(set) weak var scene: UIWindowScene?
    private var window: UIWindow?
    /// Told when a TV is connected or disconnected (the playing film moves its picture).
    var onChange: (() -> Void)?

    private init() {
        // Also listen for the TV's scene directly, in case iOS hands it over without going through
        // MirrorSceneDelegate (whichever comes first wins; the same scene twice is harmless).
        NotificationCenter.default.addObserver(forName: UIScene.willConnectNotification, object: nil, queue: .main) { [weak self] n in
            if let ws = n.object as? UIWindowScene, ExternalScreen.isTV(ws) { self?.connected(ws) }
        }
        NotificationCenter.default.addObserver(forName: UIScene.didDisconnectNotification, object: nil, queue: .main) { [weak self] n in
            if let s = n.object as? UIScene { self?.disconnected(s) }
        }
    }
    static func isTV(_ s: UIWindowScene) -> Bool { s.session.role != .windowApplication }

    func connected(_ s: UIWindowScene) {
        guard s !== scene else { return }
        scene = s; window = nil
        onChange?()
    }
    func disconnected(_ s: UIScene) {
        guard s === scene else { return }
        scene = nil; window = nil
        onChange?()
    }
    /// The view to draw the film into, full screen on the TV (nil: no TV).
    func host() -> UIView? {
        if scene == nil {
            // (connected before anyone was listening, or handed over without telling the delegate)
            scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { ExternalScreen.isTV($0) }
        }
        guard let s = scene else { return nil }
        if window == nil {
            let w = UIWindow(windowScene: s)
            let vc = UIViewController()
            vc.view.backgroundColor = .black
            w.rootViewController = vc
            w.frame = s.screen.bounds
            w.isHidden = false
            window = w
        }
        // the TV's own size (not the phone's): the window and the view the film is drawn into fill it
        window?.frame = s.screen.bounds
        window?.rootViewController?.view.frame = s.screen.bounds
        return window?.rootViewController?.view
    }
    var scale: CGFloat { scene?.screen.nativeScale ?? UIScreen.main.nativeScale }
    var bounds: CGRect { scene?.screen.bounds ?? .zero }
    /// The TV's picture size in pixels (what the film is drawn at).
    var pixels: CGSize { let b = bounds; return CGSize(width: b.width * scale, height: b.height * scale) }
    /// Back to mirroring the phone.
    func release() {
        // detaching the window from the TV's scene is what hands the TV back to mirroring (Apple, TN3187)
        window?.isHidden = true
        window?.windowScene = nil
        window = nil
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private let screen = ScreenController()

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let ws = scene as? UIWindowScene else { return }
        let w = UIWindow(windowScene: ws)
        w.rootViewController = screen
        w.backgroundColor = .black
        w.makeKeyAndVisible()
        window = w
        bringIn(options.urlContexts)
    }

    // AirDrop, "Open in Screenroom", Share → Screenroom
    func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        bringIn(contexts)
    }

    private func bringIn(_ contexts: Set<UIOpenURLContext>) {
        guard !contexts.isEmpty else { return }
        var n = 0
        for c in contexts { n += screen.importer.bringIn(c.url, copy: c.options.openInPlace) }
        n += screen.importer.tidyInbox()
        if n > 0 { screen.filesChanged() }
    }

    func sceneWillEnterForeground(_ scene: UIScene) {
        // Finder, the Files app or AirDrop may have added something while Screenroom was away. Parlor looks again
        // only when something actually changed (otherwise it waits for Settings › Rescan music).
        // Screenroom does the same for films: opening the app doesn't read the library again (Settings › Rescan does).
        let n = screen.importer.tidyInbox()
        if n > 0 { screen.filesChanged(); return }
        // (and when a quick look shows the folder changed: a film or song added, a moving cover, an album taken out …)
        Task.detached(priority: .utility) {
            if isParlorApp ? Scanner.shared.musicChanged() : Scanner.shared.videosChanged() { await MainActor.run { self.screen.filesChanged() } }
        }
    }
}

/// The whole app is one full-screen page: the same screens as the desktop Screenroom and Parlor.
final class ScreenController: UIViewController, WKNavigationDelegate, UIDropInteractionDelegate {
    let bridge = Bridge()
    let importer = Importer()
    private var web: WKWebView!
    private var loaded = false

    override func loadView() {
        let cfg = WKWebViewConfiguration()
        cfg.userContentController.add(bridge, name: "screenroom")
        cfg.userContentController.addUserScript(WKUserScript(source: "window.S_IOS = true; window.SR_APP = '\(appKind)';", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        // Page errors are kept in a small log (Library/Caches/page-errors.log), and a problem while the screens start
        // up is shown on screen, so it can be reported instead of leaving a half-drawn page.
        cfg.userContentController.addUserScript(WKUserScript(source: """
            (() => { const t0 = Date.now();
              const log = (m) => { try { window.webkit.messageHandlers.screenroom.postMessage({ id: 0, method: 'debugLog', args: JSON.stringify([String(m)]) }); } catch (e) {} };
              const show = (m) => { if (Date.now() - t0 > 20000) return; const put = () => { let b = document.getElementById('ios-problem');
                if (!b) { b = document.createElement('div'); b.id = 'ios-problem'; b.style.cssText = 'position:fixed;left:16px;right:16px;bottom:16px;z-index:99999;background:#3A1E16;color:#FFE2D6;border:1px solid #D2553A;border-radius:14px;padding:14px 18px;font:15px -apple-system,sans-serif;white-space:pre-wrap;max-height:40vh;overflow:auto';
                  b.onclick = () => b.remove(); document.body.appendChild(b); b.textContent = 'Screenroom hit a problem starting up (tap to hide). Please send a screenshot of this:'; }
                b.textContent += '\\n• ' + m; }; document.body ? put() : addEventListener('DOMContentLoaded', put); };
              const report = (m) => { log(m); show(m); }; window.__iosReport = report;
              window.addEventListener('error', (e) => (e.message === 'Script error.' ? log : report)('error: ' + e.message + ' @ ' + String(e.filename).split('/').slice(-2).join('/') + ':' + e.lineno));
              window.addEventListener('unhandledrejection', (e) => report('rejection: ' + (e.reason && (e.reason.stack || e.reason.message) || e.reason)));
              const ce = console.error; console.error = (...a) => { log('console: ' + a.join(' ')); ce.apply(console, a); }; })();
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        cfg.setURLSchemeHandler(LocalFiles(), forURLScheme: LocalFiles.scheme)
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        let v = WKWebView(frame: .zero, configuration: cfg)
        v.isOpaque = false
        v.backgroundColor = .black
        v.scrollView.backgroundColor = .black
        v.scrollView.contentInsetAdjustmentBehavior = .never
        v.scrollView.bounces = false
        // (the page is laid out for the screen's width: no zooming, so turning the device never leaves it zoomed in
        // or pushed sideways)
        v.scrollView.minimumZoomScale = 1
        v.scrollView.maximumZoomScale = 1
        v.allowsBackForwardNavigationGestures = false
        v.navigationDelegate = self
        #if DEBUG
        if #available(iOS 16.4, *) { v.isInspectable = true }
        #endif
        web = v
        bridge.web = v
        bridge.host = self
        // The page sits in a plain view that takes films, songs and folders dropped onto Screenroom (from Files,
        // in Split View or Stage Manager). The web view's own drop handling is taken out so drops reach it.
        let root = UIView()
        root.backgroundColor = .black
        v.frame = root.bounds
        v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        root.addSubview(v)
        root.addInteraction(UIDropInteraction(delegate: self))
        view = root
    }

    // Turned between landscape and portrait: back to full size at the left edge, and the page lays itself out again.
    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            guard let v = self?.web else { return }
            v.scrollView.setZoomScale(1, animated: false)
            if v.scrollView.contentOffset.x != 0 { v.scrollView.contentOffset.x = 0 }
            v.evaluateJavaScript("window.scrollTo(0, window.scrollY); window.dispatchEvent(new Event('resize'));", completionHandler: nil)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        removeWebDrops(web)
    }

    private func removeWebDrops(_ v: UIView) {
        for i in v.interactions where i is UIDropInteraction { v.removeInteraction(i) }
        for sub in v.subviews { removeWebDrops(sub) }
    }

    func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
        session.hasItemsConforming(toTypeIdentifiers: Importer.dropTypes)
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
        UIDropProposal(operation: .copy)
    }

    func dropInteraction(_ interaction: UIDropInteraction, performDrop session: UIDropSession) {
        bridge.emit("notice", "Importing…")
        importer.takeDrop(session.items.map { $0.itemProvider }) { [weak self] n in
            self?.bridge.emit("notice", n > 0 ? "Added \(n) \(n == 1 ? "file" : "files")" : "Nothing to add there: films and songs only")
            self?.filesChanged()
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let st = Storage.shared
        let index = st.web.appendingPathComponent("renderer/index.html")
        // The page may read anything in the app's own folder: its screens, cover art, and the films' pictures.
        web.loadFileURL(index, allowingReadAccessTo: URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded = true
        #if DEBUG
        // Test builds can be driven from the command line: --ui-script "<JavaScript>" runs once the page is up.
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "--ui-script"), i + 1 < args.count {
            let js = args[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { webView.evaluateJavaScript(js, completionHandler: nil) }
        }
        #endif
    }

    // Links never navigate away from the app.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if action.navigationType == .linkActivated, let url = action.request.url, url.scheme == "https" {
            UIApplication.shared.open(url)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(action.request.url?.isFileURL == true ? .allow : .cancel)
    }

    func filesChanged() {
        if loaded { bridge.emit("files-changed", [:]) }
    }

    // Screenroom is a cinema: no clock. Parlor keeps the clock and battery visible, in the colour the screen asks for.
    override var prefersStatusBarHidden: Bool { !isParlorApp }
    override var prefersHomeIndicatorAutoHidden: Bool { !isParlorApp }
    private var statusDark = true
    override var preferredStatusBarStyle: UIStatusBarStyle { statusDark ? .darkContent : .lightContent }
    func setStatusBar(dark: Bool) {
        guard dark != statusDark else { return }
        statusDark = dark
        UIView.animate(withDuration: 0.25) { self.setNeedsStatusBarAppearanceUpdate() }
    }
}
