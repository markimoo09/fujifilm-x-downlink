import XCTest
@testable import Downlink

/// The transfer lifecycle at the model level: what the ledger, the date filter and the
/// grid marks make of a run that was stopped, failed or carried on.
final class TransferLifecycleTests: XCTestCase {
    /// A camera name of its own, so these tests never touch a real camera's ledger entries.
    private var camera = ""

    override func setUp() {
        camera = "Lifecycle test camera \(UUID().uuidString)"
    }

    /// A JPEG captured `hoursAgo` hours before `now`, dated the way the X-M5 lists it (UTC).
    private func photo(_ number: Int, hoursAgo: Double, now: Date = Date()) -> CameraObject {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss"
        let taken = now.addingTimeInterval(-hoursAgo * 3600)
        return CameraObject(handle: UInt32(number), format: 0x3801, size: 6_500_000,
                            filename: String(format: "DSCF%04d.JPG", number), dateString: f.string(from: taken))
    }

    private var sinceLastTransfer: PhotoFilter {
        var filter = PhotoFilter()
        filter.date = .sinceLastTransfer
        return filter
    }

    /// Which of `photos` the "Since last transfer" filter shows right now (the same test
    /// `CameraLibrary.matching` applies, with the ledger's date for this camera).
    private func shownSinceLastTransfer(_ photos: [CameraObject]) -> [String] {
        let last = TransferLedger.shared.lastTransfer(camera: camera)
        return photos.filter { sinceLastTransfer.matchesDate($0.captureDate, lastTransfer: last) }.map(\.filename)
    }

    /// The 13 December run under "Since last transfer": ten photos shot over the last few
    /// hours, picked and sent oldest first, stopped after the third. The seven it never sent
    /// have to stay on screen under that filter, both while the run goes and after it stops,
    /// or the owner can't find them to carry on.
    ///
    /// Today every photo saved stamps "last transfer" with the current time, so as soon as the
    /// first one lands every photo shot before that moment (all ten) drops out of the grid
    /// and out of the Transfer count, and the stopped run's leftovers can't be found with
    /// this filter at all.
    func testSinceLastTransferStillShowsThePhotosAStoppedRunNeverSent() {
        let card = (1...10).map { photo($0, hoursAgo: Double(11 - $0)) } // oldest first, the last one 1 h ago
        XCTAssertEqual(shownSinceLastTransfer(card).count, 10, "never transferred: everything counts as new")

        // The run saves the oldest three, then is stopped.
        for sent in card.prefix(3) { TransferLedger.shared.record(camera: camera, object: sent) }

        let unsent = card.dropFirst(3).map(\.filename)
        XCTAssertEqual(shownSinceLastTransfer(card), unsent,
                       "the photos the stopped run never sent vanished from Since last transfer")
    }

    /// Mid-run, after the very first photo is saved, the rest of the batch must still show,
    /// or the grid empties under the progress pill ("No photos match these filters").
    func testSinceLastTransferKeepsTheRestOfTheBatchOnScreenWhileTheRunGoes() {
        let card = (1...5).map { photo($0, hoursAgo: Double(6 - $0)) }
        TransferLedger.shared.record(camera: camera, object: card[0])
        XCTAssertEqual(shownSinceLastTransfer(card).count, 4,
                       "one saved photo hid every other photo in the run from Since last transfer")
    }

    /// What does work today: after a run that sent everything, Since last transfer shows
    /// nothing old, and a photo taken afterwards shows.
    func testSinceLastTransferAfterACompleteRunShowsOnlyNewerShots() {
        let card = (1...4).map { photo($0, hoursAgo: Double(5 - $0)) }
        for sent in card { TransferLedger.shared.record(camera: camera, object: sent) }
        XCTAssertEqual(shownSinceLastTransfer(card), [])
        let later = photo(9, hoursAgo: -1) // shot an hour from now
        XCTAssertEqual(shownSinceLastTransfer([later]), [later.filename])
    }

    /// A photo saved once is remembered under its name and date, whatever handle or size the
    /// camera gives it next time, so the grid can mark it "on this iPhone" after a reconnect.
    func testTheLedgerRemembersASavedPhotoAcrossHandlesAndSizes() {
        let saved = photo(7, hoursAgo: 2)
        TransferLedger.shared.record(camera: camera, object: saved)
        let relisted = CameraObject(handle: 99, format: saved.format, size: 123,
                                    filename: saved.filename, dateString: saved.dateString)
        XCTAssertTrue(TransferLedger.shared.contains(camera: camera, object: relisted))
        XCTAssertFalse(TransferLedger.shared.contains(camera: camera + " other", object: relisted))
    }

    /// Select all picks only what isn't on this iPhone yet; with nothing new left it picks
    /// everything again (a deliberate re-send, which does make duplicates in Photos).
    @MainActor func testSelectAllSkipsPhotosAlreadyOnThisIPhone() {
        var items = (1...4).map { CameraItem(object: photo($0, hoursAgo: Double($0))) }
        items[0].alreadyTransferred = true
        items[2].alreadyTransferred = true
        XCTAssertEqual(CameraLibrary.selectable(items).map(\.id), [2, 4])
        for i in items.indices { items[i].alreadyTransferred = true }
        XCTAssertEqual(CameraLibrary.selectable(items).count, 4)
    }

    /// A run stopped while a photo was mid-download leaves that photo pickable (it's back to
    /// waiting), keeps the ticks of what was sent and the marks of what failed.
    func testAStoppedRunWithAFailureShowsTicksFailuresAndCirclesForTheRest() {
        func entry(_ n: Int, _ state: TransferQueue.ItemState) -> TransferQueue.Entry {
            TransferQueue.Entry(item: CameraItem(object: photo(n, hoursAgo: Double(10 - n))), state: state)
        }
        let entries = [entry(1, .done), entry(2, .failed("Download: camera refused the request")),
                       entry(3, .done), entry(4, .waiting) /* the one in flight when Stop was tapped */,
                       entry(5, .waiting)]
        let states = TransferQueue.cellStates(entries, running: false)
        XCTAssertEqual(states[entries[0].id], .done)
        XCTAssertEqual(states[entries[1].id], .failed("Download: camera refused the request"))
        XCTAssertEqual(states[entries[2].id], .done)
        XCTAssertNil(states[entries[3].id], "the photo in flight at Stop must get its circle back")
        XCTAssertNil(states[entries[4].id])
    }

    /// The camera turned off (or out of range) mid-download: libpict reports the socket closed
    /// by the camera as PTP_CLOSED, -11 (libpict.h). That's a lost link, to be waited out and
    /// retried, not a failure of the photo. The check says -10 (PTP_COMMAND_IGNORED), so the
    /// first error after the camera goes away is taken as a plain failure: the transfer spends
    /// one of its three tries on it ("DSCF1096.JPG: Download: error -11 — retrying"), and a
    /// thumbnail or scan read gives the photo up instead of reconnecting.
    func testTheCameraClosingTheConnectionCountsAsALostLink() {
        XCTAssertTrue(CameraError(code: -11, action: "Download").isConnectionLost,
                      "PTP_CLOSED (-11) isn't treated as a lost connection")
        XCTAssertTrue(CameraError(code: -5, action: "Download").isConnectionLost)
        XCTAssertFalse(CameraError(code: -9, action: "Download").isConnectionLost)
    }
}
