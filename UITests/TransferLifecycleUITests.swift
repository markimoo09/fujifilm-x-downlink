import XCTest

/// The transfer lifecycle against vcam: stopping, carrying on, the camera going away
/// mid-run, disconnecting, filters and the completion card. Needs `Tools/run-uitests.sh`
/// (DOWNLINK_VCAM=1) and, for the checks on Photos, the ledger and the temp folder, the
/// host hooks in HOST_HOOKS: host-photos-mark, host-photos-check, host-app-state,
/// host-revoke-photos and host-grant-photos (they write into the signal folder).
final class TransferLifecycleUITests: XCTestCase {
    private var signalDir: URL?

    override func setUpWithError() throws {
        continueAfterFailure = false
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["DOWNLINK_VCAM"] == "1", "Set DOWNLINK_VCAM=1 with vcam running to run this test")
        if let dir = env["DOWNLINK_SIGNAL_DIR"] { signalDir = URL(fileURLWithPath: dir) }
    }

    // MARK: - 1. Stop, then Transfer again

    /// Stop a run partway, then tap Transfer again without disconnecting: it offers exactly the
    /// photos that weren't sent, carries on with only those, and Photos ends up with each photo
    /// once. The photo in flight at Stop leaves no temp file and isn't in the ledger.
    func testStopThenTransferAgainSendsOnlyTheRestAndNothingTwice() throws {
        let app = launchApp()
        let n = try connectAndFilter(app, date: "Today")
        handshake("host-photos-mark")

        startAll(app, expecting: n)
        waitForProgress(app, reached: 4)
        app.buttons["Stop transfer"].tap()
        let sent = stoppedCount(app)
        attachScreenshot(app, "1-stopped")
        XCTAssertGreaterThanOrEqual(sent, 2)
        XCTAssertLessThan(sent, n, "the run finished before Stop")

        // The rest, and only the rest, is still picked.
        XCTAssertTrue(app.buttons["Transfer \(n - sent) to Photos"].waitForExistence(timeout: 10),
                      "Transfer doesn't offer the \(n - sent) unsent photos")
        XCTAssertTrue(app.staticTexts["\(n - sent) of \(n) selected"].exists, "selection after Stop is wrong")

        // The photo that was mid-download: no temp file left, not in the ledger.
        handshake("host-app-state")
        XCTAssertFalse(read("apptmp.txt").contains("DSCF"), "a temp file was left behind: \(read("apptmp.txt"))")
        XCTAssertEqual(ledgerKeys().count, sent, "the ledger doesn't match what was saved")

        app.buttons["Transfer \(n - sent) to Photos"].tap()
        XCTAssertTrue(app.staticTexts["\(n - sent) saved to Photos."].waitForExistence(timeout: 240), "carrying on didn't finish")
        attachScreenshot(app, "1-carried-on")

        handshake("host-photos-check")
        let added = lines("photos-added.txt")
        XCTAssertEqual(Set(added).count, n, "not every photo reached Photos")
        XCTAssertEqual(added.count, n, "some photos were saved twice: \(duplicates(added))")
        XCTAssertTrue(app.staticTexts["\(n) photos"].waitForExistence(timeout: 10), "something is still selected")
        XCTAssertFalse(transferPill(app).exists)

        // Everything on screen is marked as on this iPhone now.
        XCTAssertEqual(cells(app, containing: "already on this iPhone").count, cells(app, containing: "").count,
                       "some sent photos aren't marked as on this iPhone")
    }

    // MARK: - 6. Since last transfer

    /// With "Since last transfer" on, start a big run and stop it after a few photos. The rest of
    /// the batch stays on screen during the run, and afterwards Transfer offers the unsent ones.
    /// Today every saved photo stamps "last transfer" with the current time, so the grid empties
    /// under the progress pill ("No photos match these filters") and after Stop there's nothing
    /// to carry on with: the unsent photos can't be found with this filter.
    func testSinceLastTransferKeepsTheUnsentPhotosDuringAndAfterAStoppedRun() throws {
        continueAfterFailure = true
        let app = launchApp()
        let n = try connectAndFilter(app, date: "Since last transfer")
        startAll(app, expecting: n)
        waitForProgress(app, reached: 4)
        attachScreenshot(app, "6-mid-run")
        XCTAssertFalse(app.staticTexts["No photos match these filters"].exists,
                       "the grid emptied mid-run under Since last transfer")
        XCTAssertGreaterThan(cells(app, containing: "").count, 0, "no photos on screen mid-run")

        app.buttons["Stop transfer"].tap()
        let sent = stoppedCount(app)
        attachScreenshot(app, "6-stopped")
        XCTAssertTrue(app.buttons["Transfer \(n - sent) to Photos"].waitForExistence(timeout: 10),
                      "after Stop, Since last transfer doesn't offer the \(n - sent) unsent photos")
        XCTAssertTrue(app.staticTexts["\(n - sent) of \(n - sent) selected"].exists
                      || app.staticTexts["\(n - sent) of \(n) selected"].exists,
                      "the unsent photos aren't listed under Since last transfer")
    }

    // MARK: - 10. Completion card

    /// Send two photos, dismiss the card, send two more: the second run's card must show.
    /// The dock hides a summary equal to the last dismissed one, so a second "2 saved to
    /// Photos." never appears and the owner gets no sign the second run finished.
    func testTheCompletionCardShowsForASecondTransferWithTheSameResult() throws {
        let app = launchApp()
        _ = try connectAndFilter(app, date: "Today")

        pick(app, 2)
        app.buttons["Transfer 2 to Photos"].tap()
        let card = app.staticTexts["2 saved to Photos."]
        XCTAssertTrue(card.waitForExistence(timeout: 60), "first run didn't finish")
        // Let the card finish sliding in, as a person would, or the tap lands on a photo behind it.
        sleep(2)
        app.buttons["Dismiss"].tap()
        XCTAssertTrue(card.waitForNonExistence(timeout: 5), "the card didn't go away")

        pick(app, 2)
        app.buttons["Transfer 2 to Photos"].tap()
        XCTAssertTrue(app.buttons["Stop transfer"].waitForExistence(timeout: 10), "second run didn't start")
        XCTAssertTrue(app.buttons["Stop transfer"].waitForNonExistence(timeout: 60), "second run didn't finish")
        let shown = card.waitForExistence(timeout: 5)
        attachScreenshot(app, "10-second-run-done")
        XCTAssertTrue(shown, "no completion card after the second run")
    }

    /// Stop a run, Back → Disconnect, Connect again: the old "Stopped." card doesn't greet you,
    /// and the next run's card does show.
    func testNoStaleSummaryAfterDisconnectAndConnect() throws {
        let app = launchApp()
        let n = try connectAndFilter(app, date: "Today")
        startAll(app, expecting: n)
        waitForProgress(app, reached: 3)
        app.buttons["Stop transfer"].tap()
        let sent = stoppedCount(app)

        disconnectAndReconnect(app)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Stopped.'")).firstMatch.exists,
                       "the old summary came back after reconnecting")
        attachScreenshot(app, "10-reconnected")
        _ = try connectAndFilter(app, date: nil)
        app.buttons["Select all"].tap()
        let rest = transferPill(app)
        XCTAssertTrue(rest.waitForExistence(timeout: 10))
        XCTAssertEqual(rest.label, "Transfer \(n - sent) to Photos", "select all after reconnecting picked the wrong photos")
        rest.tap()
        XCTAssertTrue(app.staticTexts["\(n - sent) saved to Photos."].waitForExistence(timeout: 240),
                      "no card for the run after reconnecting")
    }

    // MARK: - 3. Camera off mid-run

    /// Camera off for ~10 s mid-run, then back: the pill says it's reconnecting, the run
    /// carries on by itself, and every photo lands in Photos exactly once.
    func testCameraOffForTenSecondsMidRunResumesAndSavesEachPhotoOnce() throws {
        try cameraOffMidRun(seconds: 10)
    }

    /// The same with the camera off for a minute (the owner shooting a few frames).
    func testCameraOffForAMinuteMidRunResumesAndSavesEachPhotoOnce() throws {
        try cameraOffMidRun(seconds: 60)
    }

    private func cameraOffMidRun(seconds: UInt32) throws {
        let app = launchApp()
        let n = try connectAndFilter(app, date: "Today")
        handshake("host-photos-mark")
        startAll(app, expecting: n)
        waitForProgress(app, reached: 4)

        handshake("stop-camera")
        let reconnecting = runningPill(app, containing: "Reconnecting")
        XCTAssertTrue(reconnecting.waitForExistence(timeout: 30), "the pill never said it was reconnecting")
        attachScreenshot(app, "3-camera-off")
        sleep(seconds)
        XCTAssertTrue(app.buttons["Stop transfer"].exists, "the run ended while the camera was off")
        handshake("start-camera")

        let done = app.staticTexts["\(n) saved to Photos."].waitForExistence(timeout: 300)
        attachScreenshot(app, "3-after")
        XCTAssertTrue(done, "the run didn't carry on to the end after the camera came back")
        handshake("host-photos-check")
        let added = lines("photos-added.txt")
        XCTAssertEqual(Set(added).count, n, "not every photo reached Photos")
        XCTAssertEqual(added.count, n, "some photos were saved twice: \(duplicates(added))")
    }

    /// The camera goes off mid-run and never comes back: the run waits (it doesn't fail on its
    /// own), Stop ends it straight away with an honest summary, and once the camera is back
    /// Transfer carries on with the rest.
    func testStopEndsARunWaitingForACameraThatNeverComesBack() throws {
        let app = launchApp()
        let n = try connectAndFilter(app, date: "Today")
        handshake("host-photos-mark")
        startAll(app, expecting: n)
        waitForProgress(app, reached: 3)
        handshake("stop-camera")
        XCTAssertTrue(runningPill(app, containing: "Reconnecting").waitForExistence(timeout: 30))
        sleep(20)
        attachScreenshot(app, "3-waiting")
        XCTAssertTrue(app.buttons["Stop transfer"].exists, "the run gave up by itself")
        app.buttons["Stop transfer"].tap()
        let started = Date()
        let sent = stoppedCount(app, timeout: 10)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "Stop took too long while reconnecting")
        attachScreenshot(app, "3-stopped-offline")

        handshake("start-camera")
        let rest = app.buttons["Transfer \(n - sent) to Photos"]
        XCTAssertTrue(rest.waitForExistence(timeout: 10), "the unsent photos aren't offered after Stop")
        expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: rest)
        waitForExpectations(timeout: 90)
        sleep(1)
        rest.tap()
        XCTAssertTrue(app.staticTexts["\(n - sent) saved to Photos."].waitForExistence(timeout: 240), "carrying on didn't finish")
        handshake("host-photos-check")
        let added = lines("photos-added.txt")
        XCTAssertEqual(added.count, n, "photos missing or saved twice: \(duplicates(added))")
        XCTAssertEqual(Set(added).count, n)
    }

    // MARK: - 4. Disconnect while reconnecting

    /// Camera off mid-run; while the app is reconnecting the owner taps Back → Disconnect.
    /// The run stops, the connect screen shows and stays, and after Connect select all offers
    /// exactly the photos that weren't sent.
    func testDisconnectWhileTheCameraIsOffMidRun() throws {
        let app = launchApp()
        let n = try connectAndFilter(app, date: "Today")
        handshake("host-photos-mark")
        startAll(app, expecting: n)
        waitForProgress(app, reached: 3)
        handshake("stop-camera")
        XCTAssertTrue(runningPill(app, containing: "Reconnecting").waitForExistence(timeout: 30))

        app.buttons["Back"].tap()
        XCTAssertTrue(app.staticTexts["The transfer will stop. Photos already saved stay in Photos."].waitForExistence(timeout: 5),
                      "the confirmation doesn't warn that the transfer will stop")
        app.buttons["Disconnect"].tap()
        let connect = app.buttons["Connect"]
        XCTAssertTrue(connect.waitForExistence(timeout: 10), "didn't land on the connect screen")
        attachScreenshot(app, "4-disconnected")
        handshake("host-app-state")
        let sent = ledgerKeys().count

        handshake("start-camera")
        sleep(3)
        XCTAssertTrue(connect.exists, "reconnected by itself after Disconnect")
        connect.tap()
        _ = try connectAndFilter(app, date: nil)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Stopped.'")).firstMatch.exists,
                       "the stopped run's summary greeted the new connection")
        app.buttons["Select all"].tap()
        XCTAssertTrue(app.buttons["Transfer \(n - sent) to Photos"].waitForExistence(timeout: 10),
                      "select all didn't pick exactly the \(n - sent) unsent photos")
        app.buttons["Transfer \(n - sent) to Photos"].tap()
        XCTAssertTrue(app.staticTexts["\(n - sent) saved to Photos."].waitForExistence(timeout: 240))
        handshake("host-photos-check")
        let added = lines("photos-added.txt")
        XCTAssertEqual(added.count, n, "photos missing or saved twice: \(duplicates(added))")
    }

    // MARK: - 5. The 13 December path

    /// Pick the whole card, transfer, Stop partway, Back → Disconnect, Connect, carry on. Under
    /// each date filter the unsent photos are listed, selectable, and counted right.
    func testThirteenDecemberPathUnderEveryDateFilter() throws {
        continueAfterFailure = true
        let app = launchApp()
        let n = try connectAndFilter(app, date: nil) // any date
        startAll(app, expecting: n)
        waitForProgress(app, reached: 6)
        app.buttons["Stop transfer"].tap()
        let sent = stoppedCount(app)
        disconnectAndReconnect(app)
        XCTAssertEqual(try connectAndFilter(app, date: nil), n, "Any date: wrong count after reconnecting")

        // Any date: the sent ones are marked, select all picks the rest.
        app.buttons["Select all"].tap()
        XCTAssertEqual(transferPill(app).label, "Transfer \(n - sent) to Photos", "Any date: select all picked the wrong photos")
        attachScreenshot(app, "5-any")

        // Last 7 days: the whole card (it spans three days).
        let week = try connectAndFilter(app, date: "Last 7 days", from: "Any date")
        XCTAssertEqual(week, n, "Last 7 days lost photos")
        XCTAssertTrue(app.staticTexts["\(n - sent) of \(n) selected"].exists, "Last 7 days: selection count wrong")

        // Today: a subset; the selection is still the unsent ones within it.
        let today = try connectAndFilter(app, date: "Today", from: "Last 7 days")
        XCTAssertTrue(app.staticTexts["\(today) of \(today) selected"].exists
                      || app.staticTexts.matching(NSPredicate(format: "label ENDSWITH 'of \(today) selected'")).firstMatch.exists,
                      "Today: selection count wrong")
        attachScreenshot(app, "5-today")

        // Since last transfer: the unsent ones must be here to carry on with.
        _ = try? connectAndFilter(app, date: "Since last transfer", from: "Today", timeout: 15)
        attachScreenshot(app, "5-since-last")
        XCTAssertTrue(app.staticTexts["\(n - sent) of \(n - sent) selected"].waitForExistence(timeout: 10),
                      "Since last transfer doesn't list the \(n - sent) photos the stopped run never sent")
    }

    // MARK: - 9. No permission to add photos

    /// Photos access turned off: the owner is told why and what to do, nothing is marked sent,
    /// the selection stays, and once access is back Transfer works.
    func testWithoutPhotosPermissionTheOwnerIsToldAndKeepsTheSelection() throws {
        continueAfterFailure = true
        handshake("host-revoke-photos")
        let app = launchApp()
        _ = try connectAndFilter(app, date: "Today")
        pick(app, 3)
        app.buttons["Transfer 3 to Photos"].tap()
        let told = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'needs permission to add photos'")).firstMatch
        XCTAssertTrue(told.waitForExistence(timeout: 20), "no message about the Photos permission")
        attachScreenshot(app, "9-denied")
        XCTAssertTrue(app.buttons["Transfer 3 to Photos"].waitForExistence(timeout: 5), "the selection was lost")
        XCTAssertEqual(cells(app, containing: "already on this iPhone").count, 0)
        XCTAssertFalse(app.buttons["Open Photos"].exists && !app.buttons["Open Settings"].exists,
                       "the card offers Open Photos, not a way to Settings, for a permission problem")

        // Granting access ends the app, as iOS does when a permission changes; start it again.
        app.terminate()
        handshake("host-grant-photos")
        handshake("restart-camera")
        app.launch()
        _ = try connectAndFilter(app, date: "Today")
        pick(app, 3)
        app.buttons["Transfer 3 to Photos"].tap()
        XCTAssertTrue(app.staticTexts["3 saved to Photos."].waitForExistence(timeout: 60), "Transfer didn't work once access was back")
    }

    // MARK: - 11. Double taps

    /// Transfer tapped twice starts one run; Stop tapped twice stops it; Transfer straight after
    /// carries on and isn't cancelled by the stopped run's late clean-up (the camera's cancel
    /// flag is global, and cleared only when a run or a session ends).
    func testDoubleTapsOnTransferAndStopLeaveTheNextRunWorking() throws {
        let app = launchApp()
        let n = try connectAndFilter(app, date: "Today")
        handshake("host-photos-mark")
        app.buttons["Select all"].tap()
        let pill = transferPill(app)
        XCTAssertTrue(pill.waitForExistence(timeout: 10))
        pill.doubleTap()
        waitForProgress(app, reached: 3)
        let label = runningPill(app, containing: "").label
        XCTAssertTrue(label.hasSuffix(" of \(n)"), "double tap queued a different run: \(label)")

        app.buttons["Stop transfer"].doubleTap()
        let sent = stoppedCount(app)
        let rest = app.buttons["Transfer \(n - sent) to Photos"]
        XCTAssertTrue(rest.waitForExistence(timeout: 10))
        rest.tap()
        // A leaked cancel skips every photo in well under a second and then reports
        // "0 saved to Photos." as if the run had finished.
        let zero = app.staticTexts.matching(NSPredicate(format: "label == '0 saved to Photos.' OR label == 'Stopped. 0 saved to Photos.'")).firstMatch
        let skipped = zero.waitForExistence(timeout: 5)
        attachScreenshot(app, "11-after-double-stop")
        XCTAssertFalse(skipped, "the run after a double-tapped Stop skipped every photo: \(zero.exists ? zero.label : "")")
        XCTAssertTrue(app.staticTexts["\(n - sent) saved to Photos."].waitForExistence(timeout: skipped ? 5 : 240), "carrying on didn't finish")
        handshake("host-photos-check")
        let added = lines("photos-added.txt")
        XCTAssertEqual(added.count, n, "photos missing or saved twice: \(duplicates(added))")
    }

    // MARK: - 7. Changing things mid-run

    /// Mid-run the owner deselects all, then switches the date filter away and back. The run
    /// carries on with what it started with and no Transfer button appears beside the pill.
    /// After Stop, nothing is left picked (all was deselected), so no Transfer button either.
    func testChangingFiltersAndSelectionMidRunLeavesTheRunAlone() throws {
        let app = launchApp()
        let n = try connectAndFilter(app, date: nil) // the whole card: long enough to fiddle mid-run
        startAll(app, expecting: n)
        waitForProgress(app, reached: 2)

        let deselect = app.buttons["Deselect all"]
        XCTAssertTrue(deselect.waitForExistence(timeout: 5), "no Deselect all during the run")
        deselect.tap()
        chooseDate(app, "Today", from: "Any date")
        attachScreenshot(app, "7-deselected-mid-run")
        XCTAssertFalse(transferPill(app).exists, "a Transfer button showed during the run")
        let pill = runningPill(app, containing: "")
        XCTAssertTrue(pill.exists, "the run ended while the filter changed")
        if pill.exists { XCTAssertTrue(pill.label.hasSuffix(" of \(n)"), "the run changed size: \(pill.label)") }
        chooseDate(app, "Any date", from: "Today")
        XCTAssertFalse(transferPill(app).exists, "a Transfer button showed during the run")

        app.buttons["Stop transfer"].tap()
        _ = stoppedCount(app)
        attachScreenshot(app, "7-stopped")
        XCTAssertFalse(transferPill(app).waitForExistence(timeout: 3), "photos stayed selected after Deselect all mid-run")
        XCTAssertTrue(app.staticTexts["\(n) photos"].waitForExistence(timeout: 5), "the header doesn't show the whole card unpicked")
    }

    /// Opens the date menu (its pill reads `from`) and picks `to`, without waiting for a rescan.
    private func chooseDate(_ app: XCUIApplication, _ to: String, from: String) {
        let pill = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", from)).firstMatch
        XCTAssertTrue(pill.waitForExistence(timeout: 5), "no \(from) filter pill")
        pill.tap()
        let item = app.buttons[to]
        XCTAssertTrue(item.waitForExistence(timeout: 5), "no \(to) in the date menu")
        item.tap()
    }

    // MARK: - Helpers

    /// A fresh camera for every test: vcam holds the door ("Press OK on the camera") for a new
    /// client while the last test's app, killed without a goodbye, still has its session.
    private func launchApp() -> XCUIApplication {
        // The last test's app first, or it takes the restarted camera and this one waits at
        // "Press OK". terminate() on a new XCUIApplication does nothing to an app an earlier test
        // launched; activate() takes hold of the running app (or starts one) so terminate() can end it.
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
        // Let the same step run again later in this test.
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        try? FileManager.default.removeItem(at: done)
    }

    private func read(_ file: String) -> String {
        guard let dir = signalDir else { return "" }
        return (try? String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8)) ?? ""
    }

    private func lines(_ file: String) -> [String] {
        read(file).split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    }

    private func ledgerKeys() -> [String] {
        guard let data = read("ledger.json").data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        return json["keys"] as? [String] ?? []
    }

    private func duplicates(_ names: [String]) -> [String] {
        Dictionary(grouping: names, by: { $0 }).filter { $0.value.count > 1 }.keys.sorted()
    }

    /// The photos screen is up: its Back button only exists there (the connect stage also shows
    /// the camera's name, so the name alone doesn't prove a connection).
    private func libraryShown(_ app: XCUIApplication) -> XCUIElement {
        app.buttons["Back"]
    }

    private func transferPill(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Transfer ' AND label ENDSWITH 'to Photos'")).firstMatch
    }

    /// The progress capsule: "Transferring, 3 of 12" or "Transferring, Reconnecting".
    private func runningPill(_ app: XCUIApplication, containing text: String) -> XCUIElement {
        let format = text.isEmpty ? "label BEGINSWITH 'Transferring, '" : "label BEGINSWITH 'Transferring, ' AND label CONTAINS %@"
        let predicate = text.isEmpty ? NSPredicate(format: format) : NSPredicate(format: format, text)
        return app.descendants(matching: .any).matching(predicate).firstMatch
    }

    private func cells(_ app: XCUIApplication, containing text: String) -> XCUIElementQuery {
        let predicate = text.isEmpty ? NSPredicate(format: "label BEGINSWITH 'DSCF'")
                                     : NSPredicate(format: "label BEGINSWITH 'DSCF' AND label CONTAINS %@", text)
        return app.buttons.matching(predicate)
    }

    /// Waits until the run has reached its `count`th photo ("Transferring, 4 of 28").
    private func waitForProgress(_ app: XCUIApplication, reached count: Int, timeout: TimeInterval = 120) {
        let pill = runningPill(app, containing: "")
        XCTAssertTrue(pill.waitForExistence(timeout: 30), "the transfer never started")
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if pill.exists, let k = Int(pill.label.dropFirst("Transferring, ".count).split(separator: " ").first ?? ""), k >= count { return }
            usleep(150_000)
        }
        XCTFail("the run never reached photo \(count)")
    }

    /// Waits for "Stopped. N saved to Photos." and returns N.
    private func stoppedCount(_ app: XCUIApplication, timeout: TimeInterval = 30) -> Int {
        let stopped = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Stopped.'")).firstMatch
        XCTAssertTrue(stopped.waitForExistence(timeout: timeout), "the transfer didn't stop")
        let words = stopped.label.split(separator: " ")
        return words.count > 1 ? Int(words[1]) ?? -1 : -1
    }

    /// Waits for the photos, optionally switching the date filter (from `from`, the pill's
    /// current text), and returns how many photos the header lists.
    @discardableResult
    private func connectAndFilter(_ app: XCUIApplication, date: String?, from: String = "Any date",
                                  timeout: TimeInterval = 60) throws -> Int {
        XCTAssertTrue(libraryShown(app).waitForExistence(timeout: 60), "never connected")
        if let date {
            let pill = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", from)).firstMatch
            XCTAssertTrue(pill.waitForExistence(timeout: 10), "no \(from) filter pill")
            pill.tap()
            let item = app.buttons[date]
            XCTAssertTrue(item.waitForExistence(timeout: 5), "no \(date) in the date menu")
            item.tap()
        }
        let header = app.staticTexts.matching(NSPredicate(format: "label ENDSWITH ' photos' OR label ENDSWITH ' selected' OR label == '1 photo' OR label == 'No photos match these filters'")).firstMatch
        XCTAssertTrue(header.waitForExistence(timeout: timeout), "no photos listed")
        // Let the listing settle (the scan publishes in batches).
        var last = ""
        var stableSince = Date()
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let now = header.exists ? header.label : ""
            if now != last { last = now; stableSince = Date() }
            if Date().timeIntervalSince(stableSince) > 2.5, !app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Reading'")).firstMatch.exists { break }
            usleep(250_000)
        }
        let words = last.split(separator: " ")
        if last.hasSuffix(" selected"), words.count >= 3 { return Int(words[2]) ?? 0 }
        return Int(words.first ?? "") ?? 0
    }

    /// Select all, check the count, tap Transfer.
    private func startAll(_ app: XCUIApplication, expecting n: Int) {
        let selectAll = app.buttons["Select all"]
        XCTAssertTrue(selectAll.waitForExistence(timeout: 10))
        selectAll.tap()
        let pill = app.buttons["Transfer \(n) to Photos"]
        XCTAssertTrue(pill.waitForExistence(timeout: 10), "select all didn't pick all \(n)")
        pill.tap()
    }

    /// Picks `count` photos that aren't picked yet, by their circles.
    private func pick(_ app: XCUIApplication, _ count: Int) {
        for _ in 0..<count {
            let circle = app.buttons["Select"].firstMatch
            XCTAssertTrue(circle.waitForExistence(timeout: 10), "nothing left to pick")
            circle.tap()
        }
        XCTAssertTrue(app.buttons["Transfer \(count) to Photos"].waitForExistence(timeout: 10))
    }

    /// Back → Disconnect, then Connect again (vcam holds the door after a goodbye; a restart
    /// stands in for pressing OK on the camera).
    private func disconnectAndReconnect(_ app: XCUIApplication) {
        app.buttons["Back"].tap()
        let disconnect = app.buttons["Disconnect"]
        XCTAssertTrue(disconnect.waitForExistence(timeout: 5))
        disconnect.tap()
        let connect = app.buttons["Connect"]
        XCTAssertTrue(connect.waitForExistence(timeout: 10), "didn't land on the connect screen")
        handshake("restart-camera")
        connect.tap()
        XCTAssertTrue(libraryShown(app).waitForExistence(timeout: 60), "never reconnected")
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
