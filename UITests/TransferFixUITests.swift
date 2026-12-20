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

    // MARK: Helpers

    private func launchApp() -> XCUIApplication {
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
        app.launchArguments += ["-downlink.cameraIP", address, "-downlink.method", "bluetooth", "-downlink.uitest", "1"]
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
