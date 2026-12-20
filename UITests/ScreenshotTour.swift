import XCTest

/// Walks through every screen and saves screenshots for design review (docs/screenshots).
/// Run with Tools/screenshots.sh; skipped otherwise.
final class ScreenshotTour: XCTestCase {
    private var outDir: URL!
    private var signalDir: URL?

    override func setUpWithError() throws {
        continueAfterFailure = true
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["DOWNLINK_SCREENSHOTS"] != nil, "Set DOWNLINK_SCREENSHOTS=<dir> to run the tour")
        outDir = URL(fileURLWithPath: env["DOWNLINK_SCREENSHOTS"]!)
        if let dir = env["DOWNLINK_SIGNAL_DIR"] { signalDir = URL(fileURLWithPath: dir) }
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    }

    private func launch(_ args: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += args + ["-downlink.uitest", "1"]
        app.launch()
        return app
    }

    private func shot(_ app: XCUIApplication, _ name: String) {
        try? app.screenshot().pngRepresentation.write(to: outDir.appendingPathComponent("\(name).png"))
    }

    /// Asks Tools/screenshots.sh to do something to the camera and waits for it. False without the script.
    @discardableResult
    private func handshake(_ name: String, timeout: TimeInterval = 30) -> Bool {
        guard let dir = signalDir else { return false }
        FileManager.default.createFile(atPath: dir.appendingPathComponent(name).path, contents: nil)
        let done = dir.appendingPathComponent(name + ".done")
        let deadline = Date().addingTimeInterval(timeout)
        while !FileManager.default.fileExists(atPath: done.path) && Date() < deadline { usleep(200_000) }
        return FileManager.default.fileExists(atPath: done.path)
    }

    private func photoCount(_ app: XCUIApplication) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label MATCHES '[0-9]+ photos?'")).firstMatch
    }

    func testTour() throws {
        // 1. First run: not paired yet (real camera address, Bluetooth method).
        var app = launch(["-downlink.cameraIP", "192.168.0.1", "-downlink.method", "bluetooth"])
        sleep(2)
        shot(app, "1-pair")
        app.terminate()

        // 1b. Joining the camera's Wi-Fi (demo state, no camera needed).
        app = launch(["-downlink.demoJoinWiFi", "YES"])
        sleep(2)
        shot(app, "1b-join-wifi")
        app.swipeUp()
        sleep(1)
        shot(app, "1c-join-wifi-scrolled")
        app.terminate()

        // 1d. Connecting: nothing answers at this address, so it keeps trying with the loader up.
        // Two frames a moment apart, to catch the sweep and the camera's pulse mid-flight.
        app = launch(["-downlink.cameraIP", "127.0.0.2", "-downlink.method", "bluetooth"])
        sleep(2)
        shot(app, "1d-connecting")
        usleep(450_000)
        shot(app, "1e-connecting-pulse")
        app.terminate()

        // 2. Connected to the simulator, filtered to 3★ and 5★ (several ratings at once).
        let address = ProcessInfo.processInfo.environment["DOWNLINK_CAMERA_ADDRESS"] ?? "127.0.0.1"
        app = launch(["-downlink.cameraIP", address, "-downlink.method", "bluetooth"])
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label == 'X-T5' OR label == 'X-M5'")).firstMatch.waitForExistence(timeout: 30))
        pickRatings(app, [5, 3]) { sleep(1); self.shot(app, "7-filter-menu") }
        XCTAssertTrue(photoCount(app).waitForExistence(timeout: 60))
        sleep(6)
        shot(app, "2-connected")

        // 2b. Pick one photo, then a whole day: the compact Transfer pill appears.
        let select = app.buttons["Select"].firstMatch
        if select.waitForExistence(timeout: 5) { select.tap() }
        let day = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Select all from'")).firstMatch
        if day.waitForExistence(timeout: 5) { day.tap() }
        sleep(1)
        shot(app, "2b-selected")

        // 3. Every rating, scrolled: the photos pass under the top bar's fade.
        pickRatings(app, [])
        sleep(3)
        app.swipeUp()
        sleep(2)
        shot(app, "3-scrolled")
        app.swipeDown()
        app.swipeDown()
        sleep(1)

        // 2c. Transfer them: the progress capsule, then the summary.
        let transfer = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Transfer ' AND label ENDSWITH 'to Photos'")).firstMatch
        if transfer.waitForExistence(timeout: 5) {
            transfer.tap()
            shotMidTransfer(app)
            allowPhotosIfAsked()
            let saved = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'saved to Photos'")).firstMatch
            if saved.waitForExistence(timeout: 60) {
                sleep(1)
                shot(app, "2d-transferred")
                // Put the summary away so the later shots show the plain library.
                let dismiss = app.buttons["Dismiss"]
                if dismiss.exists { dismiss.tap(); sleep(1) }
            }
        }

        // 4. Lightbox.
        let cell = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'DSCF'")).firstMatch
        if cell.waitForExistence(timeout: 5) {
            cell.tap()
            sleep(4)
            shot(app, "4-lightbox")
            let close = app.buttons["Close"]
            XCTAssertTrue(close.waitForExistence(timeout: 3), "lightbox close button missing: \(app.debugDescription)")
            close.tap()
            sleep(1)
            XCTAssertFalse(app.buttons["Close"].exists, "lightbox didn't close")
        }

        // 5. Remote and Settings.
        app.tabBars.buttons["Remote"].tap()
        sleep(1)
        shot(app, "5-remote")
        app.tabBars.buttons["Settings"].tap()
        sleep(1)
        shot(app, "6-settings")

        // 2e. The camera drops out: the photos stay, a light sweeps under the name while it reconnects.
        app.tabBars.buttons["Transfer"].tap()
        sleep(1)
        if handshake("stop-camera") {
            sleep(6)
            shot(app, "2e-reconnecting")
            handshake("start-camera")
            let sweep = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Reconnecting'")).firstMatch
            expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: sweep)
            waitForExpectations(timeout: 60)
            sleep(1)
        }

        // 8. Back asks before disconnecting; then the camera stage with Connect.
        app.buttons["Back"].tap()
        let disconnect = app.buttons["Disconnect"]
        XCTAssertTrue(disconnect.waitForExistence(timeout: 5), "no disconnect confirmation")
        sleep(1)
        shot(app, "8-disconnect")
        disconnect.tap()
        XCTAssertTrue(app.buttons["Connect"].waitForExistence(timeout: 10), "didn't land on the connect screen")
        sleep(2)
        shot(app, "9-connect")

        // 9b. Connect again: vcam, like a camera after a goodbye, waits for OK to be pressed on it,
        // and the loader says so.
        app.buttons["Connect"].tap()
        if app.staticTexts["Press OK on the camera to allow access"].waitForExistence(timeout: 30) {
            sleep(1)
            shot(app, "9b-press-ok")
            app.buttons["Cancel"].tap()
        }
    }

    /// Waits for the progress capsule to be part-way full before taking 2c, so the shot shows
    /// a fill rather than "Starting" or the summary. Takes it anyway if the transfer runs past.
    private func shotMidTransfer(_ app: XCUIApplication) {
        let pill = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Transferring'")).firstMatch
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            guard pill.exists else { usleep(100_000); continue }
            let percent = Int((pill.value as? String)?.split(separator: " ").first ?? "") ?? 0
            if percent >= 25 { break }
            usleep(100_000)
        }
        shot(app, "2c-transferring")
    }

    /// The Photos permission prompt is shown by SpringBoard, outside the app.
    private func allowPhotosIfAsked() {
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        guard alert.waitForExistence(timeout: 2) else { return }
        for label in ["Allow Full Access", "Allow", "OK"] where alert.buttons[label].exists {
            alert.buttons[label].tap()
            return
        }
    }
}
