import XCTest

/// Checks for the transfer fixes that no discovery test covers, against vcam (run with
/// Tools/run-uitests.sh on the 120-photo card).
final class TransferFixUITests: XCTestCase {
    private var signalDir: URL?

    override func setUpWithError() throws {
        continueAfterFailure = false
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["DOWNLINK_VCAM"] == "1", "Set DOWNLINK_VCAM=1 with vcam running to run this test")
        if let dir = env["DOWNLINK_SIGNAL_DIR"] { signalDir = URL(fileURLWithPath: dir) }
    }

    /// Send two photos, then pick everything new plus one of the two already sent: Transfer
    /// asks before making a second copy in Photos, and "Send Only the New Ones" leaves the one
    /// already here out of the run (and out of the selection).
    func testTransferAsksBeforeSendingPhotosAlreadyOnThisIPhone() throws {
        let app = launchApp()
        XCTAssertTrue(app.staticTexts["120 photos"].waitForExistence(timeout: 180), "card not listed")
        for _ in 0..<2 { app.buttons["Select"].firstMatch.tap() }
        app.buttons["Transfer 2 to Photos"].tap()
        XCTAssertTrue(app.staticTexts["2 saved to Photos."].waitForExistence(timeout: 60), "the first two didn't go across")
        sleep(2)
        app.buttons["Dismiss"].tap()

        // Select all picks the 118 not on this iPhone; then one of the two sent, full screen
        // (in the grid it shows the run's tick, not a circle).
        app.buttons["Select all"].tap()
        XCTAssertTrue(app.buttons["Transfer 118 to Photos"].waitForExistence(timeout: 10))
        let sent = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'DSCF' AND label CONTAINS 'already on this iPhone'")).firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 10), "no photo marked as on this iPhone")
        sent.tap()
        let close = app.buttons["Close"]
        XCTAssertTrue(close.waitForExistence(timeout: 10), "the photo didn't open")
        app.buttons["Select"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Selected"].waitForExistence(timeout: 5))
        close.tap()
        let transfer = app.buttons["Transfer 119 to Photos"]
        XCTAssertTrue(transfer.waitForExistence(timeout: 10), "couldn't pick a photo already sent")
        transfer.tap()

        let title = app.staticTexts["1 of these 119 photos are already on this iPhone"]
        XCTAssertTrue(title.waitForExistence(timeout: 10), "Transfer didn't ask before sending a photo again")
        attachScreenshot(app, "fix-resend-asked")
        app.buttons["Send Only the 118 New Ones"].tap()
        let pill = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Transferring, ' AND label ENDSWITH ' of 118'")).firstMatch
        XCTAssertTrue(pill.waitForExistence(timeout: 20), "the run didn't start with only the new photos")
        app.buttons["Stop transfer"].tap()
        let stopped = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Stopped.' AND label CONTAINS 'not sent'")).firstMatch
        XCTAssertTrue(stopped.waitForExistence(timeout: 30), "the stopped card doesn't say how many weren't sent")
        attachScreenshot(app, "fix-stopped-card")
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'DSCF' AND label CONTAINS 'already on this iPhone' AND label CONTAINS 'selected'")).firstMatch.exists,
                       "the photo left out is still picked")
    }

    /// The app is ended mid-transfer (swiped away, or iOS ending it in the background). The
    /// next launch says how far the run got, and Carry On picks exactly the photos it hadn't
    /// saved, ready to send.
    func testAfterBeingEndedMidTransferTheNextLaunchOffersToCarryOn() throws {
        var app = launchApp()
        XCTAssertTrue(app.staticTexts["120 photos"].waitForExistence(timeout: 180), "card not listed")
        app.buttons["Select all"].tap()
        let all = app.buttons["Transfer 120 to Photos"]
        XCTAssertTrue(all.waitForExistence(timeout: 10))
        all.tap()
        let pill = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Transferring, '")).firstMatch
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline {
            if pill.exists, let n = Int(pill.label.replacingOccurrences(of: "Transferring, ", with: "").components(separatedBy: " ").first ?? ""), n >= 6 { break }
            usleep(250_000)
        }
        app.terminate()

        // Like a camera whose session was never closed, vcam holds the door: launchApp starts it
        // afresh.
        app = launchApp(fresh: false)
        XCTAssertTrue(app.staticTexts["120 photos"].waitForExistence(timeout: 180), "card not listed after the relaunch")
        // No apostrophe in the query: XCUITest passes it on as a format string in single quotes.
        let card = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Last transfer didn'")).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 10), "nothing says the last transfer was cut off")
        attachScreenshot(app, "fix-unfinished-card")
        let saved = Int(card.label.replacingOccurrences(of: "Last transfer didn't finish: ", with: "").components(separatedBy: " ").first ?? "") ?? -1
        XCTAssertTrue((1...119).contains(saved), "odd count in \(card.label)")

        app.buttons["Carry On"].tap()
        let rest = app.buttons["Transfer \(120 - saved) to Photos"]
        XCTAssertTrue(rest.waitForExistence(timeout: 10), "Carry On didn't pick the \(120 - saved) photos left")
        XCTAssertFalse(card.exists, "the card stayed after Carry On")
        attachScreenshot(app, "fix-carried-on")
        rest.tap()
        let running = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Transferring, ' AND label ENDSWITH ' of \(120 - saved)'")).firstMatch
        XCTAssertTrue(running.waitForExistence(timeout: 20), "the run didn't carry on with just the rest")
        app.buttons["Stop transfer"].tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Stopped.'")).firstMatch.waitForExistence(timeout: 30))
    }

    // MARK: Helpers

    /// `fresh`: the app starts from a clean slate (no transfers remembered), as a new install.
    private func launchApp(fresh: Bool = true) -> XCUIApplication {
        // The app from before first (the last test's, or the one this test is relaunching), so it
        // can't take the restarted camera and leave the new one at "Press OK". terminate() on a
        // new XCUIApplication does nothing to an app an earlier test launched; activate() takes
        // hold of the running app (or starts one) so terminate() can end it.
        let previous = XCUIApplication()
        previous.activate()
        previous.terminate()
        handshake("restart-camera")
        let app = XCUIApplication()
        addUIInterruptionMonitor(withDescription: "Permissions") { alert in
            for label in ["Allow Full Access", "Allow", "OK"] where alert.buttons[label].exists {
                alert.buttons[label].tap()
                return true
            }
            return false
        }
        let address = ProcessInfo.processInfo.environment["DOWNLINK_CAMERA_ADDRESS"] ?? "127.0.0.1"
        app.launchArguments += ["-downlink.cameraIP", address, "-downlink.method", "bluetooth"]
        if fresh { app.launchArguments += ["-downlink.uitest", "1"] }
        app.launch()
        return app
    }

    private func handshake(_ name: String, timeout: TimeInterval = 90) {
        guard let dir = signalDir else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let done = dir.appendingPathComponent(name + ".done")
        try? FileManager.default.removeItem(at: done)
        FileManager.default.createFile(atPath: dir.appendingPathComponent(name).path, contents: nil)
        let deadline = Date().addingTimeInterval(timeout)
        while !FileManager.default.fileExists(atPath: done.path) && Date() < deadline { usleep(200_000) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: done.path), "host never finished \(name)")
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        try? FileManager.default.removeItem(at: done)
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
