import XCTest

/// The Original / Smaller choice, end to end against vcam (see Tools/run-uitests.sh).
/// vcam sends the same file whatever size is asked for, so this checks the app's side:
/// the choice, what the ledger remembers, and that a photo sent smaller can be sent again
/// as the original. Saves screenshots to DOWNLINK_SCREENSHOTS (or the signal folder) if set.
final class PhotoSizeUITests: XCTestCase {
    private var shotDir: URL?
    private var signalDir: URL?

    override func setUpWithError() throws {
        continueAfterFailure = false
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["DOWNLINK_VCAM"] == "1", "Set DOWNLINK_VCAM=1 with vcam running to run this test")
        if let dir = env["DOWNLINK_SIGNAL_DIR"] { signalDir = URL(fileURLWithPath: dir) }
        if let dir = env["DOWNLINK_SCREENSHOTS"] ?? env["DOWNLINK_SIGNAL_DIR"] {
            shotDir = URL(fileURLWithPath: dir)
            try FileManager.default.createDirectory(at: shotDir!, withIntermediateDirectories: true)
        }
    }

    func testPhotosSentSmallerCanStillBeSentAsOriginals() throws {
        // A fresh camera, after closing the last test's app so it can't take it first: vcam
        // holds the door for a new client while an old session is still open. terminate() on a
        // new XCUIApplication does nothing to an app an earlier test launched; activate() takes
        // hold of the running app (or starts one) so terminate() can end it.
        let previous = XCUIApplication()
        previous.activate()
        previous.terminate()
        handshake("restart-camera")
        let app = XCUIApplication()
        let address = ProcessInfo.processInfo.environment["DOWNLINK_CAMERA_ADDRESS"] ?? "127.0.0.1"
        app.launchArguments += ["-downlink.cameraIP", address, "-downlink.method", "bluetooth",
                                "-downlink.fullSize", "YES", "-downlink.uitest", "1"]
        app.launch()

        let title = app.staticTexts.matching(NSPredicate(format: "label == 'X-T5' OR label == 'X-M5'")).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 30), "never connected")
        let count = app.staticTexts.matching(NSPredicate(format: "label MATCHES '[0-9]+ photos'")).firstMatch
        XCTAssertTrue(count.waitForExistence(timeout: 60), "no photos listed")
        let total = Int(count.label.split(separator: " ")[0])!
        XCTAssertGreaterThan(total, 3)
        sleep(4)   // thumbnails

        // Pick everything: the size choice sits beside the Transfer button, on Original to start.
        app.buttons["Select all"].tap()
        let size = app.buttons["Photo size"]
        XCTAssertTrue(size.waitForExistence(timeout: 10), "no size choice beside the Transfer button")
        XCTAssertEqual(size.value as? String, "Original")
        shot(app, "1-dock-original")

        size.tap()
        let smaller = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Smaller'")).firstMatch
        XCTAssertTrue(smaller.waitForExistence(timeout: 5), "the menu doesn't offer Smaller")
        sleep(1)
        shot(app, "2-size-menu")
        smaller.tap()
        XCTAssertTrue(waitFor(size, value: "Smaller"), "the choice didn't change to Smaller")
        sleep(1)
        shot(app, "3-dock-smaller")

        // Send three, smaller.
        app.buttons["Deselect all"].tap()
        for _ in 0..<3 { app.buttons["Select"].firstMatch.tap() }
        let transfer = app.buttons["Transfer 3 to Photos"]
        XCTAssertTrue(transfer.waitForExistence(timeout: 5))
        transfer.tap()
        allowPhotosIfAsked()
        let saved = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'saved to Photos'")).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 60), "transfer didn't finish")
        if app.buttons["Dismiss"].exists { app.buttons["Dismiss"].tap() }

        // On the next connection they show as smaller copies on this iPhone.
        app.buttons["Back"].tap()
        app.buttons["Disconnect"].tap()
        let connect = app.buttons["Connect"]
        XCTAssertTrue(connect.waitForExistence(timeout: 10))
        handshake("restart-camera")   // vcam holds the door after a goodbye until OK is pressed
        connect.tap()
        XCTAssertTrue(count.waitForExistence(timeout: 60), "photos didn't come back")
        let smallCopies = app.buttons.matching(NSPredicate(format: "label CONTAINS 'smaller copy already on this iPhone'"))
        XCTAssertTrue(smallCopies.firstMatch.waitForExistence(timeout: 30))
        XCTAssertEqual(smallCopies.count, 3, "the three sent smaller should be marked as smaller copies")
        sleep(3)
        shot(app, "4-smaller-copies-on-iphone")

        // While Smaller is chosen they count as on this iPhone, so Select all leaves them out...
        app.buttons["Select all"].tap()
        XCTAssertTrue(app.staticTexts["\(total - 3) of \(total) selected"].waitForExistence(timeout: 10),
                      "Select all should skip the smaller copies while Smaller is chosen")
        app.buttons["Deselect all"].tap()

        // ...switch to Original in Settings, and they're picked again: their originals aren't here yet.
        app.tabBars.buttons["Settings"].tap()
        let original = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Original'")).firstMatch
        XCTAssertTrue(original.waitForExistence(timeout: 5), "Settings has no Original choice")
        app.swipeUp()   // the section sits below the camera and connection settings
        sleep(1)
        shot(app, "5-settings-smaller")
        original.tap()
        sleep(1)
        shot(app, "6-settings-original")
        app.tabBars.buttons["Transfer"].tap()
        app.buttons["Select all"].tap()
        XCTAssertTrue(app.staticTexts["\(total) of \(total) selected"].waitForExistence(timeout: 10),
                      "photos sent smaller must be pickable again for their originals")
        XCTAssertEqual(app.buttons["Photo size"].value as? String, "Original")
        sleep(1)
        shot(app, "7-original-again")
    }

    private func waitFor(_ element: XCUIElement, value: String, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if element.value as? String == value { return true }
            usleep(200_000)
        }
        return false
    }

    private func shot(_ app: XCUIApplication, _ name: String) {
        let screenshot = app.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let shotDir { try? screenshot.pngRepresentation.write(to: shotDir.appendingPathComponent("\(name).png")) }
    }

    private func handshake(_ name: String, timeout: TimeInterval = 60) {
        guard let dir = signalDir else { return }
        // The runner leaves the last .done in place: ask again only once it's gone.
        let done = dir.appendingPathComponent(name + ".done")
        try? FileManager.default.removeItem(at: done)
        FileManager.default.createFile(atPath: dir.appendingPathComponent(name).path, contents: nil)
        let deadline = Date().addingTimeInterval(timeout)
        while !FileManager.default.fileExists(atPath: done.path) && Date() < deadline { usleep(200_000) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: done.path), "host never finished \(name)")
    }

    private func allowPhotosIfAsked() {
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        guard alert.waitForExistence(timeout: 5) else { return }
        for label in ["Allow Full Access", "Allow", "OK"] where alert.buttons[label].exists {
            alert.buttons[label].tap()
            return
        }
    }
}
