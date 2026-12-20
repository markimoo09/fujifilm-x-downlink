import XCTest

/// The library screen's alternate paths against vcam: filters changed mid-scan, "Since last
/// transfer" during and after a run, Choose dates, the lightbox while a run goes, pull to refresh
/// mid-run, and the card changing under a running transfer.
///
/// Run with Tools/run-uitests.sh on the 120-photo card (28 of them today: 13 on the 17th, 39 on
/// the 18th, 40 on the 19th; ratings 57×5★, 31×4★, 25×3★, 7 unrated). The card-change test needs
/// HOST_HOOKS with host-shift-card, host-restore-card, host-mark and host-collect.
final class LibraryEdgeUITests: XCTestCase {
    private var signalDir: URL?

    override func setUpWithError() throws {
        // Keep going after a failed check so every screen of a scenario is captured.
        continueAfterFailure = true
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["DOWNLINK_VCAM"] == "1", "Set DOWNLINK_VCAM=1 with vcam running to run this test")
        if let dir = env["DOWNLINK_SIGNAL_DIR"] { signalDir = URL(fileURLWithPath: dir) }
    }

    // MARK: Filters changed while the card is first read (scenario 3)

    /// Flip rating and date filters while the first scan of a cold card is still reading it.
    /// Each change cancels the scan and chains a new one. Once it's done the count must be the
    /// final filter's (5★, any date: 57), with no "Looking for photos" or "Checking ratings" left.
    func testChangingFiltersQuicklyWhileTheCardIsFirstReadSettlesOnTheRightCount() throws {
        handshake("restart-camera")
        let app = launchApp()
        XCTAssertTrue(app.buttons["Back"].waitForExistence(timeout: 90), "never connected")
        let reading = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Reading'")).firstMatch
        let wasReading = reading.waitForExistence(timeout: 20)
        attachScreenshot(app, "c-first-read")

        rateFilter(app, [5])
        pickDate(app, "Today")
        rateFilter(app, [4, 5])
        pickDate(app, "Last 7 days")
        pickDate(app, "Any date")
        rateFilter(app, [5])
        attachScreenshot(app, "c-after-flips")

        let settled = app.staticTexts["57 photos"].waitForExistence(timeout: 180)
        attachScreenshot(app, "c-settled")
        XCTAssertTrue(settled, "count never settled on 57 (5★, any date); headline: \(headline(app))")
        XCTAssertFalse(app.staticTexts["Looking for photos"].exists)
        XCTAssertFalse(app.staticTexts["Checking ratings"].exists, "stuck on Checking ratings")
        if !wasReading { print("note: the scan was already over before the filters changed (warm cache)") }
    }

    // MARK: Choose dates (scenario 3)

    /// Choose dates: From 18 Dec, To 19 Dec, then From moved on to 20 Dec. The To picker only
    /// offers days from From on, but nothing moves To, so Apply sets "Dec 20 – Dec 19" and the
    /// grid says "No photos match these filters" though the card has photos on all three days.
    func testChooseDatesWithFromMovedPastToStillShowsPhotos() throws {
        guard let app = launchListed() else { return }

        dateMenu(app).tap()
        tapMenuItem(app, "Choose dates…")
        let apply = app.buttons["Apply"]
        XCTAssertTrue(apply.waitForExistence(timeout: 10), "no Choose dates sheet")
        let pickers = app.datePickers
        XCTAssertGreaterThanOrEqual(pickers.count, 2, "no From/To pickers")
        guard pickers.count >= 2 else { return }
        pickDay(app, picker: pickers.element(boundBy: 0), day: "December 18")
        pickDay(app, picker: pickers.element(boundBy: 1), day: "December 19")
        pickDay(app, picker: pickers.element(boundBy: 0), day: "December 20")
        attachScreenshot(app, "d-sheet")
        apply.tap()

        XCTAssertTrue(apply.waitForNonExistence(timeout: 10))
        attachScreenshot(app, "d-applied")
        let reversed = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Dec 20 – Dec 19'")).firstMatch
        XCTAssertFalse(reversed.exists, "the date pill reads 'Dec 20 – Dec 19'")
        XCTAssertFalse(app.staticTexts["No photos match these filters"].waitForExistence(timeout: 15),
                       "a To date before From empties the grid")
    }

    // MARK: Lightbox during a transfer (scenario 8)

    /// With "Since last transfer", start sending today's photos and open one full screen. When
    /// the first photo lands in Photos, "last transfer" becomes now and every photo drops out of
    /// the filter; the lightbox's photos go with them, and with them its Close button and counter:
    /// a black screen with no way out.
    func testLightboxKeepsItsCloseButtonWhileATransferSavesPhotos() throws {
        guard let app = launchListed() else { return }
        pickDate(app, "Since last transfer")
        XCTAssertTrue(app.staticTexts["120 photos"].waitForExistence(timeout: 30), "never sent: all 120 are new")
        selectToday(app)
        transferPill(app).tap()

        let cell = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'DSCF'")).firstMatch
        XCTAssertTrue(cell.waitForExistence(timeout: 10))
        cell.tap()
        let close = app.buttons["Close"]
        XCTAssertTrue(close.waitForExistence(timeout: 10), "the opened photo has no Close button (black screen?)")
        attachScreenshot(app, "l-open")

        // About a photo a second at 48 Mbit/s: within 20 s several land in Photos.
        let gone = XCTWaiter().wait(for: [expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: close)], timeout: 20)
        attachScreenshot(app, "l-after-saves")
        XCTAssertEqual(gone, .timedOut, "the lightbox lost its Close button and counter while the transfer saved photos")
        if close.exists { close.tap() }
    }

    // MARK: Pull to refresh mid-run (scenario 7)

    /// Pull to refresh while today's photos are going across: the run carries on and finishes,
    /// and the listing is whole afterwards.
    func testPullToRefreshDuringATransferLetsItFinish() throws {
        guard let app = launchListed() else { return }
        selectToday(app)
        transferPill(app).tap()
        XCTAssertTrue(app.buttons["Stop transfer"].waitForExistence(timeout: 20), "transfer never started")
        let cell = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'DSCF'")).firstMatch
        cell.swipeDown(velocity: .slow)
        attachScreenshot(app, "p-pulled")
        let done = app.staticTexts["28 saved to Photos."].waitForExistence(timeout: 180)
        attachScreenshot(app, "p-done")
        XCTAssertTrue(done, "the run didn't finish after pull to refresh")
        XCTAssertTrue(app.staticTexts["120 photos"].waitForExistence(timeout: 30), "listing incomplete after refresh; headline: \(headline(app))")
    }

    // MARK: Since last transfer, during and after a stopped run (scenario 3, the 13 December case)

    /// "Since last transfer", never transferred before: all 120 show. Send today's 28 and stop
    /// partway. During the run the photos stay on screen with their progress, and after Stop the
    /// ones it never reached are still listed, still picked, with Transfer ready to carry on.
    /// Today the first saved photo moves "last transfer" to now: the grid empties mid-run and
    /// after Stop there's nothing to pick and no Transfer button.
    func testSinceLastTransferKeepsTheRunsPhotosOnScreenAndPickableAfterStop() throws {
        guard let app = launchListed() else { return }
        pickDate(app, "Since last transfer")
        XCTAssertTrue(app.staticTexts["120 photos"].waitForExistence(timeout: 30), "never sent: all 120 are new")
        selectToday(app)
        XCTAssertTrue(app.staticTexts["28 of 120 selected"].waitForExistence(timeout: 10))
        transferPill(app).tap()

        // Wait until a few have been saved.
        let pill = progressPill(app)
        let fewSaved = NSPredicate(format: "label MATCHES 'Transferring, ([4-9]|[1-2][0-9]) of 28'")
        let progressed = XCTWaiter().wait(for: [expectation(for: fewSaved, evaluatedWith: pill)], timeout: 60)
        attachScreenshot(app, "s-mid-run")
        XCTAssertEqual(progressed, .completed, "the run never got going; pill: \(pill.exists ? pill.label : "none")")
        XCTAssertFalse(app.staticTexts["No photos match these filters"].exists, "the grid emptied while the run was going")

        app.buttons["Stop transfer"].tap()
        let stopped = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Stopped.'")).firstMatch
        XCTAssertTrue(stopped.waitForExistence(timeout: 30), "transfer didn't stop")
        attachScreenshot(app, "s-stopped")
        XCTAssertFalse(app.staticTexts["No photos match these filters"].exists, "after Stop the unsent photos are gone from the list")
        XCTAssertTrue(transferPill(app).waitForExistence(timeout: 5), "no Transfer button to carry on with the photos still picked")
    }

    // MARK: The card changes under a running transfer (scenarios 1 and 2)

    /// Sending today's 28; the camera goes off partway, the owner deletes the three oldest photos
    /// and takes a new one, and the camera comes back. The app reconnects by itself and carries
    /// on. Every photo saved must be the photo picked, under its own name, and the new photo
    /// (never picked) must not be marked as on this iPhone. vcam renumbers its handles when the
    /// card changes, as a deletion does on a camera that numbers by position, and the run
    /// downloads by the old handles.
    func testTheCardChangingUnderARunningTransferSavesOnlyThePickedPhotos() throws {
        guard let app = launchListed() else { return }
        handshake("host-mark")
        selectToday(app)
        transferPill(app).tap()
        let pill = progressPill(app)
        let fewSaved = NSPredicate(format: "label MATCHES 'Transferring, ([4-9]|1[0-9]) of 28'")
        XCTAssertEqual(XCTWaiter().wait(for: [expectation(for: fewSaved, evaluatedWith: pill)], timeout: 60), .completed,
                       "the run never got going")

        handshake("host-shift-card", timeout: 90)
        attachScreenshot(app, "x-card-changed")
        let finished = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'saved to Photos'")).firstMatch
        XCTAssertTrue(finished.waitForExistence(timeout: 240), "the run never finished after the card changed")
        attachScreenshot(app, "x-finished")
        _ = app.staticTexts["118 photos"].waitForExistence(timeout: 60)
        attachScreenshot(app, "x-relisted")

        let newMarked = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'DSCF1120.JPG' AND label CONTAINS 'already on this iPhone'"))
        XCTAssertEqual(newMarked.count, 0, "the new photo, never sent, is marked as on this iPhone")

        handshake("host-collect", timeout: 120)
        if let dir = signalDir, let report = try? String(contentsOf: dir.appendingPathComponent("saved-check.txt"), encoding: .utf8) {
            let att = XCTAttachment(string: report); att.name = "saved-check"; att.lifetime = .keepAlways; add(att)
            let wrong = report.split(separator: "\n").filter { $0.hasPrefix("MISMATCH") }
            XCTAssertTrue(wrong.isEmpty, "photos saved under another photo's name: \(wrong.joined(separator: "; "))")
        } else {
            XCTFail("no saved-check report from the host")
        }
        handshake("host-restore-card", timeout: 60)
    }

    // MARK: Helpers

    /// A fresh camera (vcam holds the door after the previous test's app went away, as the camera
    /// does after a goodbye, until OK is pressed), the app, and the whole card listed.
    private func launchListed() -> XCUIApplication? {
        // The previous test's app first, so it can't take the restarted camera.
        // terminate() on a new XCUIApplication does nothing to an app an earlier test launched;
        // activate() takes hold of the running app (or starts one) so terminate() can end it.
        let previous = XCUIApplication()
        previous.activate()
        previous.terminate()
        handshake("restart-camera")
        let app = launchApp()
        guard app.buttons["Back"].waitForExistence(timeout: 90) else {
            attachScreenshot(app, "never-connected-\(name)")
            XCTFail("never connected")
            return nil
        }
        guard app.staticTexts["120 photos"].waitForExistence(timeout: 180) else {
            attachScreenshot(app, "not-listed-\(name)")
            XCTFail("card not listed; headline: \(headline(app))")
            return nil
        }
        return app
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
        let address = ProcessInfo.processInfo.environment["DOWNLINK_CAMERA_ADDRESS"] ?? "127.0.0.1"
        app.launchArguments += ["-downlink.cameraIP", address, "-downlink.method", "bluetooth", "-downlink.uitest", "1"]
        app.launch()
        return app
    }

    private func handshake(_ name: String, timeout: TimeInterval = 60) {
        guard let dir = signalDir else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // The host acts on a request once per name: clear an earlier round so this one runs too.
        let done = dir.appendingPathComponent(name + ".done")
        try? FileManager.default.removeItem(at: done)
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        FileManager.default.createFile(atPath: dir.appendingPathComponent(name).path, contents: nil)
        let deadline = Date().addingTimeInterval(timeout)
        while !FileManager.default.fileExists(atPath: done.path) && Date() < deadline { usleep(200_000) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: done.path), "host never finished \(name)")
    }

    private func transferPill(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Transfer ' AND label ENDSWITH 'to Photos'")).firstMatch
    }

    /// The running transfer's capsule ("Transferring, 3 of 28").
    private func progressPill(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Transferring, '")).firstMatch
    }

    private func headline(_ app: XCUIApplication) -> String {
        let h = app.staticTexts.matching(NSPredicate(format: "label ENDSWITH ' photos' OR label ENDSWITH ' selected' OR label == 'Looking for photos' OR label == 'No photos match these filters'")).firstMatch
        return h.exists ? h.label : "none"
    }

    /// The day header's "Select all from Today" circle.
    private func selectToday(_ app: XCUIApplication) {
        let today = app.buttons["Select all from Today"]
        XCTAssertTrue(today.waitForExistence(timeout: 10), "no Today header")
        today.tap()
        XCTAssertTrue(transferPill(app).waitForExistence(timeout: 10), "nothing picked")
    }

    private static let dateLabels = ["Any date", "Today", "Last 7 days", "Since last transfer"]

    /// The date filter pill, whatever it reads now.
    private func dateMenu(_ app: XCUIApplication) -> XCUIElement {
        let p = NSPredicate(format: "label IN %@ OR label CONTAINS ' – ' OR label MATCHES '^[A-Z][a-z]{2} [0-9]{1,2}$'", Self.dateLabels)
        return app.buttons.matching(p).firstMatch
    }

    private func pickDate(_ app: XCUIApplication, _ label: String) {
        let pill = dateMenu(app)
        XCTAssertTrue(pill.waitForExistence(timeout: 10), "no date pill")
        pill.tap()
        tapMenuItem(app, label)
    }

    /// A menu item, not the pill that may carry the same words.
    private func tapMenuItem(_ app: XCUIApplication, _ label: String) {
        let inMenu = app.collectionViews.buttons[label]
        if inMenu.waitForExistence(timeout: 5) { inMenu.tap(); return }
        let any = app.buttons.matching(NSPredicate(format: "label == %@", label))
        XCTAssertGreaterThan(any.count, 0, "no menu item \(label)")
        any.element(boundBy: any.count - 1).tap()
    }

    /// Sets the rating filter to exactly `stars` (the menu stays open while ticking).
    private func rateFilter(_ app: XCUIApplication, _ stars: [Int]) {
        let pill = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Rating'")).firstMatch
        XCTAssertTrue(pill.waitForExistence(timeout: 10))
        pill.tap()
        tapMenuItem(app, "Any rating")
        pill.tap()
        for n in stars { app.buttons[n == 1 ? "1 star" : "\(n) stars"].tap() }
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08)).tap()
    }

    /// Opens a compact date picker and taps a day in its calendar, then closes the calendar.
    private func pickDay(_ app: XCUIApplication, picker: XCUIElement, day: String) {
        if picker.isHittable { picker.tap() } else { picker.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
        let cell = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", day)).firstMatch
        if cell.waitForExistence(timeout: 5) {
            cell.tap()
        } else {
            attachScreenshot(app, "no-day-\(day)")
            XCTFail("couldn't find \(day) in the calendar")
        }
        // Tap well away from the calendar, low on the sheet, to close it.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.06, dy: 0.97)).tap()
        if !cell.waitForNonExistence(timeout: 3) {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.06, dy: 0.55)).tap()
            _ = cell.waitForNonExistence(timeout: 3)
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
