import XCTest
@testable import Downlink

/// The fixes for the transfer and library defects found by the alternate-path tests: what a
/// stopped or interrupted run says, finding the photos again after the card changed, and where
/// "Since last transfer" starts.
@MainActor
final class TransferFixTests: XCTestCase {
    private var camera = ""

    override func setUp() {
        super.setUp()
        camera = "Fix test camera \(UUID().uuidString)"
        PTPDate.reportsUTC = true
    }

    /// "20261219T090000" for a moment, the way the X-M5 lists it (UTC).
    private func stamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss"
        return f.string(from: date)
    }

    private func photo(_ number: Int, handle: UInt32? = nil, taken: Date) -> CameraObject {
        CameraObject(handle: handle ?? UInt32(number), format: 0x3801, size: 6_000_000,
                     filename: String(format: "DSCF%04d.JPG", number), dateString: stamp(taken))
    }

    private var sinceLastTransfer: PhotoFilter { PhotoFilter(ratings: [], kinds: [], date: .sinceLastTransfer) }

    // MARK: What the card says (T2, T5)

    /// A stop says how many weren't sent, and any failures; a finished run reads as before.
    func testTheSummarySaysWhatWasntSent() {
        XCTAssertEqual(TransferQueue.summaryText(done: 5, failed: 1, notSent: 20, stopped: true),
                       "Stopped. 5 saved to Photos, 1 failed, 20 not sent.")
        XCTAssertEqual(TransferQueue.summaryText(done: 2, failed: 0, notSent: 26, stopped: true),
                       "Stopped. 2 saved to Photos, 26 not sent.")
        XCTAssertEqual(TransferQueue.summaryText(done: 28, failed: 0, notSent: 0, stopped: false), "28 saved to Photos.")
        XCTAssertEqual(TransferQueue.summaryText(done: 26, failed: 2, notSent: 0, stopped: false),
                       "26 saved to Photos, 2 failed. Tap Transfer again to retry them.")
        XCTAssertEqual(TransferQueue.summaryText(done: 25, failed: 0, gone: 3, notSent: 0, stopped: false),
                       "25 saved to Photos, 3 no longer on the camera.",
                       "photos deleted on the camera aren't failures to retry")
    }

    // MARK: The card changing under a run (L3)

    /// The X-M5's list is newest first and numbered by position. Camera off mid-run, the owner
    /// deletes the three oldest photos and shoots one, camera on: every handle moves. The run
    /// finds the photos it still has to send by name and date, at their new handles, and a photo
    /// that was deleted isn't found.
    func testTheRunFindsItsPhotosAgainAfterTheCardWasNumberedAfresh() async throws {
        let t0 = Date().addingTimeInterval(-86_400)
        let before = (0..<40).map { photo(1000 + $0, taken: t0.addingTimeInterval(Double($0) * 60)) }
        // Newest first, handles 1...: deleted 1000–1002, new 1040 at the front.
        let remaining = before.dropFirst(3).reversed()
        let new = photo(1040, taken: Date())
        let after = [new] + remaining
        let card = Dictionary(uniqueKeysWithValues: after.enumerated().map { i, o in
            (UInt32(i + 1), CameraObject(handle: UInt32(i + 1), format: o.format, size: o.size, filename: o.filename, dateString: o.dateString))
        })
        let wanted = [before[1], before[20], before[30], before[39]] // 1001 was deleted
        var described = 0
        let found = try await TransferQueue.locate(Set(wanted.map(\.stableKey)), notOlderThan: before[1].captureDate,
                                                   handles: Array(1...UInt32(after.count))) { handle in
            described += 1
            return card[handle]
        }
        XCTAssertNil(found[before[1].stableKey], "a deleted photo can't be found")
        for photo in wanted.dropFirst() {
            let now = try XCTUnwrap(found[photo.stableKey], "\(photo.filename) not found")
            XCTAssertEqual(now.filename, photo.filename)
            XCTAssertEqual(card[now.handle]?.stableKey, photo.stableKey, "found under the wrong handle")
            XCTAssertNotEqual(now.handle, photo.handle, "the handles did move")
        }
        XCTAssertLessThanOrEqual(described, after.count + 2)
    }

    /// The camera won't describe the entry at one end of its list (a folder, say): the walk still
    /// tells which end is newest from the next photo in, so it still stops past the oldest
    /// photo it wants rather than describing the whole card.
    func testFindingThePhotosAgainSurvivesAnEndTheCameraWontDescribe() async throws {
        let t0 = Date().addingTimeInterval(-30 * 86_400)
        let newestFirst = (0..<300).reversed().map { photo(3000 + $0, taken: t0.addingTimeInterval(Double($0) * 3600)) }
        var card = Dictionary(uniqueKeysWithValues: newestFirst.enumerated().map { i, o in
            (UInt32(i + 2), CameraObject(handle: UInt32(i + 2), format: o.format, size: o.size, filename: o.filename, dateString: o.dateString))
        })
        card[1] = nil // handle 1 is listed but the camera won't describe it
        let kept = newestFirst[5]
        let gone = photo(3290, taken: t0.addingTimeInterval(290.5 * 3600)) // never on the card
        var described = 0
        let found = try await TransferQueue.locate([kept.stableKey, gone.stableKey], notOlderThan: gone.captureDate,
                                                   handles: Array(1...301)) {
            described += 1
            return card[$0]
        }
        XCTAssertEqual(found[kept.stableKey]?.filename, kept.filename)
        XCTAssertNil(found[gone.stableKey])
        XCTAssertLessThan(described, 130, "walked \(described) of 301 entries")
    }

    /// Looking for recent photos on a big card stops once it's well past them, instead of
    /// describing every photo on the card.
    func testFindingThePhotosAgainStopsPastTheOldestOne() async throws {
        let t0 = Date().addingTimeInterval(-30 * 86_400)
        let newestFirst = (0..<500).reversed().map { photo(2000 + $0, taken: t0.addingTimeInterval(Double($0) * 3600)) }
        let card = Dictionary(uniqueKeysWithValues: newestFirst.enumerated().map { i, o in
            (UInt32(i + 1), CameraObject(handle: UInt32(i + 1), format: o.format, size: o.size, filename: o.filename, dateString: o.dateString))
        })
        let gone = photo(2490, taken: t0.addingTimeInterval(490.5 * 3600)) // never on the card
        var described = 0
        let found = try await TransferQueue.locate([gone.stableKey], notOlderThan: gone.captureDate, handles: Array(1...500)) {
            described += 1
            return card[$0]
        }
        XCTAssertTrue(found.isEmpty)
        XCTAssertLessThan(described, 130, "walked \(described) of 500 photos looking for one that's gone")
    }

    // MARK: Since last transfer (T1)

    /// A run fails one photo and sends the newer ones after it: the failed one stays listed under
    /// "Since last transfer" so it can be retried, though newer photos went across.
    func testAPhotoThatFailedStaysListedThoughNewerOnesWereSent() {
        let t0 = Date().addingTimeInterval(-3600)
        let run = (1...6).map { photo($0, taken: t0.addingTimeInterval(Double($0) * 60)) }
        for (i, p) in run.enumerated() where i != 2 { TransferLedger.shared.record(camera: camera, object: p) }
        TransferLedger.shared.keepListed(camera: camera, object: run[2])
        let bound = TransferLedger.shared.lastTransfer(camera: camera)
        XCTAssertEqual(bound, run[1].captureDate, "the bound goes back to the newest photo sent before the failure")
        XCTAssertTrue(sinceLastTransfer.matchesDate(run[2].captureDate, lastTransfer: bound), "the failed photo is hidden")
    }

    /// Nothing failed: keeping a photo listed that's older than the bound already does nothing.
    func testKeepListedLeavesTheBoundAloneWhenThePhotoIsNewer() {
        let t0 = Date().addingTimeInterval(-3600)
        let sent = photo(1, taken: t0)
        TransferLedger.shared.record(camera: camera, object: sent)
        TransferLedger.shared.keepListed(camera: camera, object: photo(2, taken: t0.addingTimeInterval(60)))
        XCTAssertEqual(TransferLedger.shared.lastTransfer(camera: camera), sent.captureDate)
    }

    /// A burst: several photos in the same second. A run stopped between two of them leaves the
    /// unsent one listed; the one that went across isn't.
    func testABurstPhotoInTheSameSecondAsTheLastOneSentStaysListed() {
        let second = Date().addingTimeInterval(-600)
        let first = photo(1, taken: second), mate = photo(2, taken: second)
        TransferLedger.shared.record(camera: camera, object: first)
        let bound = TransferLedger.shared.lastTransfer(camera: camera)
        XCTAssertTrue(sinceLastTransfer.matchesDate(mate.captureDate, lastTransfer: bound, sent: false))
        XCTAssertFalse(sinceLastTransfer.matchesDate(first.captureDate, lastTransfer: bound, sent: true))
    }

    /// The bound is camera time, read the same way as the photos' dates, so the camera's date
    /// mode (UTC or local) can't put a photo on the wrong side of it.
    func testTheBoundAndThePhotosAreReadWithTheSameClock() {
        let t0 = Date().addingTimeInterval(-7200)
        let sent = photo(1, taken: t0), next = photo(2, taken: t0.addingTimeInterval(60))
        TransferLedger.shared.record(camera: camera, object: sent)
        defer { PTPDate.reportsUTC = true }
        for utc in [true, false] {
            PTPDate.reportsUTC = utc
            let bound = TransferLedger.shared.lastTransfer(camera: camera)
            XCTAssertTrue(sinceLastTransfer.matchesDate(next.captureDate, lastTransfer: bound), "utc: \(utc)")
            XCTAssertFalse(sinceLastTransfer.matchesDate(sent.captureDate, lastTransfer: bound), "utc: \(utc)")
        }
    }

    /// An older ledger knows only the iPhone's time of the last save. Its bound is worked out
    /// again from the photos it says were sent (their keys carry their capture time), per camera.
    func testAnOlderLedgerGetsItsBoundFromThePhotosItSent() {
        let keys: Set<String> = [
            "X-M5|DSCF0038.JPG|20261213T073500",
            "X-M5|DSCF0012.JPG|20261213T061000",
            "X-M5|DSCF0039.MOV|",                 // no date: ignored
            "X|T5|DSCF0100.JPG|20261101T100000",  // a camera name with a bar in it
        ]
        XCTAssertEqual(TransferLedger.newestSent(in: keys), ["X-M5": "20261213T073500", "X|T5": "20261101T100000"])
    }

    /// While a run goes the grid keeps the bound it had when the run started; it moves after.
    func testTheLibraryHoldsTheBoundWhileARunGoes() {
        let library = CameraLibrary(connection: ConnectionManager())
        let before = library.lastTransferDate
        library.holdSinceLastTransfer()
        // camera "" is the library's camera before any connection
        TransferLedger.shared.record(camera: "", object: photo(9000, taken: Date().addingTimeInterval(-60)))
        XCTAssertEqual(library.lastTransferDate, before, "the bound moved mid-run")
        library.releaseSinceLastTransfer()
        XCTAssertNotNil(library.lastTransferDate)
    }

    // MARK: A run the app was ended in the middle of (AL1, AL2)

    private func runStore() -> UnfinishedRunStore {
        UnfinishedRunStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("unfinished-\(UUID().uuidString).json"))
    }

    private func unfinishedRun(of photos: [CameraObject], saved: [Int]) -> UnfinishedRun {
        var run = UnfinishedRun(camera: camera, keys: photos.map(\.stableKey), started: Date())
        run.saved = Set(saved.map { photos[$0].stableKey })
        return run
    }

    /// What's kept on disk comes back as it was: how far the run got, and what's left.
    func testAnUnfinishedRunIsKeptOnDiskAndSaysHowFarItGot() {
        let store = runStore()
        let t0 = Date().addingTimeInterval(-3600)
        let photos = (1...5).map { photo($0, taken: t0.addingTimeInterval(Double($0) * 60)) }
        let run = unfinishedRun(of: photos, saved: [0, 1])
        store.save(run)
        XCTAssertEqual(store.load(), run)
        XCTAssertEqual(store.load()?.unsent, photos.dropFirst(2).map(\.stableKey))
        XCTAssertEqual(TransferQueue.unfinishedText(run), "Last transfer didn't finish: 2 of 5 saved.")
        store.remove()
        XCTAssertNil(store.load())
    }

    /// The next launch offers the run; Carry on picks the photos it hadn't saved, listed or not
    /// yet, and the record stays until a run starts, in case the app is ended again first.
    func testCarryOnPicksThePhotosTheLastRunHadntSaved() {
        let store = runStore()
        defer { store.remove() }
        let t0 = Date().addingTimeInterval(-3600)
        let photos = (1...5).map { photo($0, taken: t0.addingTimeInterval(Double($0) * 60)) }
        let run = unfinishedRun(of: photos, saved: [0, 1])
        store.save(run)
        let connection = ConnectionManager()
        let library = CameraLibrary(connection: connection)
        let queue = TransferQueue(connection: connection, library: library, runStore: store)
        XCTAssertEqual(queue.unfinished, run)
        queue.carryOn()
        XCTAssertNil(queue.unfinished)
        XCTAssertEqual(library.selected, Set(photos.dropFirst(2).map(\.stableKey)))
        XCTAssertNotNil(store.load())
    }

    /// Closing the card forgets the run, on disk too.
    func testClosingTheUnfinishedCardForgetsTheRun() {
        let store = runStore()
        let photos = (1...3).map { photo($0, taken: Date().addingTimeInterval(Double(-$0) * 60)) }
        store.save(unfinishedRun(of: photos, saved: [0]))
        let connection = ConnectionManager()
        let queue = TransferQueue(connection: connection, library: CameraLibrary(connection: connection), runStore: store)
        queue.closeUnfinished()
        XCTAssertNil(queue.unfinished)
        XCTAssertNil(store.load())
        XCTAssertNil(TransferQueue(connection: connection, library: CameraLibrary(connection: connection), runStore: store).unfinished)
    }

    /// The app was ended after photo 3 failed and 4 and 5 were saved: the run never got to its
    /// end, which keeps a failed photo listed. The next launch does it, so photo 3 still shows
    /// under "Since last transfer".
    func testAFailureInARunTheAppNeverSawToTheEndStaysListed() {
        let store = runStore()
        defer { store.remove() }
        let t0 = Date().addingTimeInterval(-3600)
        let photos = (1...6).map { photo($0, taken: t0.addingTimeInterval(Double($0) * 60)) }
        for i in [0, 1, 3, 4] { TransferLedger.shared.record(camera: camera, object: photos[i]) }
        store.save(unfinishedRun(of: photos, saved: [0, 1, 3, 4]))
        XCTAssertEqual(TransferLedger.shared.lastTransfer(camera: camera), photos[4].captureDate)
        let connection = ConnectionManager()
        _ = TransferQueue(connection: connection, library: CameraLibrary(connection: connection), runStore: store)
        XCTAssertEqual(TransferLedger.shared.lastTransfer(camera: camera), photos[1].captureDate)
        let bound = TransferLedger.shared.lastTransfer(camera: camera)
        XCTAssertTrue(sinceLastTransfer.matchesDate(photos[2].captureDate, lastTransfer: bound, sent: false))
    }

    /// Pause and resume need a run: idle, they leave the queue as it was.
    func testPauseAndResumeDoNothingWithoutARun() {
        let connection = ConnectionManager()
        let queue = TransferQueue(connection: connection, library: CameraLibrary(connection: connection), runStore: runStore())
        queue.pause(reason: "In the background", now: true)
        XCTAssertNil(queue.pausedReason)
        XCTAssertFalse(queue.isPaused)
        queue.resume()
        XCTAssertFalse(queue.isRunning)
    }

    /// An app ended mid-file leaves its part-download in the temporary folder; the next launch
    /// removes it (and an empty one), and nothing else there.
    func testPartDownloadsAnEndedAppLeftAreRemovedAtLaunch() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("leftovers-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        fm.createFile(atPath: TransferQueue.downloadFile(for: "DSCF1007.JPG", in: folder).path, contents: Data(count: 2048))
        fm.createFile(atPath: TransferQueue.downloadFile(for: "DSCF1005.JPG", in: folder).path, contents: nil)
        let others = ["unfinished-\(UUID().uuidString).json", "speed-test-\(UUID().uuidString)", UUID().uuidString, "notes.txt"]
        for name in others { fm.createFile(atPath: folder.appendingPathComponent(name).path, contents: nil) }

        TransferQueue.removeLeftoverDownloads(in: folder)

        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: folder.path)), Set(others))
    }

    // MARK: No camera coming (NotConnected)

    /// Nothing is connecting any more (here no camera is paired, as after Forget this camera):
    /// the run stops at once, keeping the photos still to send, instead of trying each one three
    /// times and failing it ("0 saved to Photos, 3 failed").
    func testARunWithNoCameraComingStopsAndSaysSo() async throws {
        try XCTSkipIf(SavedCameraStore.load() != nil, "this simulator has a paired camera")
        let connection = ConnectionManager()
        connection.cameraIP = ConnectionManager.defaultCameraIP
        connection.method = .bluetooth
        let store = runStore()
        defer { store.remove() }
        let queue = TransferQueue(connection: connection, library: CameraLibrary(connection: connection), runStore: store)
        queue.photosAccess = { true }
        let photos = (1...3).map { photo($0, taken: Date().addingTimeInterval(Double(-$0) * 60)) }
        queue.start(photos.map { CameraItem(object: $0) })
        let deadline = Date().addingTimeInterval(10)
        while queue.isRunning, Date() < deadline { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertFalse(queue.isRunning, "the run waited for a camera that isn't coming")
        XCTAssertEqual(queue.summary?.outcome, .stopped)
        XCTAssertEqual(queue.summary?.text, "Stopped: the camera isn't connected. 0 saved to Photos, 3 not sent.")
        XCTAssertEqual(queue.failedCount, 0, "photos failed for want of a camera")
        XCTAssertEqual(store.load()?.unsent.count, 3, "the run is kept as unfinished")
    }

    // MARK: Which way the camera lists (L8)

    /// The camera won't describe the first two entries (vcam doesn't): the order still comes
    /// from the nearest photos it will describe, and stays unknown if none will.
    func testTheListOrderComesFromTheNearestPhotosTheCameraDescribes() async throws {
        let t0 = Date().addingTimeInterval(-86_400)
        let newestFirst = (0..<30).reversed().map { photo(4000 + $0, handle: UInt32(30 - $0 + 2), taken: t0.addingTimeInterval(Double($0) * 60)) }
        var card = Dictionary(uniqueKeysWithValues: newestFirst.map { ($0.handle, $0) })
        let handles = [UInt32(1), 2] + newestFirst.map(\.handle) // 1 and 2 refused
        let order = try await CameraLibrary.listsNewestFirst(handles: handles) { card[$0] }
        XCTAssertEqual(order, true)
        let reversed = try await CameraLibrary.listsNewestFirst(handles: Array(handles.reversed())) { card[$0] }
        XCTAssertEqual(reversed, false)
        card.removeAll()
        let unknown = try await CameraLibrary.listsNewestFirst(handles: handles) { card[$0] }
        XCTAssertNil(unknown, "no photo described at either end: the order isn't known, so the scan mustn't stop early")
    }

    // MARK: Choose dates (L4)

    /// A range saved the wrong way round reads, and filters, the right way round.
    func testAReversedRangeReadsTheRightWayRound() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let d18 = cal.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 15))!
        let d20 = cal.date(from: DateComponents(year: 2026, month: 12, day: 20))!
        let reversed = PhotoFilter.DateFilter.range(from: d20, to: d18)
        XCTAssertEqual(reversed.label, "Dec 18 – Dec 20")
        let filter = PhotoFilter(ratings: [], kinds: [], date: reversed)
        XCTAssertEqual(filter.earliestDate(lastTransfer: nil, calendar: cal), cal.startOfDay(for: d18))
    }
}
