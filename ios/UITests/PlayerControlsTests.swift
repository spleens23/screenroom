import XCTest

/// Plays a film, lets the controls fade, taps the picture and checks they come back: for a film Apple's engine
/// plays and ones mpv's engine plays, and again after switching the soundtrack. Screenshots go to $SHOTS.
final class PlayerControlsTests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    private func save(_ name: String, _ app: XCUIApplication) {
        guard let dir = ProcessInfo.processInfo.environment["SHOTS"] else { return }
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent("ui-\(name).png"))
    }

    /// A system question (local network, notifications …) would swallow the first tap: answer it.
    private func dismissSystemAlerts() {
        let sb = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for _ in 0..<3 {
            let alert = sb.alerts.firstMatch
            guard alert.waitForExistence(timeout: 1) else { return }
            print("system alert: \(alert.label)")
            let b = ["Allow", "OK", "Allow While Using App", "Don’t Allow", "Don't Allow"].map { alert.buttons[$0] }.first { $0.exists } ?? alert.buttons.firstMatch
            b.tap()
        }
    }

    private func run(film: String, tag: String) {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-script",
            "api.state().then(s => { const f = s.library.find(i => /\(film)/.test(i.title || i.path)); f && api.play({ id: f.id }); })"]
        app.launch()
        let close = app.buttons["Close"]
        XCTAssertTrue(close.waitForExistence(timeout: 40), "\(tag): the player didn't open")
        save("\(tag)-1-start", app)
        dismissSystemAlerts()
        sleep(7) // the controls fade after 4 s
        save("\(tag)-2-faded", app)
        XCTAssertFalse(close.isHittable, "\(tag): controls didn't fade")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).tap()
        sleep(1)
        save("\(tag)-3-tapped", app)
        XCTAssertTrue(close.isHittable, "\(tag): a tap didn't bring the controls back")
        // switch the soundtrack, let them fade, tap again
        let tracks = app.buttons["Audio & subtitles"]
        if tracks.isHittable {
            tracks.tap()
            sleep(1)
            save("\(tag)-4-menu", app)
            let items = app.collectionViews.buttons.allElementsBoundByIndex.filter { $0.isHittable && $0.isEnabled }
            if items.count > 1 { items[1].tap() } else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.1)).tap() }
            sleep(7)
            save("\(tag)-5-after-switch-faded", app)
            XCTAssertFalse(close.isHittable, "\(tag): after the menu, the controls didn't fade")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).tap()
            sleep(1)
            save("\(tag)-6-after-switch-tapped", app)
            XCTAssertTrue(close.isHittable, "\(tag): after switching the soundtrack, a tap didn't bring the controls back")
            // and the play button still works
            let pause = app.buttons["Pause"]
            if pause.isHittable { pause.tap(); sleep(1); XCTAssertTrue(app.buttons["Play"].exists, "\(tag): pause didn't work") }
        }
        save("\(tag)-7-end", app)
        // close the player properly (test builds then note whether sound played)
        if !close.isHittable { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).tap() }
        if close.waitForExistence(timeout: 2), close.isHittable { close.tap(); sleep(2) }
        app.terminate()
    }

    /// Watch together: the button opens its sheet, and hosting the film shows it's waiting for others (another
    /// device can't join in the simulator; the timing itself is checked by ios/WatchTogetherSim).
    private func together(film: String, tag: String) {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-script",
            "api.state().then(s => { const f = s.library.find(i => /\(film)/.test(i.title || i.path)); f && api.play({ id: f.id }); })"]
        app.launch()
        let button = app.buttons["Watch together"]
        XCTAssertTrue(button.waitForExistence(timeout: 40), "\(tag): no Watch together button on the player")
        dismissSystemAlerts()
        if !button.isHittable { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).tap(); sleep(1) }
        button.tap()
        let host = app.buttons["together-host"]
        XCTAssertTrue(host.waitForExistence(timeout: 5), "\(tag): the Watch together sheet didn't open")
        sleep(2)
        save("\(tag)-together-1-sheet", app)
        // the film's fingerprint is worked out as it opens; give it a moment, then host
        sleep(2)
        host.tap()
        dismissSystemAlerts()
        let status = app.staticTexts["together-status"]
        let hosting = NSPredicate(format: "label BEGINSWITH 'Hosting'")
        expectation(for: hosting, evaluatedWith: status)
        waitForExpectations(timeout: 10) { e in if e != nil { print("\(tag): status is “\(status.label)”") } }
        save("\(tag)-together-2-hosting", app)
        XCTAssertTrue(app.buttons["together-stop"].exists, "\(tag): no Stop button while hosting")
        // close the sheet: the player shows it's waiting for others
        app.buttons["Done"].tap()
        sleep(1)
        if !app.buttons["Close"].isHittable { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).tap(); sleep(1) }
        save("\(tag)-together-3-player", app)
        let badge = app.staticTexts["together-badge"]
        XCTAssertTrue(badge.exists && badge.label.contains("waiting for others"), "\(tag): the player doesn't show it's hosting (“\(badge.label)”)")
        // stop from the sheet again
        app.buttons["Watch together"].tap()
        let stop = app.buttons["together-stop"]
        XCTAssertTrue(stop.waitForExistence(timeout: 5), "\(tag): no Stop button when the sheet opened again")
        stop.tap()
        XCTAssertTrue(app.buttons["together-host"].waitForExistence(timeout: 5), "\(tag): stopping didn't go back to Host this film")
        save("\(tag)-together-4-stopped", app)
        app.terminate()
    }

    func testWatchTogetherApple() { together(film: "Last Signal", tag: "apple") }
    func testWatchTogetherMPV() { together(film: "Desert Signal", tag: "vlc") }

    func testAppleEngineFilm() { run(film: "Last Signal", tag: "apple") }
    func testVLCFilm() { run(film: "Desert Signal", tag: "vlc") }
    func testVLCMP4Film() { run(film: "Harbor Lights", tag: "vlcmp4") }
    func testTrueHDInMP4() { run(film: "Night Ferry", tag: "truehd") }
}
