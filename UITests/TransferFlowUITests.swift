import XCTest

/// End-to-end test against the vcam camera simulator (see Tools/vcam.sh).
/// Skipped unless DOWNLINK_VCAM=1 is set, since it needs the simulator running.
final class TransferFlowUITests: XCTestCase {
    private var signalDir: URL?

    override func setUpWithError() throws {
        continueAfterFailure = false
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["DOWNLINK_VCAM"] == "1", "Set DOWNLINK_VCAM=1 with vcam running to run this test")
        if let dir = env["DOWNLINK_SIGNAL_DIR"] { signalDir = URL(fileURLWithPath: dir) }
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
        let address = ProcessInfo.processInfo.environment["DOWNLINK_CAMERA_ADDRESS"] ?? "127.0.0.1"
        app.launchArguments += ["-downlink.cameraIP", address, "-downlink.method", "bluetooth", "-downlink.uitest", "1"]
        app.launch()
        return app
    }

    /// Tells the host script to do something (e.g. restart the camera) and waits for it.
    private func handshake(_ name: String, timeout: TimeInterval = 60) {
        guard let dir = signalDir else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let done = dir.appendingPathComponent(name + ".done")
        // A step can be asked for more than once in a run: clear the last answer first.
        try? FileManager.default.removeItem(at: done)
        FileManager.default.createFile(atPath: dir.appendingPathComponent(name).path, contents: nil)
        let deadline = Date().addingTimeInterval(timeout)
        while !FileManager.default.fileExists(atPath: done.path) && Date() < deadline { usleep(200_000) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: done.path), "host never finished \(name)")
    }

    func testFilterByRatingAndTransferSurvivesCameraRestart() throws {
        let app = launchApp()

        // Connects on its own when it becomes active.
        XCTAssertTrue(cameraTitle(app).waitForExistence(timeout: 30), "never connected")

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

    /// Stop a transfer partway, disconnect, connect again: every photo can be picked again,
    /// and picking one brings the Transfer button back. The stopped run's photos used to keep
    /// their "waiting" and "done" marks in place of the selection circle, so most of the card
    /// couldn't be picked and the transfer couldn't be carried on.
    func testStoppedTransferLeavesEveryPhotoSelectableAfterReconnecting() throws {
        let app = launchApp()
        XCTAssertTrue(cameraTitle(app).waitForExistence(timeout: 30), "never connected")

        // The UI-test launch starts from the default filter: JPEG, any rating, any date.
        let photos = app.staticTexts.matching(NSPredicate(format: "label ENDSWITH ' photos'")).firstMatch
        XCTAssertTrue(photos.waitForExistence(timeout: 60), "no photos listed")
        let selectAll = app.buttons["Select all"]
        XCTAssertTrue(selectAll.waitForExistence(timeout: 10))
        selectAll.tap()
        let transfer = transferPill(app)
        XCTAssertTrue(transfer.waitForExistence(timeout: 10))
        transfer.tap()

        // Stop it partway, as you would to hand the camera back. Straight away: vcam is quick, and
        // the runner script has already allowed Photos, so there's no prompt to wait for.
        let stop = app.buttons["Stop transfer"]
        XCTAssertTrue(stop.waitForExistence(timeout: 30), "transfer never started")
        stop.tap()
        let stopped = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Stopped.'")).firstMatch
        XCTAssertTrue(stopped.waitForExistence(timeout: 30), "transfer didn't stop")
        attachScreenshot(app, "stopped")

        app.buttons["Back"].tap()
        let disconnect = app.buttons["Disconnect"]
        XCTAssertTrue(disconnect.waitForExistence(timeout: 5))
        disconnect.tap()
        let connect = app.buttons["Connect"]
        XCTAssertTrue(connect.waitForExistence(timeout: 10), "didn't land on the connect screen")
        // vcam holds the door after a goodbye until OK is pressed; a restart stands in for that.
        handshake("restart-camera")
        connect.tap()
        XCTAssertTrue(cameraTitle(app).waitForExistence(timeout: 60), "never reconnected")
        XCTAssertTrue(photos.waitForExistence(timeout: 60), "photos didn't come back")
        attachScreenshot(app, "reconnected")

        // Every photo on screen has its selection circle...
        let cells = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'DSCF'"))
        let circles = app.buttons.matching(NSPredicate(format: "label == 'Select' OR label == 'Deselect'"))
        XCTAssertGreaterThan(cells.count, 0)
        XCTAssertEqual(circles.count, cells.count, "some photos have no selection circle after the stopped transfer")

        // ...and picking one brings back the Transfer button.
        let circle = app.buttons["Select"].firstMatch
        XCTAssertTrue(circle.exists, "no photo can be picked")
        circle.tap()
        XCTAssertTrue(app.buttons["Transfer 1 to Photos"].waitForExistence(timeout: 10), "no Transfer button after picking a photo")
        attachScreenshot(app, "picked-again")
    }

    /// The connected camera's name in the top bar: vcam-fuji poses as an X-T5, vcam-fuji-xm5 as an X-M5.
    private func cameraTitle(_ app: XCUIApplication) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label == 'X-T5' OR label == 'X-M5'")).firstMatch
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
