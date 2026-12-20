import XCTest

/// The connection's alternate paths against the vcam camera simulator: the camera off at
/// launch, the camera going away while browsing, Cancel and Disconnect at awkward moments.
/// Skipped unless DOWNLINK_VCAM=1 (run through Tools/run-uitests.sh).
///
/// Some tests need host hooks (HOST_HOOKS=<dir>) that slow the camera's replies down:
/// `host-lag` (every reply from the camera held back 1.5 s) and `host-nolag`.
final class ConnectionLifecycleUITests: XCTestCase {
    private var signalDir: URL?

    override func setUpWithError() throws {
        continueAfterFailure = false
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["DOWNLINK_VCAM"] == "1", "Set DOWNLINK_VCAM=1 with vcam running to run this test")
        if let dir = env["DOWNLINK_SIGNAL_DIR"] { signalDir = URL(fileURLWithPath: dir) }
        // A fresh camera for every test: on and link capped, not holding the door after an
        // earlier test's goodbye. The last test's app goes first, or it could reconnect to the
        // restarted camera ahead of this one.
        // terminate() on a new XCUIApplication does nothing to an app an earlier test launched;
        // activate() takes hold of the running app (or starts one) so terminate() can end it.
        let previous = XCUIApplication()
        previous.activate()
        previous.terminate()
        handshake("restart-camera")
    }

    // MARK: 1. Camera off at launch

    /// Launching with the camera off: the loader shows, the app gives up with Try again, and
    /// Try again connects once the camera is on. Records how long the giving up took.
    func testCameraOffAtLaunchGivesUpWithTryAgainThatWorks() throws {
        handshake("stop-camera")
        let app = launchApp()
        let start = Date()
        XCTAssertTrue(app.buttons["Cancel"].waitForExistence(timeout: 10), "no loader while the camera is off")
        attachScreenshot(app, "off-at-launch-loader")
        // While it tries again, the loader says why the last try failed.
        let why = app.staticTexts["Couldn't reach the camera."]
        XCTAssertTrue(why.waitForExistence(timeout: 15), "the loader never said why connecting failed")
        attachScreenshot(app, "off-at-launch-retrying")

        let tryAgain = app.buttons["Try again"]
        XCTAssertTrue(tryAgain.waitForExistence(timeout: 180), "never gave up with the camera off")
        note("camera off at launch: Try again after \(Int(Date().timeIntervalSince(start))) s")
        let gaveUp = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'If it keeps happening'")).firstMatch
        if gaveUp.exists { note("give-up text: \(gaveUp.label)") }
        attachScreenshot(app, "off-at-launch-gave-up")

        handshake("start-camera")
        sleep(3)
        tryAgain.tap()
        XCTAssertTrue(photosHeadline(app).waitForExistence(timeout: 60), "Try again didn't connect once the camera was on")
        attachScreenshot(app, "off-at-launch-try-again-connected")
    }

    /// The app gave up while the camera was off. You turn the camera on, check another app and
    /// come back: the app should look for the camera again. It stays on Try again: coming back
    /// to the app never retries once it has given up (appDidBecomeActive returns on `.failed`).
    func testCameraTurnedOnAfterTheAppGaveUpIsFoundWhenYouComeBack() throws {
        handshake("stop-camera")
        let app = launchApp()
        XCTAssertTrue(app.buttons["Try again"].waitForExistence(timeout: 180), "never gave up with the camera off")
        handshake("start-camera")
        sleep(3)

        // Look at another app, come back.
        XCUIDevice.shared.press(.home)
        sleep(4)
        app.activate()
        let found = photosHeadline(app).waitForExistence(timeout: 45)
        attachScreenshot(app, "gave-up-camera-on-back-in-app")
        XCTAssertTrue(found, "camera on and app reopened, but it still shows Try again and doesn't look for the camera")
    }

    /// The app gives up while the photos are on screen: the message has to name the button that
    /// is there. It says "tap Try again"; the button in the bar is "Reconnect".
    /// (Reached here by switching the connection method, which drops the connection without
    /// emptying the library, then Reconnect with the camera off. On a phone, iOS ending the
    /// app's background time does the same; the simulator under XCUITest never ended it.)
    func testGivingUpWithPhotosOnScreenNamesTheButtonThatIsThere() throws {
        let app = launchApp()
        XCTAssertTrue(photosHeadline(app).waitForExistence(timeout: 60), "never connected")
        app.tabBars.buttons["Settings"].tap()
        let older = app.buttons["Camera Wi-Fi menu (older cameras)"]
        XCTAssertTrue(older.waitForExistence(timeout: 10))
        older.tap()
        sleep(1)
        app.buttons["Bluetooth pairing (newer cameras)"].tap()
        sleep(1)
        app.tabBars.buttons["Transfer"].tap()
        handshake("stop-camera")
        let reconnect = app.buttons["Reconnect"]
        XCTAssertTrue(reconnect.waitForExistence(timeout: 10), "premise: Reconnect after the method switch")
        reconnect.tap()
        sleep(3)
        XCTAssertTrue(reconnect.waitForExistence(timeout: 120), "never gave up with the camera off")
        XCTAssertTrue(photosHeadline(app).exists, "photos went away when it gave up")
        let why = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'If it keeps happening'")).firstMatch
        let whyText = why.exists ? why.label : ""
        note("gave up with photos: \(whyText)")
        attachScreenshot(app, "gave-up-with-photos")
        XCTAssertFalse(whyText.contains("tap Try again"), "the message says to tap Try again, but the button there is Reconnect")
    }

    /// No paired camera (a real camera's address, so the app pairs over Bluetooth): Pair fails
    /// here at once (the simulator has no Bluetooth LE; on a phone, say, not confirmed in time).
    /// Try again has to bring back the pairing card with its Pair button, not a Connect button
    /// that only ends up where it started.
    func testTryAgainAfterAFailedPairingBringsBackThePairCard() throws {
        let app = launchApp(address: "192.168.0.1")
        let pair = app.buttons["Pair"]
        XCTAssertTrue(pair.waitForExistence(timeout: 15), "no pairing card without a paired camera (premise)")
        attachScreenshot(app, "pairing-card")
        pair.tap()
        let tryAgain = app.buttons["Try again"]
        XCTAssertTrue(tryAgain.waitForExistence(timeout: 60), "pairing didn't fail on the simulator (premise)")
        attachScreenshot(app, "pairing-failed")
        tryAgain.tap()
        XCTAssertTrue(pair.waitForExistence(timeout: 15), "Try again after a failed pairing didn't bring back Pair")
        XCTAssertFalse(app.buttons["Connect"].exists, "Connect offered with no camera paired")
        attachScreenshot(app, "pairing-try-again")
    }

    // MARK: 2. Camera goes away while browsing

    /// The camera goes off while you browse (no transfer). The photos stay up, the bar shows
    /// it's reconnecting (not a Reconnect button), and when the camera comes back the app is
    /// connected again with nothing tapped. Then three drops in a row.
    func testCameraDropWhileBrowsingKeepsPhotosAndRecoversByItself() throws {
        let app = launchApp()
        XCTAssertTrue(photosHeadline(app).waitForExistence(timeout: 60), "never connected")
        let transfer = pickOnePhoto(app)
        XCTAssertTrue(transfer.isEnabled)

        handshake("stop-camera")
        let dropped = Date()
        let reconnecting = app.descendants(matching: .any)["Reconnecting"]
        XCTAssertTrue(reconnecting.waitForExistence(timeout: 20), "no sign of reconnecting after the camera went off")
        note("camera off while browsing: reconnecting shown after \(String(format: "%.1f", Date().timeIntervalSince(dropped))) s")
        XCTAssertFalse(transfer.isEnabled, "Transfer still enabled with the camera gone")
        sleep(15)
        attachScreenshot(app, "browsing-camera-off-15s")
        XCTAssertTrue(photosHeadline(app).exists, "the photos went away while reconnecting")
        XCTAssertFalse(app.buttons["Reconnect"].exists, "Reconnect button while the app says it's reconnecting")
        XCTAssertFalse(app.buttons["Try again"].exists, "gave up after a drop")

        handshake("start-camera")
        let back = Date()
        XCTAssertTrue(waitUntilEnabled(transfer, timeout: 60), "didn't reconnect by itself when the camera came back")
        note("camera back while browsing: connected again after \(String(format: "%.1f", Date().timeIntervalSince(back))) s")

        // Three drops in a row, a few seconds apart.
        for i in 1...3 {
            handshake("restart-camera")
            sleep(UInt32(2 + i))
        }
        let settled = Date()
        let ok = waitUntilEnabled(transfer, timeout: 90)
        attachScreenshot(app, "browsing-after-three-restarts")
        XCTAssertTrue(ok, "didn't recover from three drops in a row")
        note("three restarts: connected again \(String(format: "%.1f", Date().timeIntervalSince(settled))) s after the last one")
        XCTAssertTrue(photosHeadline(app).exists, "photos gone after the drops")
        XCTAssertFalse(app.buttons["Reconnect"].exists)
    }

    // MARK: 3. Cancel, Disconnect, Connect at awkward moments

    /// Disconnect, then Connect: vcam holds the door until OK is pressed on the camera, and the
    /// app says so. Cancel there, then Connect again: the app should either get in or say again
    /// that the camera is waiting for OK. The cancelled attempt keeps waiting for OK on its own
    /// (libfuji's wait can't be cancelled and Cancel doesn't try), holding the camera's only
    /// connection, so the new attempt shows a wordless loader and then gives up.
    func testCancelWhileCameraAsksForOKThenConnectAgainGetsBackIn() throws {
        let app = launchApp()
        XCTAssertTrue(photosHeadline(app).waitForExistence(timeout: 60), "never connected")
        disconnectFromLibrary(app)

        let connect = app.buttons["Connect"]
        connect.tap()
        let ask = app.staticTexts["Press OK on the camera to allow access"]
        XCTAssertTrue(ask.waitForExistence(timeout: 30), "vcam didn't hold the door after the goodbye (premise)")
        attachScreenshot(app, "held-door-ask")
        app.buttons["Cancel"].tap()
        XCTAssertTrue(connect.waitForExistence(timeout: 10), "Cancel didn't go back to Connect")
        sleep(2)

        connect.tap()
        let start = Date()
        let tryAgain = app.buttons["Try again"]
        var shotAt20 = false
        while Date().timeIntervalSince(start) < 120 {
            if photosHeadline(app).exists || ask.exists || tryAgain.exists { break }
            if !shotAt20 && Date().timeIntervalSince(start) > 20 {
                attachScreenshot(app, "held-door-second-connect-20s")
                shotAt20 = true
            }
            usleep(500_000)
        }
        note("second Connect after Cancel at the held door: photos \(photosHeadline(app).exists), ask \(ask.exists), Try again \(tryAgain.exists) after \(Int(Date().timeIntervalSince(start))) s")
        attachScreenshot(app, "held-door-second-connect-end")
        XCTAssertTrue(photosHeadline(app).exists || ask.exists,
                      "Connect after Cancel neither got in nor said the camera wants OK pressed")
    }

    /// Cancel on the loader while the camera is still answering (slow replies, so the
    /// connection takes a while): the app should stay on Connect. The attempt in flight isn't
    /// stopped, and when it completes the app connects anyway and shows the photos.
    func testCancelOnTheLoaderStaysDisconnected() throws {
        handshake("host-lag")
        defer { handshake("host-nolag") }
        let app = launchApp()
        let cancel = app.buttons["Cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 10), "no loader")
        sleep(2)
        attachScreenshot(app, "slow-connect-before-cancel")
        cancel.tap()
        let connect = app.buttons["Connect"]
        XCTAssertTrue(connect.waitForExistence(timeout: 10), "Cancel didn't go back to Connect")

        // Give the attempt that was under way plenty of time to finish. Connected, the stage
        // (and its Connect button) gives way to the library.
        let start = Date()
        while Date().timeIntervalSince(start) < 120, connect.exists, !photosHeadline(app).exists { usleep(500_000) }
        let connectedAnyway = !connect.exists || photosHeadline(app).exists
        if connectedAnyway {
            note("cancelled slow connect: Connect gone \(Int(Date().timeIntervalSince(start))) s after Cancel")
            _ = photosHeadline(app).waitForExistence(timeout: 60)
        }
        attachScreenshot(app, "slow-connect-after-cancel")
        XCTAssertFalse(connectedAnyway, "connected and showed the photos after Cancel")
    }

    /// Back → Disconnect while the app is reconnecting (camera off): it stays disconnected and
    /// doesn't come back by itself when the camera does.
    func testDisconnectWhileReconnectingStaysDisconnected() throws {
        let app = launchApp()
        XCTAssertTrue(photosHeadline(app).waitForExistence(timeout: 60), "never connected")
        handshake("stop-camera")
        XCTAssertTrue(app.descendants(matching: .any)["Reconnecting"].waitForExistence(timeout: 20), "no reconnecting sign")
        disconnectFromLibrary(app)
        handshake("start-camera")
        sleep(12)
        attachScreenshot(app, "disconnected-while-reconnecting")
        XCTAssertTrue(app.buttons["Connect"].exists, "reconnected by itself after Disconnect")
        XCTAssertFalse(photosHeadline(app).exists, "photos came back after Disconnect")
        app.buttons["Connect"].tap()
        // vcam was restarted, so it doesn't hold the door.
        XCTAssertTrue(photosHeadline(app).waitForExistence(timeout: 60), "Connect didn't bring the photos back")
    }

    // MARK: 6. Settings while connected

    /// Switching the connection method in Settings and back, while connected. Records what the
    /// Transfer tab shows afterwards; the app should be connected again or say clearly that it
    /// isn't, with a way to reconnect.
    func testSwitchingConnectionMethodWhileConnected() throws {
        let app = launchApp()
        XCTAssertTrue(photosHeadline(app).waitForExistence(timeout: 60), "never connected")
        let transfer = pickOnePhoto(app)
        app.tabBars.buttons["Settings"].tap()
        let older = app.buttons["Camera Wi-Fi menu (older cameras)"]
        XCTAssertTrue(older.waitForExistence(timeout: 10))
        older.tap()
        sleep(1)
        app.buttons["Bluetooth pairing (newer cameras)"].tap()
        sleep(1)
        app.tabBars.buttons["Transfer"].tap()
        sleep(5)
        attachScreenshot(app, "after-method-switch")
        note("after method switch: photos \(photosHeadline(app).exists), Reconnect \(app.buttons["Reconnect"].exists), Reconnecting \(app.descendants(matching: .any)["Reconnecting"].exists), Transfer enabled \(transfer.exists && transfer.isEnabled), Connect \(app.buttons["Connect"].exists)")
        let reconnectButton = app.buttons["Reconnect"]
        XCTAssertTrue(transfer.isEnabled || reconnectButton.exists || app.descendants(matching: .any)["Reconnecting"].exists,
                      "after switching method the app is neither connected nor offering to reconnect")
        if reconnectButton.exists {
            reconnectButton.tap()
            // vcam holds the door after the goodbye the switch sent: OK on camera, or in.
            let ask = app.staticTexts["Press OK on the camera to allow access"]
            let start = Date()
            while Date().timeIntervalSince(start) < 30, !ask.exists, !transfer.isEnabled { usleep(300_000) }
            attachScreenshot(app, "after-method-switch-reconnect")
            XCTAssertTrue(ask.exists || transfer.isEnabled, "Reconnect after the method switch said nothing and didn't connect")
        }
    }

    // MARK: 7. Settings during a transfer

    /// While photos are going, Settings won't change how Downlink connects: that disconnects,
    /// and the transfer would be left waiting. The method picker is greyed out with a note
    /// saying why, and it's back once the transfer stops.
    func testSettingsDuringATransferWontChangeHowDownlinkConnects() throws {
        let app = launchApp()
        XCTAssertTrue(photosHeadline(app).waitForExistence(timeout: 60), "never connected")
        let selectAll = app.buttons["Select all"]
        XCTAssertTrue(selectAll.waitForExistence(timeout: 30), "no Select all")
        selectAll.tap()
        let transfer = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Transfer ' AND label ENDSWITH ' to Photos'")).firstMatch
        XCTAssertTrue(waitUntilEnabled(transfer, timeout: 30), "no Transfer button after Select all")
        transfer.tap()
        let stop = app.buttons["Stop transfer"]
        XCTAssertTrue(stop.waitForExistence(timeout: 30), "the transfer never started")

        app.tabBars.buttons["Settings"].tap()
        let older = app.buttons["Camera Wi-Fi menu (older cameras)"]
        XCTAssertTrue(older.waitForExistence(timeout: 10))
        let why = app.staticTexts["Stop the transfer to change how Downlink connects."]
        XCTAssertTrue(why.waitForExistence(timeout: 5), "no note saying why the method can't change")
        note("mid-transfer: older method enabled \(older.isEnabled)")
        older.tap()
        sleep(1)
        attachScreenshot(app, "settings-mid-transfer")
        let paired = app.staticTexts.matching(NSPredicate(format: "label ==[c] 'Paired camera'")).firstMatch
        XCTAssertTrue(paired.exists, "tapping the greyed-out method still switched away from Bluetooth")
        XCTAssertFalse(older.isEnabled, "the method picker can be used mid-transfer")

        app.tabBars.buttons["Transfer"].tap()
        XCTAssertTrue(stop.exists, "the transfer stopped while Settings was open")
        stop.tap()
        let start = Date()
        while stop.exists, Date().timeIntervalSince(start) < 20 { usleep(300_000) }
        XCTAssertFalse(stop.exists, "Stop didn't stop the transfer")

        app.tabBars.buttons["Settings"].tap()
        XCTAssertTrue(older.waitForExistence(timeout: 10))
        XCTAssertFalse(why.exists, "the note stayed after the transfer stopped")
        XCTAssertTrue(older.isEnabled, "the method picker stayed greyed out after the transfer stopped")
        attachScreenshot(app, "settings-after-transfer")
    }

    // MARK: Helpers

    private func launchApp(address: String? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        addUIInterruptionMonitor(withDescription: "Permissions") { alert in
            for label in ["Allow Full Access", "Allow", "OK"] where alert.buttons[label].exists {
                alert.buttons[label].tap()
                return true
            }
            return false
        }
        let address = address ?? ProcessInfo.processInfo.environment["DOWNLINK_CAMERA_ADDRESS"] ?? "127.0.0.1"
        app.launchArguments += ["-downlink.cameraIP", address, "-downlink.method", "bluetooth", "-downlink.uitest", "1"]
        app.launch()
        return app
    }

    /// "120 photos", "1 of 120 selected": the library is up.
    private func photosHeadline(_ app: XCUIApplication) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label MATCHES '[0-9]+ photos?' OR label ENDSWITH ' selected'")).firstMatch
    }

    /// Picks the first photo; returns the Transfer button, which is enabled only while connected.
    private func pickOnePhoto(_ app: XCUIApplication) -> XCUIElement {
        let circle = app.buttons["Select"].firstMatch
        XCTAssertTrue(circle.waitForExistence(timeout: 30), "no photo to pick")
        circle.tap()
        let transfer = app.buttons["Transfer 1 to Photos"]
        XCTAssertTrue(transfer.waitForExistence(timeout: 10), "no Transfer button after picking a photo")
        return transfer
    }

    private func disconnectFromLibrary(_ app: XCUIApplication) {
        app.buttons["Back"].tap()
        let disconnect = app.buttons["Disconnect"]
        XCTAssertTrue(disconnect.waitForExistence(timeout: 5), "no confirmation before disconnecting")
        disconnect.tap()
        XCTAssertTrue(app.buttons["Connect"].waitForExistence(timeout: 10), "didn't land on the connect screen")
    }

    private func waitUntilEnabled(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if element.exists && element.isEnabled { return true }
            usleep(300_000)
        }
        return false
    }

    /// Tells the host script to do something (e.g. restart the camera) and waits for it.
    private func handshake(_ name: String, timeout: TimeInterval = 60) {
        guard let dir = signalDir else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent(name)
        let done = dir.appendingPathComponent(name + ".done")
        // The same handshake can be asked for more than once in a run.
        try? FileManager.default.removeItem(at: done)
        try? FileManager.default.removeItem(at: file)
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let deadline = Date().addingTimeInterval(timeout)
        while !FileManager.default.fileExists(atPath: done.path) && Date() < deadline { usleep(200_000) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: done.path), "host never finished \(name)")
    }

    /// Timings and observations for the report, next to the screenshots.
    private func note(_ text: String) {
        let line = "\(name): \(text)\n"
        print(line, terminator: "")
        guard let dir = signalDir, let data = line.data(using: .utf8) else { return }
        let url = dir.appendingPathComponent("notes.txt")
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        } else {
            try? data.write(to: url)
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
