import XCTest

/// The app's life around a transfer, against the vcam camera simulator: leaving the app and
/// coming back, being killed and relaunched, the Settings and Remote tabs while photos are
/// going, and the Photos permission. Skipped unless DOWNLINK_VCAM=1 (see Tools/run-uitests.sh).
///
/// The card is the 120-JPEG test card (DSCF1000–DSCF1119 over the last three days) behind a
/// 48 Mbit/s link, so sending everything takes a couple of minutes.
///
/// Some tests ask the host for more than the stock handshakes (HOST_HOOKS=<dir>):
/// - host-photos-reset / host-photos-grant: `simctl privacy ... reset|grant photos-add` for the app
/// - host-laggy-link / host-normal-link: 300 ms of delay on the camera's side, and back to 48 Mbit/s
///
/// Never start live view from these tests: libfuji dials the live view and event ports at the
/// fixed 55741/55742, not next to the camera address, so on a shared Mac it would reach
/// someone else's camera.
final class AppLifecycleUITests: XCTestCase {
    private var signalDir: URL?
    private let cardSize = 120

    override func setUpWithError() throws {
        continueAfterFailure = false
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["DOWNLINK_VCAM"] == "1", "Set DOWNLINK_VCAM=1 with vcam running to run this test")
        if let dir = env["DOWNLINK_SIGNAL_DIR"] { signalDir = URL(fileURLWithPath: dir) }
        // vcam lets only its first client in without "Press OK on the camera"; every test after
        // the first would sit at that prompt. A restarted camera stands in for pressing OK. The
        // last test's app goes first, or it would reconnect to the restarted camera ahead of this one.
        // terminate() on a new XCUIApplication does nothing to an app an earlier test launched;
        // activate() takes hold of the running app (or starts one) so terminate() can end it.
        let previous = XCUIApplication()
        previous.activate()
        previous.terminate()
        handshake("restart-camera")
    }

    // MARK: 1. Leaving the app mid-transfer

    /// Leave for the Home Screen twice during a transfer, for 5 s and then 40 s, and come back:
    /// the transfer carries on (or has finished) and every photo is saved exactly once.
    ///
    /// The simulator is a weak stand-in for a phone here: what it does while the app is away is
    /// written to `away-state.txt` (XCUIApplication.State: 4 foreground, 3 background running,
    /// 2 background suspended).
    func testLeavingTheAppMidTransferCarriesOnAndSavesEveryPhotoOnce() throws {
        let app = launchApp()
        waitForLibrary(app)
        startTransferOfEverything(app)
        let start = waitUntilReached(app, 3)
        attachScreenshot(app, "bg-before")

        XCUIDevice.shared.press(.home)
        sleep(5)
        let shortAway = app.state
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        let afterShort = reached(app)
        attachScreenshot(app, "bg-back-after-5s")
        XCTAssertTrue(afterShort != nil || anySummary(app).exists, "the transfer neither carried on nor finished after 5 s away")

        XCUIDevice.shared.press(.home)
        var states: [String] = []
        for _ in 0..<8 { sleep(5); states.append("\(app.state.rawValue)") }
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        let afterLong = reached(app)
        attachScreenshot(app, "bg-back-after-40s")
        note("away-state.txt", "reached before leaving: \(start)\nstate 5 s away: \(shortAway.rawValue)\nafter 5 s away: \(afterShort.map(String.init) ?? "finished")\nstate every 5 s of the 40 s away: \(states.joined(separator: ","))\nafter 40 s away: \(afterLong.map(String.init) ?? "finished")\n")

        let done = app.staticTexts["\(cardSize) saved to Photos."]
        let finished = done.waitForExistence(timeout: 400)
        if !finished { attachScreenshot(app, "bg-stuck") }
        XCTAssertTrue(finished, "the transfer didn't finish with every photo saved after coming back (\(anySummary(app).exists ? anySummary(app).label : "no summary"))")

        // Saved once each: the history holds exactly the card, and nothing is left to send.
        XCTAssertEqual(rememberedTransfers(app), cardSize, "the transfer history doesn't hold each photo exactly once")
    }

    /// Leave mid-transfer for longer than iOS lets an app run in the background (shortened here
    /// to 24 s; the simulator never runs out): the transfer pauses at a photo, the camera gets a
    /// proper goodbye before the app would be suspended, and back in the app the same transfer
    /// carries on and saves every photo exactly once.
    func testLeavingTheAppPastItsBackgroundTimePausesSaysGoodbyeAndCarriesOn() throws {
        let app = launchApp(extra: ["-downlink.backgroundSeconds", "24"])
        waitForLibrary(app)
        startTransferOfEverything(app)
        waitUntilReached(app, 3)

        XCUIDevice.shared.press(.home)
        // Pauses from 9 s away (15 s left), says goodbye at 19 s (5 s left).
        sleep(22)
        // vcam asks for OK on the camera after a goodbye; a restarted camera stands in for it.
        handshake("restart-camera")
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        attachScreenshot(app, "bg-budget-back")

        let done = app.staticTexts["\(cardSize) saved to Photos."]
        let finished = done.waitForExistence(timeout: 400)
        if !finished { attachScreenshot(app, "bg-budget-stuck") }
        XCTAssertTrue(finished, "the transfer didn't carry on to every photo after the goodbye (\(anySummary(app).exists ? anySummary(app).label : runningTitle(app) ?? "nothing showing"))")
        XCTAssertEqual(rememberedTransfers(app), cardSize, "the transfer history doesn't hold each photo exactly once")

        // In order: paused, said goodbye, carried on as the same run.
        handshake("app-log")
        let log = try String(contentsOf: try XCTUnwrap(signalDir).appendingPathComponent("app-log.txt"), encoding: .utf8)
        let run = log.components(separatedBy: "Transfer requested").last ?? ""
        let steps = ["Pausing the transfer", "Transfer paused", "App in background: closing the camera session", "Resuming the transfer"]
        var from = run.startIndex
        for step in steps {
            guard let found = run.range(of: step, range: from..<run.endIndex) else {
                note("bg-budget-log.txt", run)
                return XCTFail("the log doesn't show \"\(step)\" after the steps before it")
            }
            from = found.upperBound
        }
        XCTAssertFalse(run.contains("Transfer requested"), "a second transfer was started instead of carrying on")
    }

    // MARK: 2. Leaving the app while connected and idle

    /// A quick look at another app (8 s) doesn't cost the connection: back in the app, the photos
    /// are up and the Transfer button works straight away, with no reconnect.
    func testIdleAppBackAfterAQuickLookIsStillConnected() throws {
        let app = launchApp()
        waitForLibrary(app)
        app.buttons["Select"].firstMatch.tap()
        let transfer = app.buttons["Transfer 1 to Photos"]
        XCTAssertTrue(transfer.waitForExistence(timeout: 10))

        XCUIDevice.shared.press(.home)
        sleep(8)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        attachScreenshot(app, "idle-back-8s")
        XCTAssertTrue(transfer.exists, "the selection or the photos went away")
        XCTAssertTrue(transfer.isEnabled, "not connected straight away after 8 s away")
        XCTAssertFalse(app.buttons["Reconnect"].exists)
        // And it stays that way: no reconnect a moment later either.
        sleep(4)
        XCTAssertTrue(transfer.isEnabled, "dropped the connection a few seconds after coming back")
    }

    /// Away for 45 s, past the ~30 s iOS gives: the app said goodbye to the camera. Back in the app
    /// the photos and the selection are still up and it reconnects by itself.
    func testIdleAppBackAfterAMinuteKeepsThePhotosAndReconnects() throws {
        let app = launchApp()
        waitForLibrary(app)
        app.buttons["Select"].firstMatch.tap()
        let transfer = app.buttons["Transfer 1 to Photos"]
        XCTAssertTrue(transfer.waitForExistence(timeout: 10))

        XCUIDevice.shared.press(.home)
        var states: [String] = []
        for _ in 0..<9 { sleep(5); states.append("\(app.state.rawValue)") }
        note("idle-away-state.txt", "state every 5 s of 45 s away: \(states.joined(separator: ","))\n")
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        attachScreenshot(app, "idle-back-45s")
        XCTAssertTrue(app.staticTexts["1 of \(cardSize) selected"].waitForExistence(timeout: 3), "the photos or the selection went away")

        // Reconnects by itself (vcam may instead hold the door after the goodbye: then the
        // camera's request has to be on screen, not a silent spinner).
        let ask = app.staticTexts["Press OK on the camera to allow access"]
        let deadline = Date().addingTimeInterval(60)
        while !(transfer.exists && transfer.isEnabled) && !ask.exists && Date() < deadline { usleep(300_000) }
        attachScreenshot(app, "idle-after-reconnect")
        XCTAssertTrue((transfer.exists && transfer.isEnabled) || ask.exists, "didn't reconnect after a minute away, and said nothing")
        XCTAssertFalse(app.buttons["Reconnect"].exists, "gave up reconnecting")
    }

    // MARK: 3. Killed mid-transfer, relaunched

    /// Stop partway, then pick "Since last transfer": the photos the stopped run never reached
    /// have never been on this iPhone, so they have to show. They're hidden instead, because the
    /// "last transfer" moment is when the last photo was saved, not what was sent: everything
    /// shot before you stopped disappears, including the rest of the batch you were sending.
    func testSinceLastTransferStillShowsPhotosAStoppedTransferNeverReached() throws {
        let app = launchApp()
        waitForLibrary(app)
        startTransferOfEverything(app)
        waitUntilReached(app, 6)
        app.buttons["Stop transfer"].tap()
        let stopped = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Stopped.'")).firstMatch
        XCTAssertTrue(stopped.waitForExistence(timeout: 30), "transfer didn't stop")
        let saved = Int(stopped.label.components(separatedBy: CharacterSet.decimalDigits.inverted).joined()) ?? 0
        XCTAssertGreaterThan(saved, 0)
        attachScreenshot(app, "since-stopped")

        app.buttons["Any date"].tap()
        app.buttons["Since last transfer"].tap()
        sleep(3)
        attachScreenshot(app, "since-last-transfer")
        let unsent = cardSize - saved
        let shown = photoCount(app)
        XCTAssertGreaterThanOrEqual(shown, unsent,
            "\"Since last transfer\" shows \(shown) photos after a run stopped at \(saved) of \(cardSize); the \(unsent) it never sent are hidden")
    }

    /// The app is killed mid-transfer (swiped away, or iOS ends it in the background) and opened
    /// again. What was saved shows as on this iPhone, and the screen says the last transfer
    /// didn't finish and how far it got; nothing says so today, which is the 13 December
    /// complaint ("no indication if it was transferring or not") from the other side.
    func testRelaunchAfterBeingKilledMidTransferSaysHowFarItGot() throws {
        continueAfterFailure = true
        var app = launchApp()
        waitForLibrary(app)
        startTransferOfEverything(app)
        let reachedBeforeKill = waitUntilReached(app, 8)
        attachScreenshot(app, "kill-before")
        app.terminate()

        app = launchApp(fresh: false)
        // vcam, like a camera whose session was never closed, may hold the door for the new one.
        let ask = app.staticTexts["Press OK on the camera to allow access"]
        if ask.waitForExistence(timeout: 15) {
            attachScreenshot(app, "kill-relaunch-camera-asks")
            note("kill-camera-ask.txt", "after the kill, the relaunched app's connection waited for OK on the camera\n")
            handshake("restart-camera")
        }
        waitForLibrary(app)
        sleep(2)
        attachScreenshot(app, "kill-relaunched")

        // A trace of the cut-off run: its summary, or any word that it didn't finish.
        let trace = app.staticTexts.matching(NSPredicate(format:
            "label CONTAINS[c] 'saved to Photos' OR label CONTAINS[c] 'interrupted' OR label CONTAINS[c] 'finish' OR label CONTAINS[c] 'stopped'")).firstMatch
        XCTAssertTrue(trace.exists, "after relaunching, nothing says the last transfer was cut off at about \(reachedBeforeKill) of \(cardSize)")

        // The photos it had saved count as on this iPhone: Select all skips them.
        app.buttons["Select all"].tap()
        let picked = app.staticTexts.matching(NSPredicate(format: "label ENDSWITH ' of \(cardSize) selected'")).firstMatch
        XCTAssertTrue(picked.waitForExistence(timeout: 10))
        let pickedCount = Int(picked.label.components(separatedBy: " ").first ?? "") ?? -1
        note("kill-relaunch.txt", "reached before kill: \(reachedBeforeKill)\nselect all after relaunch: \(picked.label)\n")
        XCTAssertTrue((cardSize - reachedBeforeKill - 2)...(cardSize - reachedBeforeKill + 1) ~= pickedCount,
                      "Select all picked \(pickedCount) after a kill at \(reachedBeforeKill) of \(cardSize): the saved photos aren't marked as on this iPhone")
    }

    // MARK: 4. Relaunch persistence

    /// The filter and what was saved survive a relaunch: same rating and date filter, same count,
    /// and the photos sent last time are skipped by Select all.
    func testFilterAndHistorySurviveARelaunch() throws {
        var app = launchApp()
        waitForLibrary(app)
        pickRatings(app, [4, 5])
        app.buttons["Any date"].tap()
        app.buttons["Last 7 days"].tap()
        let count = app.staticTexts["88 photos"]
        XCTAssertTrue(count.waitForExistence(timeout: 60), "4★ and up should be 88 photos on the test card")
        for i in 0..<3 { app.buttons.matching(identifier: "Select").element(boundBy: i).tap() }
        let transfer = app.buttons["Transfer 3 to Photos"]
        XCTAssertTrue(transfer.waitForExistence(timeout: 10))
        transfer.tap()
        XCTAssertTrue(app.staticTexts["3 saved to Photos."].waitForExistence(timeout: 60))
        app.terminate()

        app = launchApp(fresh: false)
        if app.staticTexts["Press OK on the camera to allow access"].waitForExistence(timeout: 15) { handshake("restart-camera") }
        waitForLibrary(app, count: 88)
        attachScreenshot(app, "persist-relaunched")
        XCTAssertTrue(app.buttons["Last 7 days"].exists, "the date filter wasn't remembered")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Rating, 4 and up'")).firstMatch.exists, "the rating filter wasn't remembered")
        app.buttons["Select all"].tap()
        XCTAssertTrue(app.staticTexts["85 of 88 selected"].waitForExistence(timeout: 10), "the three sent last time weren't remembered as on this iPhone")
    }

    // MARK: 5. Remote tab

    /// While photos are going, the Remote tab keeps live view off and says why; going there and
    /// back doesn't disturb the transfer.
    func testRemoteTabDuringATransferKeepsLiveViewOffAndTheTransferGoing() throws {
        let app = launchApp()
        waitForLibrary(app)
        startTransferOfEverything(app)
        let before = waitUntilReached(app, 2)
        tab(app, "Remote").tap()
        XCTAssertTrue(app.staticTexts["Live view is available once the transfer finishes."].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Live view"].isEnabled, "live view can start during a transfer")
        attachScreenshot(app, "remote-during-transfer")
        sleep(5)
        tab(app, "Transfer").tap()
        let after = waitUntilReached(app, before + 2, timeout: 60)
        XCTAssertGreaterThan(after, before)
        app.buttons["Stop transfer"].tap()
    }

    /// Disconnected, the Remote tab says so and offers nothing to start.
    func testRemoteTabWhileDisconnectedSaysNotConnected() throws {
        let app = launchApp()
        waitForLibrary(app)
        disconnect(app)
        tab(app, "Remote").tap()
        XCTAssertTrue(app.staticTexts["Not connected"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Live view"].isEnabled)
        attachScreenshot(app, "remote-disconnected")
    }

    // MARK: 6. Settings tab during a transfer

    /// Mid-transfer, Settings won't change how Downlink connects: a change disconnects, and the
    /// transfer was left on "Reconnecting" for good. The method picker is greyed out with a note
    /// saying why, tapping it changes nothing and the transfer carries on, and once the transfer
    /// has stopped the picker is back.
    func testTheConnectionMethodIsGreyedOutMidTransferAndBackAfterStop() throws {
        let app = launchApp()
        waitForLibrary(app)
        startTransferOfEverything(app)
        let before = waitUntilReached(app, 3)
        tab(app, "Settings").tap()
        let older = app.buttons["Camera Wi-Fi menu (older cameras)"]
        XCTAssertTrue(older.waitForExistence(timeout: 10))
        XCTAssertFalse(older.isEnabled, "the method picker can be used mid-transfer")
        XCTAssertTrue(app.staticTexts["Stop the transfer to change how Downlink connects."].exists, "no note saying why")
        tapOption(app, "Camera Wi-Fi menu (older cameras)") // greyed out: changes nothing
        sleep(1)
        attachScreenshot(app, "method-greyed-out")
        tab(app, "Transfer").tap()
        let after = waitUntilReached(app, before + 3, timeout: 60)
        XCTAssertGreaterThan(after, before, "the transfer didn't carry on")
        app.buttons["Stop transfer"].tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Stopped.'")).firstMatch.waitForExistence(timeout: 30),
                      "the transfer didn't stop")
        tab(app, "Settings").tap()
        XCTAssertTrue(older.waitForExistence(timeout: 10))
        XCTAssertTrue(older.isEnabled, "the method picker stayed greyed out after the transfer stopped")
        attachScreenshot(app, "method-after-stop")
    }

    /// The connection log can be opened and shared while a transfer runs, and the transfer keeps
    /// going meanwhile.
    func testConnectionLogOpensAndSharesDuringATransfer() throws {
        let app = launchApp()
        waitForLibrary(app)
        startTransferOfEverything(app)
        let before = waitUntilReached(app, 2)
        tab(app, "Settings").tap()
        scrollTo(app, app.buttons["Connection log"]).tap()
        XCTAssertTrue(app.navigationBars["Connection log"].waitForExistence(timeout: 5))
        sleep(3)
        let share = app.navigationBars["Connection log"].buttons.element(boundBy: app.navigationBars["Connection log"].buttons.count - 1)
        share.tap()
        sleep(2)
        attachScreenshot(app, "log-share-sheet")
        let sheetUp = app.otherElements["ActivityListView"].exists || app.buttons["Close"].exists || app.navigationBars["UIActivityContentView"].exists
        XCTAssertTrue(sheetUp, "the share sheet didn't open")
        if app.buttons["Close"].exists { app.buttons["Close"].tap() } else { app.swipeDown(velocity: .fast) }
        tab(app, "Transfer").tap()
        let after = waitUntilReached(app, before + 3, timeout: 60)
        XCTAssertGreaterThan(after, before)
        app.buttons["Stop transfer"].tap()
    }

    // MARK: 7. Races

    /// Stop, then Transfer again the moment the button is back: the new run sends the rest.
    func testStopThenTransferAgainRightAwaySendsTheRest() throws {
        let app = launchApp()
        waitForLibrary(app)
        startTransferOfEverything(app)
        waitUntilReached(app, 3)
        app.buttons["Stop transfer"].tap()
        let again = transferPill(app)
        XCTAssertTrue(again.waitForExistence(timeout: 30), "no Transfer button after Stop")
        let rest = Int(again.label.components(separatedBy: " ")[1]) ?? -1
        again.tap()
        let done = app.staticTexts["\(rest) saved to Photos."]
        XCTAssertTrue(done.waitForExistence(timeout: 400), "the second run didn't send the \(rest) left (\(anySummary(app).exists ? anySummary(app).label : runningTitle(app) ?? "nothing"))")
    }

    /// Tap Cancel while the camera is still answering a Connect: the app must stay disconnected.
    /// The connect loop is cancelled, but a session that was already opening is installed anyway
    /// when the camera answers, so the photos appear as if you'd never tapped Cancel.
    func testCancelWhileConnectingStaysDisconnected() throws {
        let app = launchApp()
        waitForLibrary(app)
        disconnect(app)
        // A fresh camera (vcam otherwise holds the door after a goodbye) on a slow, laggy link,
        // so the connection takes a few seconds to open, as it can on real Wi-Fi.
        handshake("restart-camera")
        handshake("host-laggy-link")
        addTeardownBlock { [self] in handshake("host-normal-link") }
        let connect = app.buttons["Connect"]
        XCTAssertTrue(connect.waitForExistence(timeout: 10))
        connect.tap()
        let cancel = app.buttons["Cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 3), "no Cancel while connecting")
        cancel.tap()
        XCTAssertTrue(connect.waitForExistence(timeout: 5), "Cancel didn't go back to Connect")
        attachScreenshot(app, "cancel-tapped")
        sleep(20)
        attachScreenshot(app, "cancel-20s-later")
        XCTAssertTrue(connect.exists && !cameraTitle(app).exists,
                      "connected anyway after Cancel was tapped while connecting")
    }

    /// Two runs in a row that end the same way ("2 saved to Photos."), the first one's card
    /// dismissed: the second run's card has to show too. The dock hides a summary equal to the
    /// last one you dismissed, so the second run ends with no word at all.
    func testASecondRunEndingTheSameWayStillShowsItsSummary() throws {
        let app = launchApp()
        waitForLibrary(app)
        for _ in 0..<2 { app.buttons.matching(identifier: "Select").firstMatch.tap() }
        transferPill(app).tap()
        let card = app.staticTexts["2 saved to Photos."]
        XCTAssertTrue(card.waitForExistence(timeout: 60))
        app.buttons["Dismiss"].tap()
        XCTAssertTrue(card.waitForNonExistence(timeout: 5))
        for _ in 0..<2 { app.buttons.matching(identifier: "Select").firstMatch.tap() }
        transferPill(app).tap()
        XCTAssertTrue(app.buttons["Stop transfer"].waitForExistence(timeout: 10) || card.exists)
        let shown = card.waitForExistence(timeout: 60)
        attachScreenshot(app, "second-run-end")
        XCTAssertTrue(shown, "the second run finished with no summary: it read the same as the one dismissed before")
    }

    // MARK: 8. Photos permission

    /// The first transfer asks for Photos access in the middle of the flow. Allow, and the photos go.
    func testFirstTimePhotosPromptMidFlowThenTheTransferGoes() throws {
        handshake("host-photos-reset")
        addTeardownBlock { [self] in handshake("host-photos-grant") }
        let app = launchApp(allowPhotos: false)
        waitForLibrary(app)
        for i in 0..<2 { app.buttons.matching(identifier: "Select").element(boundBy: i).tap() }
        transferPill(app).tap()
        answerPhotosPrompt(allow: true)
        XCTAssertTrue(app.staticTexts["2 saved to Photos."].waitForExistence(timeout: 60), "the transfer didn't go after allowing Photos")
    }

    /// Deny Photos access at the prompt: nothing is lost, the photos stay picked, and the screen
    /// says how to turn access on.
    func testDenyingPhotosAccessKeepsThePickAndSaysHowToFixIt() throws {
        handshake("host-photos-reset")
        addTeardownBlock { [self] in handshake("host-photos-grant") }
        let app = launchApp(allowPhotos: false)
        waitForLibrary(app)
        for i in 0..<2 { app.buttons.matching(identifier: "Select").element(boundBy: i).tap() }
        transferPill(app).tap()
        answerPhotosPrompt(allow: false)
        let message = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Downlink needs permission to add photos'")).firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 10), "no word on why nothing was saved")
        attachScreenshot(app, "photos-denied")
        XCTAssertTrue(app.buttons["Transfer 2 to Photos"].exists, "the picked photos were dropped")
        // Tapping Transfer again with access still off says the same, rather than nothing.
        app.buttons.matching(NSPredicate(format: "label == 'Dismiss'")).firstMatch.tap()
        app.buttons["Transfer 2 to Photos"].tap()
        XCTAssertTrue(message.waitForExistence(timeout: 10), "a second try with access off says nothing")
    }

    // MARK: Helpers

    private func launchApp(fresh: Bool = true, allowPhotos: Bool = true, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        if allowPhotos {
            addUIInterruptionMonitor(withDescription: "Permissions") { alert in
                for label in ["Allow Full Access", "Allow", "OK"] where alert.buttons[label].exists {
                    alert.buttons[label].tap()
                    return true
                }
                return false
            }
        }
        let address = ProcessInfo.processInfo.environment["DOWNLINK_CAMERA_ADDRESS"] ?? "127.0.0.1"
        app.launchArguments += ["-downlink.cameraIP", address, "-downlink.method", "bluetooth"]
        // Without the flag the ledger and the filter from the last run are kept, as for a person.
        if fresh { app.launchArguments += ["-downlink.uitest", "1"] }
        app.launchArguments += extra
        app.launch()
        return app
    }

    private func waitForLibrary(_ app: XCUIApplication, count: Int? = nil) {
        XCTAssertTrue(cameraTitle(app).waitForExistence(timeout: 60), "never connected")
        let n = count ?? cardSize
        XCTAssertTrue(app.staticTexts["\(n) photos"].waitForExistence(timeout: 90), "the card's \(n) photos never listed")
    }

    private func startTransferOfEverything(_ app: XCUIApplication) {
        let selectAll = app.buttons["Select all"]
        XCTAssertTrue(selectAll.waitForExistence(timeout: 10))
        selectAll.tap()
        let transfer = app.buttons["Transfer \(cardSize) to Photos"]
        XCTAssertTrue(transfer.waitForExistence(timeout: 10))
        transfer.tap()
        XCTAssertTrue(app.buttons["Stop transfer"].waitForExistence(timeout: 30), "transfer never started")
    }

    /// The running pill's "Transferring, 12 of 120", or nil when there's no pill.
    private func runningTitle(_ app: XCUIApplication) -> String? {
        let pill = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Transferring, '")).firstMatch
        return pill.exists ? pill.label : nil
    }

    /// How many photos the run has reached, from the pill; nil when no transfer is running.
    private func reached(_ app: XCUIApplication) -> Int? {
        guard let title = runningTitle(app) else { return nil }
        let words = title.replacingOccurrences(of: "Transferring, ", with: "").components(separatedBy: " ")
        return words.count == 3 && words[1] == "of" ? Int(words[0]) : 0
    }

    @discardableResult
    private func waitUntilReached(_ app: XCUIApplication, _ n: Int, timeout: TimeInterval = 120) -> Int {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let r = reached(app), r >= n { return r }
            usleep(250_000)
        }
        attachScreenshot(app, "never-reached-\(n)")
        XCTFail("the transfer never reached photo \(n) (\(runningTitle(app) ?? "no pill"))")
        return reached(app) ?? 0
    }

    private func anySummary(_ app: XCUIApplication) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'saved to Photos'")).firstMatch
    }

    /// The header's "N photos" (0 for "No photos match these filters").
    private func photoCount(_ app: XCUIApplication) -> Int {
        let header = app.staticTexts.matching(NSPredicate(format: "label ENDSWITH ' photos' OR label ENDSWITH ' photo' OR label BEGINSWITH 'No photos'")).firstMatch
        guard header.exists else { return -1 }
        return Int(header.label.components(separatedBy: " ").first ?? "") ?? 0
    }

    /// Settings → Remembered transfers.
    private func rememberedTransfers(_ app: XCUIApplication) -> Int? {
        tab(app, "Settings").tap()
        let row = scrollTo(app, app.staticTexts["Remembered transfers"])
        XCTAssertTrue(row.exists)
        var value: Int?
        for _ in 0..<4 where value == nil {
            if let cell = app.cells.containing(.staticText, identifier: "Remembered transfers").allElementsBoundByIndex.first {
                value = cell.staticTexts.allElementsBoundByIndex.compactMap { Int($0.label) }.first
            }
            if value == nil {
                value = app.staticTexts.allElementsBoundByIndex.lazy.filter { $0.label.hasPrefix("Remembered transfers") }
                    .compactMap { Int($0.label.components(separatedBy: CharacterSet.decimalDigits.inverted).joined()) }.first
            }
            if value == nil { app.swipeUp() }
        }
        attachScreenshot(app, "settings-history")
        tab(app, "Transfer").tap()
        return value
    }

    /// Swipes up through a long Settings form until `element` is on screen.
    @discardableResult
    private func scrollTo(_ app: XCUIApplication, _ element: XCUIElement) -> XCUIElement {
        _ = element.waitForExistence(timeout: 3)
        var swipes = 0
        while !(element.exists && element.isHittable) && swipes < 6 {
            app.swipeUp()
            swipes += 1
        }
        return element
    }

    private func disconnect(_ app: XCUIApplication) {
        app.buttons["Back"].tap()
        let confirm = app.buttons["Disconnect"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        XCTAssertTrue(app.buttons["Connect"].waitForExistence(timeout: 10), "didn't land on the connect screen")
    }

    private func tab(_ app: XCUIApplication, _ name: String) -> XCUIElement {
        let inBar = app.tabBars.buttons[name]
        return inBar.exists ? inBar : app.buttons[name].firstMatch
    }

    /// A row of an inline picker in a Form.
    private func tapOption(_ app: XCUIApplication, _ label: String) {
        for candidate in [app.buttons[label], app.cells.containing(.staticText, identifier: label).firstMatch, app.staticTexts[label]] where candidate.exists {
            candidate.tap()
            return
        }
        XCTFail("no option \(label)")
    }

    private func cameraTitle(_ app: XCUIApplication) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label == 'X-T5' OR label == 'X-M5'")).firstMatch
    }

    private func transferPill(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Transfer ' AND label ENDSWITH 'to Photos'")).firstMatch
    }

    private func answerPhotosPrompt(allow: Bool) {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let alert = springboard.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 10), "no Photos prompt")
        let labels = allow ? ["Allow Full Access", "Allow", "OK"] : ["Don’t Allow", "Don't Allow"]
        for label in labels where alert.buttons[label].exists {
            alert.buttons[label].tap()
            return
        }
        XCTFail("no \(allow ? "Allow" : "Don't Allow") on the prompt: \(alert.buttons.allElementsBoundByIndex.map(\.label))")
    }

    /// Tells the host script to do something and waits for it.
    private func handshake(_ name: String, timeout: TimeInterval = 60) {
        guard let dir = signalDir else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // The host skips a step it has done before, so clear the last round first.
        let done = dir.appendingPathComponent(name + ".done")
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        try? FileManager.default.removeItem(at: done)
        FileManager.default.createFile(atPath: dir.appendingPathComponent(name).path, contents: nil)
        let deadline = Date().addingTimeInterval(timeout)
        while !FileManager.default.fileExists(atPath: done.path) && Date() < deadline { usleep(200_000) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: done.path), "host never finished \(name)")
    }

    private func note(_ name: String, _ text: String) {
        let attachment = XCTAttachment(string: text)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let dir = signalDir { try? text.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8) }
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
