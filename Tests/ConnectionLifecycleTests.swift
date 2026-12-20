import XCTest
@testable import Downlink

/// The connection manager's alternate paths that don't need a camera: giving up, pairing
/// that fails, Settings changes and Disconnect while something waits for the camera.
///
/// "No camera" is an address nothing listens on (127.0.0.1:9), which the app dials directly
/// like a camera simulator, so every attempt fails at once and the loop gives up after its
/// six attempts (about half a minute).
@MainActor
final class ConnectionLifecycleTests: XCTestCase {
    private static let keys = ["downlink.cameraIP", "downlink.method", "downlink.savedCamera.v1", "downlink.wifiJoinPending"]
    private var savedDefaults: [String: Any] = [:]
    private var managers: [ConnectionManager] = []

    private static let noCamera = "127.0.0.1:9"

    override func setUp() async throws {
        for key in Self.keys {
            if let v = UserDefaults.standard.object(forKey: key) { savedDefaults[key] = v }
        }
    }

    override func tearDown() async throws {
        for m in managers { m.disconnect() }
        managers.removeAll()
        for key in Self.keys {
            if let v = savedDefaults[key] { UserDefaults.standard.set(v, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
    }

    // MARK: Pairing

    /// No paired camera, and something starts the connection (Try again on a failed pairing,
    /// a transfer or scan asking for the camera, coming back to the app): the pairing card has
    /// to show. The loop sets `.needsPairing`, then overwrites it with `.idle` on its way out,
    /// so the stage shows a Connect button that only does the same again.
    func testConnectingWithNoPairedCameraShowsThePairingCard() async throws {
        let c = makeManager(address: ConnectionManager.defaultCameraIP, method: "bluetooth", forgetCamera: true)
        XCTAssertEqual(c.phase, .needsPairing, "premise: a fresh install shows the pairing card")

        c.connect()
        // `.needsPairing` doesn't count as connecting, so give the loop a moment to run and end.
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertFalse(c.isConnecting)
        XCTAssertEqual(c.phase, .needsPairing, "no paired camera, but the stage shows Connect instead of the pairing card")
    }

    /// Pairing fails (here: no Bluetooth LE on the simulator; on a phone: not confirmed in
    /// time, camera not in pairing mode). The stage shows the reason and Try again. Try again
    /// should bring back the pairing card with its Pair button; it leaves a Connect button.
    func testTryAgainAfterAFailedPairingShowsThePairingCardAgain() async throws {
        let c = makeManager(address: ConnectionManager.defaultCameraIP, method: "bluetooth", forgetCamera: true)
        XCTAssertEqual(c.phase, .needsPairing)
        c.pair()
        try await waitUntil(30, "pairing to fail") { c.phase.isFailed }

        c.connect() // Try again
        try await waitUntil(10, "Try again to finish") { !c.isConnecting }
        XCTAssertEqual(c.phase, .needsPairing, "after a failed pairing, Try again leaves Connect instead of the Pair card")
    }

    // MARK: Giving up

    /// Something waits for the camera (a transfer's next photo, here a bare `withSession`)
    /// while the loop it started gives up. Nothing will bring a session any more: the wait
    /// should end. It polls forever, and the transfer pill keeps saying "Reconnecting".
    func testGivingUpEndsAWaitForTheCamera() async throws {
        let c = makeManager(address: Self.noCamera)
        let work = Task { try await c.withSession { _ in 1 } }
        try await waitUntil(120, "the loop to give up") { c.phase.isFailed }
        let ended = await finishes(work, within: 5)
        XCTAssertTrue(ended, "the app gave up, but a camera call waiting for the connection is still waiting")
    }

    /// The give-up message is two sentences glued together without a full stop when the
    /// error comes from the camera library: "…couldn't reach the camera If it keeps happening…".
    func testGiveUpMessageReadsAsSentences() async throws {
        let c = makeManager(address: Self.noCamera)
        c.connect()
        try await waitUntil(120, "the loop to give up") { c.phase.isFailed }
        guard case .failed(let why) = c.phase else { return }
        XCTAssertNil(why.range(of: "[a-z] If it keeps happening", options: .regularExpression),
                     "give-up message runs two sentences together: \(why)")
    }

    /// After giving up (camera was off), coming back to the app is when the camera may well be
    /// on: the app should look for it again. `appDidBecomeActive` returns early on `.failed`,
    /// so the app sits on Try again.
    func testComingBackToTheAppAfterGivingUpLooksForTheCameraAgain() async throws {
        let c = makeManager(address: Self.noCamera)
        c.connect()
        try await waitUntil(120, "the loop to give up") { c.phase.isFailed }
        c.appDidBecomeActive()
        XCTAssertTrue(c.isConnecting, "back in the app after giving up, but it doesn't look for the camera again")
    }

    // MARK: Settings and Disconnect while something waits

    /// While the app is reconnecting and a transfer waits for the camera, you switch the
    /// connection method in Settings. `method`'s didSet disconnects (not by you, so nothing
    /// says to stop) and the loop is gone: the waiting transfer should either end or the app
    /// should carry on connecting. Neither happens; the transfer waits forever.
    func testSwitchingConnectionMethodWhileReconnectingLeavesNothingWaitingForever() async throws {
        let c = makeManager(address: Self.noCamera)
        let work = Task { try await c.withSession { _ in 1 } }
        try await waitUntil(10, "the connection to start") { c.isConnecting }
        c.method = .cameraWiFiMenu
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let stillConnecting = c.isConnecting
        let ended = await finishes(work, within: 4)
        XCTAssertTrue(ended || stillConnecting,
                      "after switching method the loop is gone, nothing says so, and a camera call waits forever")
    }

    /// Disconnect ends a wait for the camera at once (expected to pass).
    func testDisconnectEndsAWaitForTheCamera() async throws {
        let c = makeManager(address: Self.noCamera)
        let work = Task { try await c.withSession { _ in 1 } }
        try await waitUntil(10, "the connection to start") { c.isConnecting }
        c.disconnectByUser()
        let ended = await finishes(work, within: 3)
        XCTAssertTrue(ended, "a camera call kept waiting after Disconnect")
        XCTAssertFalse(c.isConnecting)
        XCTAssertEqual(c.phase, .idle)
    }

    /// Cancel then Connect straight away: the new attempt runs, the cancelled one can't clear it.
    func testCancelThenConnectAtOnceKeepsConnecting() async throws {
        let c = makeManager(address: Self.noCamera)
        c.connect()
        try await waitUntil(10, "the connection to start") { c.isConnecting }
        c.disconnectByUser()
        c.connect()
        try await Task.sleep(nanoseconds: 3_000_000_000)
        XCTAssertTrue(c.isConnecting, "Connect right after Cancel stopped connecting by itself")
        XCTAssertFalse(c.stayDisconnected)
    }

    /// Camera addresses with and without a port (expected to pass).
    func testCameraAddressParsing() {
        XCTAssertTrue(ConnectionManager.endpoint("192.168.0.1") == ("192.168.0.1", 55740))
        XCTAssertTrue(ConnectionManager.endpoint("127.0.0.1:58740") == ("127.0.0.1", 58740))
        // Half-typed addresses fall back to the whole text on the default port.
        XCTAssertTrue(ConnectionManager.endpoint("127.0.0.1:") == ("127.0.0.1:", 55740))
        XCTAssertTrue(ConnectionManager.endpoint(":58740") == (":58740", 55740))
        XCTAssertTrue(ConnectionManager.endpoint("127.0.0.1:99999") == ("127.0.0.1:99999", 55740))
    }

    // MARK: Helpers

    private func makeManager(address: String, method: String = "bluetooth", forgetCamera: Bool = false) -> ConnectionManager {
        UserDefaults.standard.set(address, forKey: "downlink.cameraIP")
        UserDefaults.standard.set(method, forKey: "downlink.method")
        if forgetCamera { SavedCameraStore.forget() }
        let c = ConnectionManager()
        managers.append(c)
        return c
    }

    private func waitUntil(_ timeout: TimeInterval, _ what: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("timed out waiting for \(what)")
                throw CancellationError()
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Whether `task` ends within `seconds`. If it doesn't, it is cancelled so the test can end.
    private func finishes<T>(_ task: Task<T, Error>, within seconds: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        let done = Flag()
        Task { _ = try? await task.value; done.set() }
        while Date() < deadline {
            if done.value { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        task.cancel()
        return done.value
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    var value: Bool { lock.lock(); defer { lock.unlock() }; return on }
    func set() { lock.lock(); on = true; lock.unlock() }
}

private extension ConnectionManager.Phase {
    var isFailed: Bool { if case .failed = self { return true } else { return false } }
}
