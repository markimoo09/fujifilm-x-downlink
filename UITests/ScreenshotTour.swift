import XCTest

/// Walks through every screen and saves screenshots for design review (docs/screenshots).
/// Run with Tools/screenshots.sh; skipped otherwise.
final class ScreenshotTour: XCTestCase {
    private var outDir: URL!

    override func setUpWithError() throws {
        continueAfterFailure = true
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["DARKSLIDE_SCREENSHOTS"] != nil, "Set DARKSLIDE_SCREENSHOTS=<dir> to run the tour")
        outDir = URL(fileURLWithPath: env["DARKSLIDE_SCREENSHOTS"]!)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    }

    private func launch(_ args: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += args + ["-darkslide.uitest", "1"]
        app.launch()
        return app
    }

    private func shot(_ app: XCUIApplication, _ name: String) {
        try? app.screenshot().pngRepresentation.write(to: outDir.appendingPathComponent("\(name).png"))
    }

    func testTour() throws {
        // 1. First run: not paired yet (real camera address, Bluetooth method).
        var app = launch(["-darkslide.cameraIP", "192.168.0.1", "-darkslide.method", "bluetooth"])
        sleep(2)
        shot(app, "1-pair")
        app.terminate()

        // 1b. Joining the camera's Wi-Fi (demo state, no camera needed).
        app = launch(["-darkslide.demoJoinWiFi", "YES"])
        sleep(2)
        shot(app, "1b-join-wifi")
        app.swipeUp()
        sleep(1)
        shot(app, "1c-join-wifi-scrolled")
        app.terminate()

        // 2. Connected to the simulator, filtered to 3★ and 5★ (several ratings at once).
        app = launch(["-darkslide.cameraIP", "127.0.0.1", "-darkslide.method", "bluetooth"])
        XCTAssertTrue(app.staticTexts["X-T5"].waitForExistence(timeout: 30))
        pickRatings(app, [5, 3]) { sleep(1); self.shot(app, "7-filter-menu") }
        XCTAssertTrue(app.staticTexts["4 photos"].waitForExistence(timeout: 60))
        sleep(6)
        shot(app, "2-connected")

        // 3. Pick one photo, then a whole day.
        let select = app.buttons["Select"].firstMatch
        if select.waitForExistence(timeout: 5) { select.tap() }
        sleep(1)
        shot(app, "2b-one-selected")
        let day = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Select all from'")).firstMatch
        if day.waitForExistence(timeout: 5) { day.tap() }
        sleep(1)
        shot(app, "2c-day-selected")
        app.swipeUp()
        sleep(1)
        shot(app, "3-scrolled")
        app.swipeDown()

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
    }
}
