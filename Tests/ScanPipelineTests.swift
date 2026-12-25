import XCTest
@testable import Downlink

final class ScanPipelineTests: XCTestCase {
    // MARK: Batching

    func testPublishesSixAtOnceWhenPhotosComeQuickly() {
        let t0 = Date()
        var batch = PublishBatcher(size: 6, maxWait: 1, now: t0)
        for i in 1...5 {
            batch.add()
            XCTAssertFalse(batch.isDue(now: t0.addingTimeInterval(Double(i) * 0.01)), "only \(i) waiting")
        }
        batch.add()
        XCTAssertTrue(batch.isDue(now: t0.addingTimeInterval(0.06)))
        batch.published(now: t0.addingTimeInterval(0.06))
        XCTAssertEqual(batch.waiting, 0)
    }

    /// A new photo costs the X-M5 about 0.46 s (info + header): that comes out as rows of three.
    func testColdCardFillsAboutARowAtATime() {
        let t0 = Date()
        var batch = PublishBatcher(now: t0)
        var sizes: [Int] = []
        for i in 1...12 {
            let now = t0.addingTimeInterval(Double(i) * 0.46)
            batch.add()
            if batch.isDue(now: now) {
                sizes.append(batch.waiting)
                batch.published(now: now)
            }
        }
        XCTAssertEqual(sizes, [3, 3, 3, 3])
    }

    func testNothingWaitingIsNeverDue() {
        let t0 = Date()
        let batch = PublishBatcher(now: t0)
        XCTAssertFalse(batch.isDue(now: t0.addingTimeInterval(60)))
    }

    // MARK: One read per photo

    @MainActor
    func testSameKeyRunsOnceWhileUnderWay() async throws {
        let reads = InFlight<String>()
        var runs = 0
        let work: @MainActor () async throws -> Void = {
            runs += 1
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        async let a: Void = reads.run("DSCF0001.JPG", work)
        async let b: Void = reads.run("DSCF0001.JPG", work)
        async let c: Void = reads.run("DSCF0002.JPG", work)
        _ = try await (a, b, c)
        XCTAssertEqual(runs, 2, "the second caller for DSCF0001 waits for the first read")

        // Finished work isn't remembered here (the caller checks what's saved); a new call runs.
        try await reads.run("DSCF0001.JPG", work)
        XCTAssertEqual(runs, 3)
    }

    @MainActor
    func testWaitersSeeTheSameError() async {
        let reads = InFlight<Int>()
        struct Boom: Error {}
        let work: @MainActor () async throws -> Void = {
            try await Task.sleep(nanoseconds: 20_000_000)
            throw Boom()
        }
        async let a: Void = reads.run(1, work)
        async let b: Void = reads.run(1, work)
        do { _ = try await a; XCTFail("should throw") } catch { XCTAssertTrue(error is Boom) }
        do { _ = try await b; XCTFail("should throw") } catch { XCTAssertTrue(error is Boom) }
    }

    // MARK: Which headers the scan reads

    private func jpeg(_ name: String = "DSCF0001.JPG", date: String = "20261212T093300", size: UInt32 = 167_936, handle: UInt32 = 1) -> CameraObject {
        CameraObject(handle: handle, format: 0x3801, size: size, filename: name, dateString: date)
    }

    private func policy(ratings: Set<Int> = [], kinds: Set<FileKind> = [.jpeg], date: PhotoFilter.DateFilter = .any) -> HeaderPolicy {
        HeaderPolicy(filter: PhotoFilter(ratings: ratings, kinds: kinds, date: date), lastTransfer: nil, camera: "test")
    }

    func testRatingFilterReadsUnknownRatingsOnly() {
        let unrated = policy(ratings: [0])
        let photo = jpeg()
        XCTAssertTrue(unrated.wantsHeader(photo, rating: nil, thumbnailKnown: true), "rating unknown: must read")
        XCTAssertFalse(unrated.wantsHeader(photo, rating: 0, thumbnailKnown: true), "both known")
        XCTAssertTrue(unrated.wantsHeader(photo, rating: 0, thumbnailKnown: false), "shows, no thumbnail yet")
        XCTAssertFalse(unrated.wantsHeader(photo, rating: 3, thumbnailKnown: false), "won't show: no thumbnail needed")
    }

    func testTypeAndDateFiltersSkipTheRead() {
        let raf = CameraObject(handle: 2, format: 0xB103, size: 30_000_000, filename: "DSCF0001.RAF", dateString: "20261212T093300")
        XCTAssertFalse(policy(ratings: [0]).wantsHeader(raf, rating: nil, thumbnailKnown: false), "JPEG filter: RAF only listed")

        let old = jpeg(date: "20200101T120000")
        XCTAssertFalse(policy(ratings: [0], date: .last7Days).wantsHeader(old, rating: nil, thumbnailKnown: false))
        let recent = jpeg(date: ptpDate(Date().addingTimeInterval(-3600)))
        XCTAssertTrue(policy(ratings: [0], date: .last7Days).wantsHeader(recent, rating: nil, thumbnailKnown: false))
    }

    func testThumbnailOnlyReadsStopWhenTurnedOff() {
        var any = policy()
        XCTAssertTrue(any.wantsHeader(jpeg(), rating: nil, thumbnailKnown: false))
        XCTAssertFalse(any.wantsHeader(jpeg(), rating: nil, thumbnailKnown: true), "no rating needed, thumbnail saved")
        any.thumbnails = false
        XCTAssertFalse(any.wantsHeader(jpeg(), rating: nil, thumbnailKnown: false), "past the first screens: prefetched later")

        var unrated = policy(ratings: [0])
        unrated.thumbnails = false
        XCTAssertTrue(unrated.wantsHeader(jpeg(), rating: nil, thumbnailKnown: false), "a needed rating is always read")
    }

    func testHowMuchIsReadWithTheInfo() {
        XCTAssertEqual(HeaderPolicy.headerLength(jpeg()), 98_304)
        XCTAssertEqual(HeaderPolicy.headerLength(jpeg(size: 50_000)), 50_000)
        XCTAssertEqual(HeaderPolicy.headerLength(CameraObject(handle: 3, format: 0xB103, size: 30_000_000, filename: "A.RAF", dateString: "")), 160)
        XCTAssertNil(HeaderPolicy.headerLength(CameraObject(handle: 4, format: 0x300D, size: 9_000_000, filename: "A.MOV", dateString: "")))
    }

    private func ptpDate(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = PTPDate.reportsUTC ? TimeZone(identifier: "UTC")! : .current
        f.dateFormat = "yyyyMMdd'T'HHmmss"
        return f.string(from: date)
    }

    // MARK: Remembered card

    func testRememberedDetailsSurviveSaveAndLoad() async {
        let camera = "test-\(UUID().uuidString)"
        let objects: [UInt32: CameraObject] = [911: jpeg("DSCF0790.JPG", handle: 911), 2: jpeg("DSCF0001.JPG", date: "20261205T011207", handle: 2)]
        ObjectCache.save(objects, camera: camera)
        let loaded = await ObjectCache.load(camera: camera)
        XCTAssertEqual(loaded, objects)
        ObjectCache.forget(camera: camera)
    }

    /// The warm reconnect re-described all 89 files because pull-to-refresh deleted the
    /// remembered details, even with no camera connected (the pull worked on the connect screen).
    @MainActor
    func testPullToRefreshWithoutACameraKeepsTheRememberedCard() async throws {
        let library = CameraLibrary(connection: ConnectionManager())
        let camera = "" // no camera connected, so no name yet
        let objects: [UInt32: CameraObject] = [911: jpeg("DSCF0790.JPG", handle: 911)]
        ObjectCache.save(objects, camera: camera)
        defer { ObjectCache.forget(camera: camera) }

        library.rescan()
        try await Task.sleep(nanoseconds: 200_000_000) // let any scan it started run
        let loaded = await ObjectCache.load(camera: camera)
        XCTAssertEqual(loaded, objects)
    }

    @MainActor
    func testListDirectionFromBothEnds() {
        let newest = jpeg("DSCF0790.JPG", date: "20261212T095100")
        let oldest = jpeg("DSCF0001.JPG", date: "20261205T011207")
        XCTAssertTrue(CameraLibrary.listsNewestFirst(first: newest, last: oldest))
        XCTAssertFalse(CameraLibrary.listsNewestFirst(first: oldest, last: newest))
        let sameTime = jpeg("DSCF0791.JPG", date: "20261212T095100")
        XCTAssertTrue(CameraLibrary.listsNewestFirst(first: sameTime, last: newest), "same second: file number decides")
    }

    // MARK: The list on screen

    /// The list on screen is kept between changes; everything it depends on still changes it.
    @MainActor
    func testTheListOnScreenFollowsEveryChange() {
        let saved = FilterStore.load()
        defer { FilterStore.save(saved) }
        let library = CameraLibrary(connection: ConnectionManager())
        library.filter = PhotoFilter(ratings: [], kinds: [.jpeg], date: .any)
        XCTAssertTrue(library.matching.isEmpty)

        let name = UUID().uuidString // not rated or sent by another test
        let a = jpeg("\(name)-a.JPG", date: "20261224T120000", handle: 3)
        let b = jpeg("\(name)-b.JPG", date: "20261220T120000", handle: 2)
        let raw = CameraObject(handle: 1, format: 0xB103, size: 1, filename: "\(name).RAF", dateString: "20261220T120000")
        library.listForTests([a, b, raw])
        XCTAssertEqual(library.matching.map(\.id), [3, 2])
        XCTAssertEqual(library.matchingByDay.map { $0.items.map(\.id) }, [[3], [2]])

        library.filter.kinds = [.jpeg, .raw]
        XCTAssertEqual(library.matching.map(\.id), [3, 2, 1])

        library.filter.ratings = [5]
        XCTAssertTrue(library.matching.isEmpty, "none rated yet")
        library.rateForTests(b, 5)
        XCTAssertEqual(library.matching.map(\.id), [2])

        library.toggleSelected(library.matching[0])
        XCTAssertEqual(library.toTransfer.map(\.id), [2])
        library.filter.ratings = []
        XCTAssertEqual(library.toTransfer.map(\.id), [2])
        library.toggleAll(library.matching)
        XCTAssertEqual(library.toTransfer.map(\.id), [3, 2, 1])
        library.markTransferred(a)
        XCTAssertEqual(library.toTransfer.map(\.id), [2, 1], "sent photos leave the selection")
        library.toggleSelected(library.matching[1])
        XCTAssertEqual(library.toTransfer.map(\.id), [1])
        library.clearSelection()
        XCTAssertTrue(library.toTransfer.isEmpty)
    }

    /// Tapping photos while a big card loaded froze the app: every tap worked out the whole
    /// card's list again, for each view that shows something about it.
    @MainActor
    func testSelectingDoesNotWorkOutTheListAgain() {
        let saved = FilterStore.load()
        defer { FilterStore.save(saved) }
        let library = CameraLibrary(connection: ConnectionManager())
        library.filter = PhotoFilter(ratings: [], kinds: [.jpeg], date: .any)
        library.listForTests((1...50).map { jpeg("DSCF\(1000 + $0).JPG", handle: UInt32($0)) })
        func storage() -> UnsafePointer<CameraItem>? { library.matching.withUnsafeBufferPointer(\.baseAddress) }

        let before = storage()
        library.toggleSelected(library.matching[7])
        XCTAssertEqual(library.toTransfer.count, 1)
        XCTAssertEqual(storage(), before, "the same list, not another copy")
        library.rateForTests(library.matching[0].object, 3)
        XCTAssertNotEqual(storage(), before, "a new rating can change what shows")
        XCTAssertEqual(library.matching[0].rating, 3)
    }
}
