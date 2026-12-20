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

}
