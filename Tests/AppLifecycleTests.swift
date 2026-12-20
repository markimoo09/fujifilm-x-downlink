import XCTest
@testable import Downlink

/// What happens around leaving the app or forgetting the camera, checked without a camera.
/// (The transfer-history tests from the same report live on the transfer fix branch.)
final class AppLifecycleTests: XCTestCase {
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
