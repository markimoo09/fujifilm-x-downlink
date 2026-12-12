import XCTest

/// End-to-end test against the vcam camera simulator (see Tools/vcam.sh).
/// Skipped unless DARKSLIDE_VCAM=1 is set, since it needs the simulator running.
final class TransferFlowUITests: XCTestCase {
    private var signalDir: URL?

    override func setUpWithError() throws {
        continueAfterFailure = false
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["DARKSLIDE_VCAM"] == "1", "Set DARKSLIDE_VCAM=1 with vcam running to run this test")
        if let dir = env["DARKSLIDE_SIGNAL_DIR"] { signalDir = URL(fileURLWithPath: dir) }
    }

    private func launchApp() -> XCUIApplication {
        let app = XCUIApplication()
        addUIInterruptionMonitor(withDescription: "Permissions") { alert in
            for label in ["Allow Full Access", "Allow", "OK"] where alert.buttons[label].exists {
                alert.buttons[label].tap()
                return true
            }
            return false
        }
        // Point the app at the simulator on this Mac and start from a clean slate.
        app.launchArguments += ["-darkslide.cameraIP", "127.0.0.1", "-darkslide.method", "bluetooth", "-darkslide.uitest", "1"]
        app.launch()
        return app
    }

    /// Tells the host script to do something (e.g. restart the camera) and waits for it.
    private func handshake(_ name: String, timeout: TimeInterval = 60) {
        guard let dir = signalDir else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir.appendingPathComponent(name).path, contents: nil)
        let done = dir.appendingPathComponent(name + ".done")
        let deadline = Date().addingTimeInterval(timeout)
        while !FileManager.default.fileExists(atPath: done.path) && Date() < deadline { usleep(200_000) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: done.path), "host never finished \(name)")
    }

    func testFilterByRatingAndTransferSurvivesCameraRestart() throws {
        let app = launchApp()

        // Connects on its own when it becomes active.
        XCTAssertTrue(app.staticTexts["X-T5"].waitForExistence(timeout: 30), "never connected")

        // 4★ and up, JPEG only (the default type), any date.
        pickRatings(app, [4, 5])

        // Test card: ratings 0,5,3,4,1,5,2,4,0,5 -> five photos are 4★ or better.
        XCTAssertTrue(app.staticTexts["5 photos"].waitForExistence(timeout: 60), "rating filter result wrong")
        attachScreenshot(app, "filtered")

        // Nothing is picked until you pick it, and with nothing picked there's no Transfer button.
        XCTAssertFalse(transferPill(app).exists, "photos were selected without asking")
        let selectAll = app.buttons["Select all"]
        XCTAssertTrue(selectAll.waitForExistence(timeout: 10))
        selectAll.tap()
        XCTAssertTrue(app.staticTexts["5 of 5 selected"].waitForExistence(timeout: 10), "select all didn't pick the five")
        XCTAssertTrue(app.buttons["Deselect all"].exists)

        // Pull the rug: restart the camera. The app should notice and reconnect by itself.
        handshake("restart-camera")
        let transfer = app.buttons["Transfer 5 to Photos"]
        XCTAssertTrue(transfer.waitForExistence(timeout: 30))
        let enabled = NSPredicate(format: "isEnabled == true")
        expectation(for: enabled, evaluatedWith: transfer)
        waitForExpectations(timeout: 60)
        // Tapping in the same instant the button enables (right after the reconnect) can be dropped
        // by SwiftUI; a person can't tap that fast, so give it a beat like a human would.
        sleep(1)
        transfer.tap()
        allowPhotosIfAsked()

        let finished = app.staticTexts["5 saved to Photos."].waitForExistence(timeout: 120)
        if !finished { attachScreenshot(app, "transfer-stuck") }
        XCTAssertTrue(finished, "transfer didn't finish")
        attachScreenshot(app, "transferred")

        // What was sent is dropped from the selection, so doing it again can't create duplicates by accident.
        XCTAssertTrue(app.staticTexts["5 photos"].waitForExistence(timeout: 10), "selection count didn't clear after the transfer")
        XCTAssertFalse(transferPill(app).exists, "transferred photos stayed selected")

        // Back asks first, then disconnects for good: the connect screen shows and stays.
        app.buttons["Back"].tap()
        let disconnect = app.buttons["Disconnect"]
        XCTAssertTrue(disconnect.waitForExistence(timeout: 5), "no confirmation before disconnecting")
        disconnect.tap()
        let connect = app.buttons["Connect"]
        XCTAssertTrue(connect.waitForExistence(timeout: 10), "didn't land on the connect screen")
        sleep(4)
        XCTAssertTrue(connect.exists, "reconnected by itself after Disconnect")
        XCTAssertFalse(app.staticTexts["5 photos"].exists, "the photos stayed up after Disconnect")

        // Connect: the loader, then either the photos again or, as vcam does after a goodbye,
        // the camera holding the door until OK is pressed on it, which has to be said on screen.
        // Cancel there goes back to Connect.
        connect.tap()
        XCTAssertTrue(app.buttons["Cancel"].waitForExistence(timeout: 5) || app.staticTexts["5 photos"].exists,
                      "no loader after Connect")
        let photos = app.staticTexts["5 photos"]
        let ask = app.staticTexts["Press OK on the camera to allow access"]
        let deadline = Date().addingTimeInterval(60)
        while !photos.exists && !ask.exists && Date() < deadline { usleep(300_000) }
        XCTAssertTrue(photos.exists || ask.exists, "Connect neither brought the photos back nor said what the camera wants")
        if ask.exists {
            app.buttons["Cancel"].tap()
            XCTAssertTrue(connect.waitForExistence(timeout: 10), "Cancel didn't go back to Connect")
        }
    }

    /// The compact "Transfer N" capsule, which only shows once something is picked.
    private func transferPill(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Transfer ' AND label ENDSWITH 'to Photos'")).firstMatch
    }

    /// The Photos permission prompt is shown by SpringBoard, outside the app.
    private func allowPhotosIfAsked() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let alert = springboard.alerts.firstMatch
        guard alert.waitForExistence(timeout: 5) else { return }
        for label in ["Allow Full Access", "Allow", "OK"] where alert.buttons[label].exists {
            alert.buttons[label].tap()
            return
        }
    }

    private func attachScreenshot(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
        if let dir = signalDir {
            try? app.screenshot().pngRepresentation.write(to: dir.appendingPathComponent("\(name).png"))
        }
    }
}

/// Picks star ratings in the filter menu. The menu stays open while you tick, so close it after.
func pickRatings(_ app: XCUIApplication, _ stars: [Int], beforeClosing: (() -> Void)? = nil) {
    let pill = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Rating'")).firstMatch
    if !pill.label.contains("Any rating") {
        // Start clean. Picking "Any rating" closes the menu.
        pill.tap()
        app.buttons["Any rating"].tap()
    }
    pill.tap()
    for n in stars { app.buttons[n == 1 ? "1 star" : "\(n) stars"].tap() }
    beforeClosing?()
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08)).tap()
}
