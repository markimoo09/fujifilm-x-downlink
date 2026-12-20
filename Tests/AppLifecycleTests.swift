import XCTest
@testable import Downlink

/// What happens around leaving the app, stopping a transfer or forgetting the camera, checked
/// without a camera: the transfer history and the "Since last transfer" filter built on it, and
/// connecting with no paired camera.
final class AppLifecycleTests: XCTestCase {
    /// A camera name of its own, so these tests don't touch the history of a real camera.
    private let camera = "Lifecycle-Test-\(UUID().uuidString)"

    private func photo(_ number: Int, shotMinutesAgo minutes: Int) -> CameraObject {
        // The camera lists dates in UTC over the X App connection.
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss"
        let date = f.string(from: Date().addingTimeInterval(TimeInterval(-60 * minutes)))
        return CameraObject(handle: UInt32(number), format: 0x3801, size: 6_000_000,
                            filename: String(format: "DSCF%04d.JPG", number), dateString: date)
    }

    /// The 13 December run: a batch shot over the last hours, sent oldest first, stopped after
    /// the first few. "Since last transfer" has to keep showing the rest of the batch: none of it
    /// has been on this iPhone. It hides all of it, because each saved photo moves "last transfer"
    /// to the moment it was saved, and every unsent photo was shot before that.
    func testSinceLastTransferStillShowsTheRestOfAStoppedBatch() {
        PTPDate.reportsUTC = true
        // 10 photos shot 100…10 minutes ago, oldest first as the transfer sends them.
        let batch = (0..<10).map { photo(2000 + $0, shotMinutesAgo: 100 - 10 * $0) }
        // The run saves the first three, then you tap Stop (or the app is killed).
        for sent in batch.prefix(3) { TransferLedger.shared.record(camera: camera, object: sent) }

        var filter = PhotoFilter()
        filter.date = .sinceLastTransfer
        let last = TransferLedger.shared.lastTransfer(camera: camera)
        let shown = batch.dropFirst(3).filter {
            filter.matchesDate($0.captureDate, lastTransfer: last)
        }
        XCTAssertEqual(shown.count, 7, "Since last transfer hides \(7 - shown.count) of the 7 photos the stopped run never sent")

        // The scan also stops at this date, so it doesn't even list them.
        if let bound = filter.earliestDate(lastTransfer: last), let newestUnsent = batch.last?.captureDate {
            XCTAssertLessThanOrEqual(bound, newestUnsent, "the scan stops before reaching any of the unsent photos")
        }
    }

    /// The history itself does survive: what was saved stays recorded, so a relaunch after a
    /// kill marks those photos as on this iPhone and won't send them twice.
    func testWhatAStoppedRunSavedStaysRecorded() {
        let batch = (0..<5).map { photo(3000 + $0, shotMinutesAgo: 50 - 10 * $0) }
        for sent in batch.prefix(2) { TransferLedger.shared.record(camera: camera, object: sent) }
        XCTAssertTrue(batch.prefix(2).allSatisfy { TransferLedger.shared.contains(camera: camera, object: $0) })
        XCTAssertFalse(batch.dropFirst(2).contains { TransferLedger.shared.contains(camera: camera, object: $0) })
        // Listed again after a reconnect at the real size instead of the placeholder: still the same photo.
        let resized = CameraObject(handle: 99, format: 0x3801, size: 7_123_456, filename: batch[0].filename, dateString: batch[0].dateString)
        XCTAssertTrue(TransferLedger.shared.contains(camera: camera, object: resized))
    }

    // MARK: Forget this camera during a transfer

    /// A manager on a real camera address with no camera paired, as right after Settings →
    /// "Forget this camera".
    @MainActor
    private func managerWithNoPairedCamera() throws -> ConnectionManager {
        try XCTSkipIf(SavedCameraStore.load() != nil, "this simulator has a paired camera")
        let manager = ConnectionManager()
        manager.cameraIP = ConnectionManager.defaultCameraIP
        manager.method = .bluetooth
        return manager
    }

    /// Something asks to connect with no camera paired: after "Forget this camera" mid-transfer the
    /// transfer does, and so does the top bar's Reconnect. The app has to ask you to pair. The
    /// connect loop does set "needs pairing", then overwrites it with idle on its way out, so the
    /// pairing card never shows and Connect/Reconnect do nothing you can see.
    @MainActor
    func testConnectingWithNoPairedCameraAsksToPair() async throws {
        let manager = try managerWithNoPairedCamera()
        XCTAssertEqual(manager.phase, .needsPairing)
        manager.connect()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertEqual(manager.phase, .needsPairing, "connecting with no paired camera ends idle instead of asking to pair")
        XCTAssertFalse(manager.isConnecting)
    }

    /// The transfer's side of it: its next photo asks for the camera, which can't come back
    /// without pairing, so it has to give up (or be told to pair). It waits forever instead, with
    /// "Reconnecting" in the pill until you tap Stop.
    @MainActor
    func testATransferWithNoPairedCameraDoesNotWaitForever() async throws {
        let manager = try managerWithNoPairedCamera()
        let gaveUp = expectation(description: "the transfer's camera request gives up once no camera is paired, instead of waiting forever")
        let task = Task { @MainActor in
            do { _ = try await manager.withSession { _ in 0 } } catch {}
            gaveUp.fulfill()
        }
        await fulfillment(of: [gaveUp], timeout: 5)
        task.cancel()
    }
}
