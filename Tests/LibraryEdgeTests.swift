import XCTest
@testable import Downlink

/// Edge cases of the card listing, its filters and the remembered card (alternate paths, not
/// the happy path). Tests named `...Defect...` style describe what the owner sees today and
/// fail until it's fixed; the rest pin behaviour that already works.
@MainActor
final class LibraryEdgeTests: XCTestCase {

    // MARK: Fixtures

    private static let utc = TimeZone(identifier: "UTC")!
    /// The owner is in UTC+8 (the X-M5 lists dates in UTC).
    private static let manila = TimeZone(identifier: "Asia/Manila")!

    private func calendar(_ zone: TimeZone) -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = zone
        return c
    }

    /// A UTC PTP date string ("20261220T013000") for a moment.
    private func ptp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = Self.utc
        f.dateFormat = "yyyyMMdd'T'HHmmss"
        return f.string(from: date)
    }

    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12, _ min: Int = 0, in zone: TimeZone = manila) -> Date {
        calendar(zone).date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }

    private func photo(_ handle: UInt32, name: String? = nil, taken: Date, ext: String = "JPG", format: UInt16 = 0x3801) -> CameraObject {
        CameraObject(handle: handle, format: format, size: 6_000_000,
                     filename: name ?? String(format: "DSCF%04d.%@", 1000 + Int(handle), ext), dateString: ptp(taken))
    }

    override func setUp() {
        super.setUp()
        PTPDate.reportsUTC = true // X-M5 over the X App-style link
    }

    // MARK: Since last transfer (scenario 3, and the 13 December incident)

    /// The owner sends 108 photos with "Since last transfer", stops after 38 to use the camera,
    /// and comes back: the 70 photos that never went across must still be listed. Today the
    /// ledger moves "last transfer" to the moment each photo is saved, so after the stop the
    /// filter hides every photo shot before photo 38 was saved: all 70 unsent ones vanish and
    /// the grid says "No photos match these filters".
    func testSinceLastTransferStillListsPhotosAStoppedRunNeverSent() {
        let camera = "LibraryEdgeTests-\(UUID().uuidString)"
        let filter = PhotoFilter(ratings: [], kinds: [.jpeg], date: .sinceLastTransfer)
        let shootStart = Date().addingTimeInterval(-3 * 86_400)
        let card = (0..<108).map { photo(UInt32($0 + 1), taken: shootStart.addingTimeInterval(Double($0) * 600)) }

        // Never transferred: everything counts as new.
        let before = TransferLedger.shared.lastTransfer(camera: camera)
        XCTAssertNil(before)
        XCTAssertEqual(card.filter { filter.matchesDate($0.captureDate, lastTransfer: before) }.count, 108)

        // The run saves the oldest 38 (TransferQueue sends oldest first), then the owner taps Stop.
        for obj in card.prefix(38) { TransferLedger.shared.record(camera: camera, object: obj) }
        let after = TransferLedger.shared.lastTransfer(camera: camera)
        let unsent = card.dropFirst(38)
        let stillListed = unsent.filter { filter.matchesDate($0.captureDate, lastTransfer: after) }
        XCTAssertEqual(stillListed.count, 70,
                       "after a stopped run, 'Since last transfer' hides the \(70 - stillListed.count) photos it never sent")
    }

    /// While a run is going with "Since last transfer", the first photo saved moves "last
    /// transfer" to now, so every photo of the run (all shot earlier) drops out of `matching`:
    /// the grid empties under the progress pill and an open lightbox loses its photo.
    func testSinceLastTransferKeepsTheRunsOwnPhotosListedWhileItRuns() {
        let camera = "LibraryEdgeTests-\(UUID().uuidString)"
        let filter = PhotoFilter(ratings: [], kinds: [.jpeg], date: .sinceLastTransfer)
        let run = (0..<10).map { photo(UInt32($0 + 1), taken: Date().addingTimeInterval(-3600 + Double($0) * 60)) }
        TransferLedger.shared.record(camera: camera, object: run[0]) // the first one lands in Photos
        let last = TransferLedger.shared.lastTransfer(camera: camera)
        let listed = run.dropFirst().filter { filter.matchesDate($0.captureDate, lastTransfer: last) }
        XCTAssertEqual(listed.count, 9, "the photos still waiting in the run vanished from the grid")
    }

    // MARK: Choose dates (scenario 3)

    /// Choose dates where To ends up before From (pick To = 18 Dec, then move From to 20 Dec:
    /// the To picker's range starts at From, but nothing moves `to` along with it). The pill
    /// reads "Dec 20 – Dec 18" and no photo matches, not even ones on 18, 19 or 20 December.
    func testChooseDatesWithToBeforeFromStillMatchesTheDaysBetween() {
        let cal = calendar(Self.manila)
        let from = date(2026, 12, 20, 0, 0), to = date(2026, 12, 18, 15, 0)
        let filter = PhotoFilter(ratings: [], kinds: [.jpeg], date: .range(from: from, to: to))
        let days = [date(2026, 12, 18, 9), date(2026, 12, 19, 9), date(2026, 12, 20, 9)]
        let matched = days.filter { filter.matchesDate($0, lastTransfer: nil, now: date(2026, 12, 20, 18), calendar: cal) }
        XCTAssertEqual(matched.count, 3, "a reversed range matches nothing: 'No photos match these filters'")
    }

    func testChooseDatesSingleDayAndRangeEndingTodayMatchTheWholeDay() {
        let cal = calendar(Self.manila)
        let now = date(2026, 12, 20, 18)
        // Single day: From and To the same day, To at "now" time as the sheet sets it.
        let single = PhotoFilter(ratings: [], kinds: [], date: .range(from: date(2026, 12, 19, 0), to: date(2026, 12, 19, 17, 53)))
        XCTAssertTrue(single.matchesDate(date(2026, 12, 19, 0, 1), lastTransfer: nil, now: now, calendar: cal))
        XCTAssertTrue(single.matchesDate(date(2026, 12, 19, 23, 59), lastTransfer: nil, now: now, calendar: cal),
                      "a photo late on the chosen day, after the time the sheet was opened")
        XCTAssertFalse(single.matchesDate(date(2026, 12, 20, 0, 1), lastTransfer: nil, now: now, calendar: cal))
        XCTAssertFalse(single.matchesDate(date(2026, 12, 18, 23, 59), lastTransfer: nil, now: now, calendar: cal))
        // A range ending today includes photos taken after the sheet was applied.
        let toToday = PhotoFilter(ratings: [], kinds: [], date: .range(from: date(2026, 12, 18, 0), to: date(2026, 12, 20, 9)))
        XCTAssertTrue(toToday.matchesDate(date(2026, 12, 20, 17), lastTransfer: nil, now: now, calendar: cal))
        XCTAssertEqual(toToday.earliestDate(lastTransfer: nil, now: now, calendar: cal), date(2026, 12, 18, 0))
    }

    func testTodayAndLastSevenDaysBoundaries() {
        let cal = calendar(Self.manila)
        let now = date(2026, 12, 20, 0, 30) // just after midnight
        let today = PhotoFilter(ratings: [], kinds: [], date: .today)
        XCTAssertTrue(today.matchesDate(date(2026, 12, 20, 0, 5), lastTransfer: nil, now: now, calendar: cal))
        XCTAssertFalse(today.matchesDate(date(2026, 12, 19, 23, 55), lastTransfer: nil, now: now, calendar: cal))
        XCTAssertFalse(today.matchesDate(nil, lastTransfer: nil, now: now, calendar: cal), "undated files only show under Any date")
        let week = PhotoFilter(ratings: [], kinds: [], date: .last7Days)
        XCTAssertTrue(week.matchesDate(date(2026, 12, 14, 0, 0), lastTransfer: nil, now: now, calendar: cal))
        XCTAssertFalse(week.matchesDate(date(2026, 12, 13, 23, 59), lastTransfer: nil, now: now, calendar: cal))
        // The scan stops at the same bound the filter uses.
        XCTAssertEqual(week.earliestDate(lastTransfer: nil, now: now, calendar: cal), date(2026, 12, 14, 0, 0))
    }

    // MARK: Ratings and kinds (scenario 3)

    func testRatingCombinationsIncludingUnrated() {
        var f = PhotoFilter(ratings: [0, 5], kinds: [], date: .any)
        XCTAssertEqual(f.matchesRating(0), true)
        XCTAssertEqual(f.matchesRating(5), true)
        XCTAssertEqual(f.matchesRating(3), false)
        XCTAssertNil(f.matchesRating(nil), "unknown rating: undecided, so the photo waits")
        XCTAssertEqual(f.ratingSummary, "Unrated, 5")
        f.ratings = [3, 4, 5]
        XCTAssertEqual(f.ratingSummary, "3 and up")
        f.ratings = [0, 4, 5]
        XCTAssertEqual(f.ratingSummary, "Unrated, 4, 5")
        f.ratings = []
        XCTAssertEqual(f.matchesRating(nil), true)
    }

    func testKindsRawHeifVideo() {
        XCTAssertEqual(FileKind(filename: "DSCF0001.RAF", format: 0xB103), .raw)
        XCTAssertEqual(FileKind(filename: "DSCF0001.HIF", format: 0x3000), .heif)
        XCTAssertEqual(FileKind(filename: "DSCF0001.MOV", format: 0x300D), .video)
        XCTAssertEqual(FileKind(filename: "DSCF0001.MP4", format: 0x3000), .video)
        XCTAssertEqual(FileKind(filename: "", format: 0xB982), .video)
        let rawOnly = PhotoFilter(ratings: [], kinds: [.raw], date: .any)
        XCTAssertTrue(rawOnly.matchesKind(.raw))
        XCTAssertFalse(rawOnly.matchesKind(.jpeg))
        let all = PhotoFilter(ratings: [], kinds: [], date: .any)
        XCTAssertTrue(all.matchesKind(.other), "'All files' includes kinds that have no chip")
        XCTAssertEqual(PhotoFilter(ratings: [], kinds: [.jpeg, .raw], date: .any).kindSummary, "JPEG + RAW")
    }

    /// HEIF and video headers aren't read, so a rating filter never asks the camera about them
    /// for a header, and they count as unrated (documented limitation, not a hang).
    func testHeaderPolicyForHeifAndVideo() {
        let heif = photo(1, taken: Date(), ext: "HIF", format: 0x3000)
        let video = photo(2, taken: Date(), ext: "MOV", format: 0x300D)
        let raw = photo(3, taken: Date(), ext: "RAF", format: 0xB103)
        XCTAssertNil(HeaderPolicy.headerLength(heif))
        XCTAssertNil(HeaderPolicy.headerLength(video))
        XCTAssertEqual(HeaderPolicy.headerLength(raw), 160)
        let policy = HeaderPolicy(filter: PhotoFilter(ratings: [5], kinds: [], date: .any), lastTransfer: nil, camera: "x")
        XCTAssertTrue(policy.needsRating(heif, rating: nil), "the rating filter has to resolve HEIF somehow")
        XCTAssertFalse(policy.needsRating(heif, rating: 0))
        // Kind filtered out: no rating needed, no header read.
        let jpegOnly = HeaderPolicy(filter: PhotoFilter(ratings: [5], kinds: [.jpeg], date: .any), lastTransfer: nil, camera: "x")
        XCTAssertFalse(jpegOnly.needsRating(raw, rating: nil))
    }

    // MARK: Selection (scenario 5)

    private func item(_ obj: CameraObject, transferred: Bool = false) -> CameraItem {
        var i = CameraItem(object: obj)
        i.alreadyTransferred = transferred
        return i
    }

    func testSelectAllSkipsPhotosAlreadyOnThisIPhoneUnlessAllAre() {
        let t = Date()
        let items = [item(photo(1, taken: t), transferred: true), item(photo(2, taken: t)), item(photo(3, taken: t), transferred: true)]
        XCTAssertEqual(CameraLibrary.selectable(items).map(\.id), [2])
        let allSent = items.map { var i = $0; i.alreadyTransferred = true; return i }
        XCTAssertEqual(CameraLibrary.selectable(allSent).map(\.id), [1, 2, 3])
        XCTAssertTrue(CameraLibrary.selectable([]).isEmpty)
    }

    // MARK: Days (scenario 6)

    /// 00:30 on 20 December in Manila is 16:30 on the 19th in UTC, which is what the X-M5 lists.
    /// The photo belongs under the owner's 20 December, not the 19th.
    func testDayGroupsUseTheOwnersDayNotUTC() {
        PTPDate.reportsUTC = true
        let afterMidnight = photo(2, taken: date(2026, 12, 20, 0, 30))
        let beforeMidnight = photo(1, taken: date(2026, 12, 19, 23, 30))
        XCTAssertEqual(afterMidnight.dateString, "20261219T163000")
        let groups = CameraLibrary.groupByDay([item(afterMidnight), item(beforeMidnight)], calendar: calendar(Self.manila))
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups.first?.day, date(2026, 12, 20, 0, 0))
        XCTAssertEqual(groups.first?.items.map(\.id), [2])
        XCTAssertEqual(groups.last?.day, date(2026, 12, 19, 0, 0))
    }

    /// Out-of-order lists (two days interleaved) still give one header per day, newest first,
    /// and undated files go last under their own header.
    func testDayGroupsMergeInterleavedDaysAndPutUndatedLast() {
        let d19 = photo(1, taken: date(2026, 12, 19, 10)), d20 = photo(2, taken: date(2026, 12, 20, 10))
        let d19b = photo(3, taken: date(2026, 12, 19, 11))
        let undated = CameraObject(handle: 4, format: 0x3801, size: 1, filename: "DSCF9999.JPG", dateString: "")
        let groups = CameraLibrary.groupByDay([item(d19), item(d20), item(undated), item(d19b)], calendar: calendar(Self.manila))
        XCTAssertEqual(groups.map { $0.items.map(\.id) }, [[2], [1, 3], [4]])
        XCTAssertNil(groups.last?.day)
    }

    /// `PTPDate.reportsUTC` is process-wide and flips with each session's mode. The same saved
    /// photo then moves by the owner's UTC offset: a remembered X-M5 photo shot at 00:30 on
    /// 20 December files under the 19th (and drops out of "Today") while the flag says local.
    func testTheSamePhotoMovesDayWhenTheDateModeFlips() {
        let obj = photo(1, taken: date(2026, 12, 20, 0, 30))
        let cal = calendar(Self.manila)
        PTPDate.reportsUTC = true
        let asUTC = obj.captureDate.map { cal.startOfDay(for: $0) }
        PTPDate.reportsUTC = false
        defer { PTPDate.reportsUTC = true }
        let asLocal = obj.captureDate.map { cal.startOfDay(for: $0) }
        // Documents the coupling: the answer depends on global state, not on the photo.
        XCTAssertNotNil(asUTC)
        if TimeZone.current.secondsFromGMT() != 0 {
            XCTAssertNotEqual(asUTC, asLocal, "the same photo files under a different day depending on the last session's mode")
        }
    }

    // MARK: Remembered card spot check (scenarios 1 and 2)

    private func card(_ names: [String], start: UInt32 = 1, newestFirst: Bool = true) -> [UInt32: CameraObject] {
        var out: [UInt32: CameraObject] = [:]
        let t0 = date(2026, 12, 17, 9)
        for (i, n) in names.enumerated() {
            let h = start + UInt32(i)
            let taken = newestFirst ? t0.addingTimeInterval(Double(names.count - i) * 60) : t0.addingTimeInterval(Double(i) * 60)
            out[h] = CameraObject(handle: h, format: 0x3801, size: 6_000_000, filename: n, dateString: ptp(taken))
        }
        return out
    }

    private func names(_ range: ClosedRange<Int>) -> [String] { range.map { String(format: "DSCF%04d.JPG", $0) } }

    /// Index-numbered handles, newest first (X App gallery): a new photo shifts every handle by
    /// one, and the first spot check catches it.
    func testSpotCheckCatchesANewPhotoAtTheFront() async throws {
        let before = card(names(1000...1119).reversed())
        let after = card(names(1000...1120).reversed())
        let ok = try await CameraLibrary.rememberedStillMatches(before, handles: Array(1...121)) { after[$0] }
        XCTAssertFalse(ok)
    }

    /// Oldest first: deleting a photo renumbers everything after it, and the far end catches it.
    func testSpotCheckCatchesADeletionInTheMiddleOldestFirst() async throws {
        let before = card(names(1000...1119), newestFirst: false)
        var afterNames = names(1000...1119); afterNames.remove(at: 50)
        let after = card(afterNames, newestFirst: false)
        let present = Array(UInt32(1)...UInt32(119))
        let ok = try await CameraLibrary.rememberedStillMatches(before.filter { present.contains($0.key) }, handles: present) { after[$0] }
        XCTAssertFalse(ok)
    }

    /// A card swapped for another card with the same count and the same file names (a second
    /// card from the same body numbers its files on): different dates, caught.
    func testSpotCheckCatchesASwappedCardWithTheSameNames() async throws {
        let before = card(names(1000...1119))
        let other = Dictionary(uniqueKeysWithValues: before.map { h, o in
            (h, CameraObject(handle: h, format: o.format, size: o.size, filename: o.filename, dateString: "20251101T100000"))
        })
        let ok = try await CameraLibrary.rememberedStillMatches(before, handles: Array(1...120)) { other[$0] }
        XCTAssertFalse(ok)
    }

    /// Delete one photo in the middle, shoot one new one, on a camera that gives the new photo
    /// the freed handle (handles that aren't index numbers): same count, same handles, both ends
    /// unchanged. Five samples out of 120 miss it, so the remembered list is trusted and handle
    /// 50 shows the deleted photo's name and thumbnail until the card is read again.
    /// By code reading: whether the X-M5 reuses handles like this is unknown; vcam renumbers.
    ///
    /// Checking every handle would describe the whole card on every connection, so the spot
    /// check stays a sample. What keeps this harmless is the check right before each read: the
    /// transfer and the full-screen preview describe the handle and compare it with the photo
    /// asked for (`isSameFile`), so the new photo is never sent or filed under the old name.
    func testSpotCheckMissesAHandleReusedInTheMiddleButTheReadCheckCatchesIt() async throws {
        let before = card(names(1000...1119))
        var after = before
        let h: UInt32 = 50
        after[h] = CameraObject(handle: h, format: 0x3801, size: 6_100_000, filename: "DSCF1120.JPG", dateString: ptp(Date()))
        let ok = try await CameraLibrary.rememberedStillMatches(before, handles: Array(1...120)) { after[$0] }
        XCTAssertTrue(ok, "the five-point sample can't see a handle reused in the middle")
        XCTAssertFalse(after[h]!.isSameFile(as: before[h]!), "the check before each read must see the photo changed")
    }

    // MARK: Transfer marks after the card changed (scenario 2)

    /// A run finishes, the link drops, the owner shoots one more photo (newest first, every handle
    /// moves up one) and the app reconnects by itself. The run's results are kept (only Back
    /// forgets them) and are keyed by handle, so each tick now sits on the next older photo, and
    /// that photo shows no selection circle: it can't be picked.
    func testRunMarksDoNotLandOnOtherPhotosAfterTheCardChanges() {
        let t0 = date(2026, 12, 19, 9)
        let sent = (1...5).map { CameraItem(object: photo(UInt32($0), name: "DSCF\(1200 - $0).JPG", taken: t0.addingTimeInterval(Double(-$0) * 60))) }
        let entries = sent.map { TransferQueue.Entry(item: $0, state: .done) }
        let states = TransferQueue.cellStates(entries, running: false)
        // After reconnecting: handle 1 is the new photo, handle 2 the photo that was handle 1, ...
        let newPhoto = photo(1, name: "DSCF1200.JPG", taken: Date())
        XCTAssertFalse(newPhoto.isSameFile(as: sent[0].object))
        XCTAssertNil(states[newPhoto.stableKey], "the new, never-sent photo shows a tick and has no selection circle")
        XCTAssertEqual(states[sent[0].object.stableKey], .done, "the photo that was sent keeps its tick, wherever it's listed now")
    }
}
