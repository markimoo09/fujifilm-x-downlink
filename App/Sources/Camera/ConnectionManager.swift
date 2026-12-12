import Foundation
import Observation
import UIKit

/// How the app reaches the camera.
enum ConnectionMethod: String, Codable, CaseIterable, Identifiable {
    /// Newer bodies (X-M5, X-T5, X-S20…): pair once over Bluetooth, which then wakes the camera's Wi-Fi.
    case bluetooth
    /// Older bodies: start "Wireless communication" from the camera's playback menu and join its Wi-Fi.
    case cameraWiFiMenu

    var id: String { rawValue }
    var label: String { self == .bluetooth ? "Bluetooth pairing (newer cameras)" : "Camera Wi-Fi menu (older cameras)" }
}

/// Owns the connection to the camera and keeps it alive.
///
/// The whole point of this app: when the link drops (which the official app does a lot on
/// the first connection), we notice, quietly reconnect, and let whatever was running resume.
@MainActor
@Observable
final class ConnectionManager {
    enum Phase: Equatable {
        case idle
        case needsPairing
        case pairing
        case wakingCamera
        case joinWiFi(ssid: String, password: String?)
        case connecting
        case connected
        case reconnecting(attempt: Int, reason: String)
        case failed(String)

        var isConnected: Bool { self == .connected }
    }

    private(set) var phase: Phase = .idle
    private(set) var session: CameraSession?
    private(set) var cameraName: String = ""
    /// What to do right now while pairing ("press OK on the camera"), or nil.
    private(set) var pairingStep: String?
    private(set) var savedCamera: SavedCamera?
    /// Bumped on every successful (re)connect so views can refresh.
    private(set) var connectionGeneration = 0

    var method: ConnectionMethod {
        didSet { UserDefaults.standard.set(method.rawValue, forKey: "darkslide.method"); disconnect() ; refreshIdlePhase() }
    }
    /// Advanced: lets you point the app at a camera simulator. Real cameras are always 192.168.0.1.
    var cameraIP: String {
        didSet { UserDefaults.standard.set(cameraIP, forKey: "darkslide.cameraIP") }
    }
    var fullSizeImages: Bool {
        didSet { UserDefaults.standard.set(fullSizeImages, forKey: "darkslide.fullSize") }
    }

    private let bluetooth = BluetoothLink()
    private var loop: Task<Void, Never>?
    private var keepAlive: Task<Void, Never>?
    private var lostSignal: CheckedContinuation<Void, Never>?
    /// Set when the camera's Wi-Fi is up but it won't talk: ask it over Bluetooth to
    /// start Wi-Fi again instead of retrying a camera that has stopped listening.
    private var rewakeWiFi = false
    /// Why the camera has to be paired again, shown on the pairing card.
    private(set) var repairNote: String?
    /// The previous session's goodbye, while it's still being said.
    private var closing: Task<Void, Never>?

    static let defaultCameraIP = "192.168.0.1"

    init() {
        let defaults = UserDefaults.standard
        method = ConnectionMethod(rawValue: defaults.string(forKey: "darkslide.method") ?? "") ?? .bluetooth
        cameraIP = defaults.string(forKey: "darkslide.cameraIP") ?? Self.defaultCameraIP
        fullSizeImages = defaults.object(forKey: "darkslide.fullSize") as? Bool ?? true
        savedCamera = SavedCameraStore.load()
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        Log.shared.info("App started (\(version) build \(build))")
        bluetooth.clientName = Self.clientName
        bluetooth.onPairingStep = { [weak self] step in self?.pairingStep = step }
        refreshIdlePhase()
        #if DEBUG
        if defaults.bool(forKey: "darkslide.demoJoinWiFi") {
            // Screenshot tour only: show the Wi-Fi step without a camera. Fake values.
            phase = .joinWiFi(ssid: "FUJIFILM-X-M5-DEMO", password: "demo-password")
        }
        #endif
    }

    static var clientName: String { "Darkslide" }

    private var isSimulatorTarget: Bool { cameraIP != Self.defaultCameraIP }

    private func refreshIdlePhase() {
        guard loop == nil else { return }
        phase = (method == .bluetooth && savedCamera == nil && !isSimulatorTarget) ? .needsPairing : .idle
    }

    // MARK: Pairing

    func pair() {
        guard phase != .pairing else { return }
        phase = .pairing
        Task {
            do {
                savedCamera = try await bluetooth.pair()
                repairNote = nil
                phase = .idle
                connect()
            } catch {
                Log.shared.error("Pairing failed: \(error.localizedDescription)")
                phase = .failed(error.localizedDescription)
            }
        }
    }

    func forgetCamera() {
        disconnect()
        bluetooth.disconnect()
        SavedCameraStore.forget()
        savedCamera = nil
        refreshIdlePhase()
    }

    // MARK: Connect / reconnect loop

    /// Starts (or restarts) the connect-and-stay-connected loop.
    func connect() {
        guard loop == nil else { return }
        loopID &+= 1
        let id = loopID
        loop = Task { await runLoop(id: id) }
    }

    func disconnect() {
        loop?.cancel()
        loop = nil
        keepAlive?.cancel()
        keepAlive = nil
        lostSignal?.resume(); lostSignal = nil
        if let s = session {
            session = nil
            CameraSession.requestCancel()
            Task { await s.close(graceful: true); CameraSession.clearCancel() }
        }
        phase = .idle
        refreshIdlePhase()
    }

    /// Called by anything that hit a connection error while using the session.
    /// Closes the dead session; the loop then reconnects on its own.
    func reportConnectionLost(_ error: Error) {
        guard let s = session else { return }
        Log.shared.error("Connection lost: \(error)")
        session = nil
        keepAlive?.cancel()
        keepAlive = nil
        Task { await s.close(graceful: false) }
        lostSignal?.resume(); lostSignal = nil
    }

    /// Suspends until there's a live session. Throws if the calling task is cancelled.
    func waitUntilConnected() async throws {
        while session == nil {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 300_000_000)
        }
    }

    /// Which loop is current; a cancelled loop that finishes late must not clear a newer one.
    @ObservationIgnored private var loopID = 0

    private func runLoop(id: Int) async {
        // The camera takes one client at a time: let a session that's still closing
        // (after the app went to the background) finish before opening a new one.
        await closing?.value
        var attempt = 0
        var everConnected = false
        while !Task.isCancelled {
            do {
                try await establish()
                attempt = 0
                everConnected = true
                // Wait here until something reports the link is gone.
                await withCheckedContinuation { lostSignal = $0 }
                if Task.isCancelled { break }
                phase = .reconnecting(attempt: 1, reason: "Connection dropped")
                Log.shared.info("Reconnecting…")
            } catch is CancellationError {
                break
            } catch BluetoothLink.BTError.needsRepair {
                Log.shared.info("Camera was paired the old way; asking to pair again")
                SavedCameraStore.forget()
                savedCamera = nil
                repairNote = BluetoothLink.BTError.needsRepair.localizedDescription
                phase = .needsPairing
                break
            } catch let e as BluetoothLink.BTError where e.isPermanent {
                // Retrying can't fix these; say what to do.
                Log.shared.error("Can't connect: \(e.localizedDescription)")
                phase = .failed(e.localizedDescription)
                break
            } catch {
                if Task.isCancelled { break }
                attempt += 1
                let reason = (error as? LocalizedError)?.errorDescription ?? "\(error)"
                Log.shared.error("Connect attempt \(attempt) failed: \(reason)")
                if error is CameraError, method == .bluetooth { rewakeWiFi = true }
                // Give up only if we never got in and it keeps failing; after a successful
                // connection we keep trying (the camera may just be asleep).
                if !everConnected && attempt >= 6 {
                    phase = .failed(reason + " If it keeps happening, turn the camera's Bluetooth off and on, then tap Try again.")
                    break
                }
                // Every third failure, start Bluetooth over completely: the in-app version
                // of turning the iPhone's Bluetooth off and on.
                if method == .bluetooth, attempt % 3 == 0 { bluetooth.reset(hard: true) }
                phase = .reconnecting(attempt: attempt, reason: reason)
                let delay = min(Double(attempt), 5.0)
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
        guard loopID == id else { return }
        loop = nil
        if case .failed = phase { return }
        if !Task.isCancelled { phase = .idle }
    }

    private func establish() async throws {
        guard !isSimulatorTarget else { return finish(try await openSession()) }

        switch method {
        case .bluetooth:
            guard let saved = savedCamera else { phase = .needsPairing; throw CancellationError() }
            // Already on the camera's Wi-Fi? Only the camera answering proves it: plenty of
            // home routers also hand out 192.168.0.x addresses.
            if !rewakeWiFi, CameraWiFi.isOnCameraNetwork(cameraIP: cameraIP),
               let s = try? await openSession() {
                return finish(s)
            }
            try Task.checkCancellation()
            phase = .wakingCamera
            let creds = try await bluetooth.wakeWiFi(for: saved)
            rewakeWiFi = false
            savedCamera = SavedCameraStore.load() ?? saved
            let joined = await CameraWiFi.tryAutoJoin(ssid: creds.ssid, password: creds.password)
            let waiting: Phase = joined ? .connecting : .joinWiFi(ssid: creds.ssid, password: creds.password)
            // The camera switches its Wi-Fi off again if nobody joins within a short while,
            // and joining by hand takes longer than that. Keep asking it to stay on.
            finish(try await openWhenCameraAnswers(showing: waiting, timeout: 300) { [weak self] in
                guard let self else { return }
                Log.shared.info("Still waiting; asking the camera to keep its Wi-Fi on")
                do { _ = try await self.bluetooth.wakeWiFi(for: saved) } catch {
                    Log.shared.info("Couldn't re-wake the camera's Wi-Fi: \(error.localizedDescription)")
                }
            })

        case .cameraWiFiMenu:
            finish(try await openWhenCameraAnswers(showing: .joinWiFi(ssid: "FUJIFILM-…", password: nil), timeout: 180))
        }
    }

    private func openSession() async throws -> CameraSession {
        Log.shared.info("Connecting to the camera…")
        let mode: CameraSession.Mode = method == .bluetooth ? .xapp : .legacyWiFi
        return try await CameraSession.open(ip: cameraIP, mode: mode, clientName: Self.clientName)
    }

    /// Keeps trying until the camera itself answers, showing `waiting` meanwhile (the
    /// network to join, when the iPhone can't join it automatically).
    private func openWhenCameraAnswers(showing waiting: Phase, timeout: TimeInterval,
                                       keepAwake: (() async -> Void)? = nil) async throws -> CameraSession {
        let start = Date()
        var lastWake = Date()
        var lastError: Error?
        while Date().timeIntervalSince(start) < timeout {
            try Task.checkCancellation()
            if let keepAwake, Date().timeIntervalSince(lastWake) > 30 {
                lastWake = Date()
                await keepAwake()
            }
            if CameraWiFi.isOnCameraNetwork(cameraIP: cameraIP) {
                do {
                    return try await openSession()
                } catch let e as CameraError where !e.isCancelled {
                    // Wrong network (a home router refuses) or the camera isn't ready yet.
                    lastError = e
                }
            }
            if phase != waiting { phase = waiting }
            try await Task.sleep(nanoseconds: 2_000_000_000)
        }
        if case .joinWiFi(let ssid, _) = waiting {
            throw BluetoothLink.BTError.timeout("waiting to join \(ssid)")
        }
        throw lastError ?? BluetoothLink.BTError.timeout("waiting for the camera's Wi-Fi")
    }

    private func finish(_ s: CameraSession) {
        session = s
        cameraName = s.cameraName.isEmpty ? (savedCamera?.name ?? "Camera") : s.cameraName
        connectionGeneration += 1
        phase = .connected
        Log.shared.info("Connected to \(cameraName)")
        startKeepAlive(s)
    }

    private func startKeepAlive(_ s: CameraSession) {
        keepAlive?.cancel()
        keepAlive = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard !Task.isCancelled, let self, self.session === s else { return }
                guard !s.isBusy else { continue }
                do {
                    try await s.poll()
                } catch let e as CameraError where e.isConnectionLost {
                    self.reportConnectionLost(e)
                    return
                } catch {
                    Log.shared.verbose("Keep-alive: \(error)")
                }
            }
        }
    }

    /// Runs a camera operation; if the link died, triggers a reconnect, waits, and retries.
    func withSession<T>(retries: Int = 2, _ body: (CameraSession) async throws -> T) async throws -> T {
        var tries = 0
        while true {
            try Task.checkCancellation()
            if session == nil {
                if loop == nil { connect() }
                try await waitUntilConnected()
            }
            guard let s = session else { continue }
            do {
                return try await body(s)
            } catch let e as CameraError where e.isConnectionLost && tries < retries {
                tries += 1
                reportConnectionLost(e)
            }
        }
    }

    // MARK: App lifecycle

    /// Leaving the app: say goodbye to the camera properly. A camera left with a session
    /// that was never closed can refuse new ones until its Bluetooth or power is cycled.
    ///
    /// Only a live session is closed. Bluetooth and any setup in progress are left alone,
    /// because joining the camera's Wi-Fi by hand means leaving for the Settings app, and
    /// the camera may switch its Wi-Fi off if Bluetooth goes. Skipped while a transfer
    /// runs, so it can keep going for as long as iOS allows.
    func appDidEnterBackground(transferRunning: Bool) {
        guard !transferRunning, phase == .connected, session != nil else { return }
        Log.shared.info("App in background: closing the camera session")
        let app = UIApplication.shared
        var task = UIBackgroundTaskIdentifier.invalid
        task = app.beginBackgroundTask(withName: "Close camera session") {
            app.endBackgroundTask(task); task = .invalid
        }
        let closing = session
        session = nil
        disconnect()
        self.closing = Task {
            if let closing {
                CameraSession.requestCancel()
                await closing.close(graceful: true)
                CameraSession.clearCancel()
            }
            if task != .invalid { app.endBackgroundTask(task) }
            self.closing = nil
        }
    }

    func appDidBecomeActive() {
        if UserDefaults.standard.bool(forKey: "darkslide.demoJoinWiFi") { return }
        if session == nil, loop == nil, phase != .needsPairing, phase != .pairing {
            if case .failed = phase { return }
            connect()
        }
    }
}
