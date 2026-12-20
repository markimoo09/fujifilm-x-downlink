import CoreBluetooth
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
    /// You disconnected on purpose: the app doesn't reconnect by itself until you tap Connect.
    private(set) var stayDisconnected = false

    /// A connection is on its way, for the loader. The phase alone can't say so: with the iPhone
    /// already on the camera's Wi-Fi the session opens straight from `.idle`, and Try again
    /// starts from `.failed`. The loop running without a session covers both.
    var isConnecting: Bool {
        switch phase {
        case .wakingCamera, .connecting, .reconnecting, .joinWiFi: return true
        case .connected, .needsPairing, .pairing: return false
        case .idle, .failed: return loop != nil && session == nil
        }
    }

    var method: ConnectionMethod {
        didSet {
            UserDefaults.standard.set(method.rawValue, forKey: "downlink.method")
            if method != oldValue { Log.shared.info("Connection method changed in Settings; disconnecting") }
            disconnect()
            refreshIdlePhase()
        }
    }
    /// Advanced: lets you point the app at a camera simulator. Real cameras are always 192.168.0.1.
    var cameraIP: String {
        didSet { UserDefaults.standard.set(cameraIP, forKey: "downlink.cameraIP") }
    }
    var fullSizeImages: Bool {
        didSet { UserDefaults.standard.set(fullSizeImages, forKey: "downlink.fullSize") }
    }

    private let bluetooth = BluetoothLink()
    private var loop: Task<Void, Never>?
    private var keepAlive: Task<Void, Never>?
    private var lostSignal: CheckedContinuation<Void, Never>?
    /// Set when a wait for the camera was given up, or its Wi-Fi was up but it wouldn't talk:
    /// the next wake asks for its Wi-Fi again instead of trusting the last report.
    @ObservationIgnored private var rewake: Rewake?
    private enum Rewake {
        /// Over the Bluetooth link we have (if it's gone, the wake makes a new one).
        case sameLink
        /// Over a fresh link, as Stop and Connect would after a drop.
        case freshLink
    }
    /// What the camera said over Bluetooth while we wait for it on Wi-Fi.
    @ObservationIgnored private var heardWhileWaiting = WiFiWait.Heard()
    /// Waits in a row that ran out while the iPhone was expected to join by itself.
    @ObservationIgnored private var missedAnswers = 0
    /// When the current wake began; the log times each stage from here.
    @ObservationIgnored private var wakeStarted = Date()
    /// Why the camera has to be paired again, shown on the pairing card.
    private(set) var repairNote: String?
    /// The previous session's goodbye, while it's still being said.
    private var closing: Task<Void, Never>?
    /// The last loop that was stopped. It may still be finishing an open (libfuji can't be
    /// interrupted mid-call) or closing a session that landed late; the next loop waits for it,
    /// since the camera takes one client at a time.
    @ObservationIgnored private var stopping: Task<Void, Never>?
    @ObservationIgnored private var pairingTask: Task<Void, Never>?

    /// What it's doing while it connects, for the line under the loader ("Looking for the
    /// camera over Bluetooth…"). Nil when there's nothing to say.
    private(set) var status: String?
    /// Why the last try failed, in a few words, while it tries again.
    private(set) var lastTry: String?
    /// What made it give up, while `.failed` shows it: decides whether it tries again by itself.
    private var failure: Error?

    #if DEBUG
    /// Tests only: stands in for dialing the camera, so the loop can be checked without one.
    @ObservationIgnored var dialForTesting: (() async throws -> CameraSession)?
    #endif

    /// The iPhone may not know this camera's Wi-Fi yet (just paired, or it stopped joining by
    /// itself): show the network and password to join by hand. Cleared once the camera answers.
    private var wifiJoinPending: Bool {
        get { UserDefaults.standard.bool(forKey: "downlink.wifiJoinPending") }
        set { UserDefaults.standard.set(newValue, forKey: "downlink.wifiJoinPending") }
    }

    static let defaultCameraIP = "192.168.0.1"

    init() {
        let defaults = UserDefaults.standard
        method = ConnectionMethod(rawValue: defaults.string(forKey: "downlink.method") ?? "") ?? .bluetooth
        cameraIP = defaults.string(forKey: "downlink.cameraIP") ?? Self.defaultCameraIP
        fullSizeImages = defaults.object(forKey: "downlink.fullSize") as? Bool ?? true
        savedCamera = SavedCameraStore.load()
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        Log.shared.info("App started (\(version) build \(build))")
        bluetooth.clientName = Self.clientName
        bluetooth.onPairingStep = { [weak self] step in self?.pairingStep = step }
        bluetooth.onStage = { [weak self] stage in self?.logStage(stage) }
        bluetooth.onWiFiState = { [weak self] on in self?.heardWhileWaiting.wifiOff = !on }
        bluetooth.onDisconnect = { [weak self] in self?.heardWhileWaiting.linkDropped = true }
        bluetooth.onStatus = { [weak self] text in self?.status = text }
        bluetooth.onPoweredOn = { [weak self] in self?.bluetoothCameOn() }
        refreshIdlePhase()
        #if DEBUG
        if defaults.bool(forKey: "downlink.demoJoinWiFi") {
            // Screenshot tour only: show the Wi-Fi step without a camera. Fake values.
            phase = .joinWiFi(ssid: "FUJIFILM-X-M5-DEMO", password: "demo-password")
        }
        #endif
    }

    static var clientName: String { "Downlink" }

    private var isSimulatorTarget: Bool { cameraIP != Self.defaultCameraIP }

    private func refreshIdlePhase() {
        guard loop == nil else { return }
        phase = (method == .bluetooth && savedCamera == nil && !isSimulatorTarget) ? .needsPairing : .idle
    }

    // MARK: Pairing

    func pair() {
        guard phase != .pairing else { return }
        stayDisconnected = false
        failure = nil
        phase = .pairing
        pairingTask = Task {
            do {
                savedCamera = try await bluetooth.pair()
                // Cancelled meanwhile (Cancel, Disconnect, a Settings change): that set the phase.
                guard !Task.isCancelled else { return }
                repairNote = nil
                // The iPhone may not know this camera's network yet: show it until it answers.
                wifiJoinPending = true
                phase = .idle
                if !stayDisconnected { connect() }
            } catch {
                if Task.isCancelled || error is CancellationError { return }
                Log.shared.error("Pairing failed: \(error.localizedDescription)")
                fail(error, message: Self.sentence(error))
            }
        }
    }

    /// Cancel on the pairing card: stops a pairing in progress, or goes back to Connect when a
    /// paired camera is still there to connect to.
    func cancelPairing() {
        if phase == .pairing { Log.shared.info("Pairing cancelled") }
        stopPairing()
        phase = .idle
        refreshIdlePhase()
    }

    /// The camera couldn't be found: it may have been paired with another phone since. Shows
    /// the pairing card; its Cancel comes back here.
    func pairAgain() {
        disconnect()
        repairNote = nil
        phase = .needsPairing
    }

    /// Gave up because the camera couldn't be found over Bluetooth, so pairing again may be
    /// what's needed: the stage offers it next to Try again.
    var offersPairing: Bool {
        guard case .failed = phase, savedCamera != nil, case .notFound? = failure as? BluetoothLink.BTError else { return false }
        return true
    }

    private func stopPairing() {
        guard phase == .pairing else { return }
        pairingTask?.cancel()
        pairingTask = nil
        bluetooth.cancelPairing()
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
        stayDisconnected = false
        guard loop == nil else { return }
        failure = nil
        lastTry = nil
        status = "Connecting…"
        loopID &+= 1
        let id = loopID
        let earlier = stopping
        loop = Task {
            await earlier?.value
            await runLoop(id: id)
        }
    }

    /// The Disconnect button: end the session and stay disconnected until Connect is tapped.
    ///
    /// The Bluetooth link stays up. The camera already knows the session is over (it gets a
    /// proper goodbye), the next Connect skips reconnecting and registering (about 5 s), and
    /// closing a live link can make the camera drop the next one about 20 s in, Wi-Fi and all.
    func disconnectByUser() {
        Log.shared.info("Disconnected by you")
        stayDisconnected = true
        disconnect()
    }

    /// Cancel under the loader: stop connecting, and stay disconnected until Connect is tapped.
    func cancelConnecting() {
        Log.shared.info("Cancelled connecting")
        stayDisconnected = true
        disconnect()
    }

    func disconnect() {
        if let loop {
            // Cancelling reaches an open in progress too (CameraSession.open), but it may take a
            // moment to stop: the next loop waits for this one.
            loop.cancel()
            stopping = loop
        }
        loop = nil
        keepAlive?.cancel()
        keepAlive = nil
        lostSignal?.resume(); lostSignal = nil
        // A wake still running belonged to the loop that just stopped.
        bluetooth.cancelWake()
        stopPairing()
        if let s = session {
            session = nil
            bluetooth.forgetAccessPointState()
            sayGoodbye(to: s)
        }
        failure = nil
        status = nil
        lastTry = nil
        phase = .idle
        refreshIdlePhase()
    }

    /// Closes `s` with a goodbye, so the camera knows the session is over, without holding up
    /// the caller. The next connection waits for it (`closing`): the camera takes one client at
    /// a time, and a goodbye landing in the middle of the next open would spoil it.
    private func sayGoodbye(to s: CameraSession) {
        let earlier = closing
        // Stops a download in flight on it, so the goodbye goes out now, not after the file.
        CameraSession.requestCancel()
        closing = Task {
            if let earlier {
                await earlier.value
                CameraSession.requestCancel() // the earlier goodbye cleared it
            }
            await s.close(graceful: true)
            CameraSession.clearCancel()
        }
    }

    /// Called by anything that hit a connection error while using the session.
    /// Closes the dead session; the loop then reconnects on its own.
    func reportConnectionLost(_ error: Error) {
        guard let s = session else { return }
        let where_ = UIApplication.shared.applicationState == .background ? "in the background" : "in the app"
        Log.shared.error("Connection lost: \(error) (\(where_); iPhone Wi-Fi \(Self.wifiAddresses))")
        session = nil
        bluetooth.forgetAccessPointState()
        keepAlive?.cancel()
        keepAlive = nil
        Task { await s.close(graceful: false) }
        lostSignal?.resume(); lostSignal = nil
    }

    /// Suspends until there's a live session. Throws if the calling task is cancelled or you
    /// disconnected (`CancellationError`), or with `NotConnected` once nothing is connecting any
    /// more (it gave up, has to pair, or a Settings change stopped it): no session is coming.
    func waitUntilConnected() async throws {
        while session == nil {
            try Task.checkCancellation()
            if stayDisconnected { throw CancellationError() }
            if loop == nil { throw NotConnected(reason: notConnectedReason) }
            try await Task.sleep(nanoseconds: 300_000_000)
        }
    }

    /// No session is coming: the app stopped connecting. Whatever waited for the camera ends
    /// with this, and can show `reason`.
    struct NotConnected: LocalizedError, CustomStringConvertible {
        let reason: String
        var errorDescription: String? { reason }
        var description: String { reason }
    }

    private var notConnectedReason: String {
        switch phase {
        case .failed(let why): return why
        case .needsPairing, .pairing: return "The camera has to be paired first."
        default: return "Not connected to the camera."
        }
    }

    /// It gave up, or has to pair: only you can start it again (Try again, Reconnect, Pair).
    private var waitsForYou: Bool {
        if case .failed = phase { return true }
        return phase.needsPairing
    }

    /// Which loop is current; a cancelled loop that finishes late must not clear a newer one.
    @ObservationIgnored private var loopID = 0

    private func runLoop(id: Int) async {
        // The camera takes one client at a time: let a session that's still closing
        // (after the app went to the background) finish before opening a new one.
        await closing?.value
        var attempt = 0
        var everConnected = false
        missedAnswers = 0
        while !Task.isCancelled {
            do {
                try await establish()
                attempt = 0
                everConnected = true
                // Wait here until something reports the link is gone.
                await withCheckedContinuation { lostSignal = $0 }
                if Task.isCancelled { break }
                phase = .reconnecting(attempt: 1, reason: "Connection dropped")
                status = "Reconnecting…"
                lastTry = "The connection to the camera dropped."
                Log.shared.info("Reconnecting…")
            } catch is CancellationError {
                break
            } catch BluetoothLink.BTError.needsRepair {
                Log.shared.info("Camera was paired the old way; asking to pair again")
                askToPairAgain(note: BluetoothLink.BTError.needsRepair.localizedDescription)
                break
            } catch BluetoothLink.BTError.forgotten {
                // Its pairing is gone from the camera: only pairing again helps.
                Log.shared.info("The camera no longer knows this iPhone; asking to pair again")
                askToPairAgain(note: "The camera no longer recognises this iPhone.")
                break
            } catch let e as BluetoothLink.BTError where e.waitsForBluetooth || e.isPermanent {
                // Retrying can't fix these; say what to do. Bluetooth coming on (or being
                // allowed) carries on by itself, without the system's alert on every retry.
                Log.shared.error("Can't connect: \(e.localizedDescription)")
                fail(e, message: Self.giveUpMessage(for: e))
                break
            } catch {
                if Task.isCancelled { break }
                attempt += 1
                let reason = Self.sentence(error)
                Log.shared.error("Connect attempt \(attempt) failed: \(reason)")
                if method == .bluetooth {
                    if let again = error as? WakeAgain {
                        rewake = again.needsFreshLink ? .freshLink : .sameLink
                    } else if error is CameraError {
                        rewake = .freshLink
                    }
                }
                // Give up only if we never got in and it keeps failing; after a successful
                // connection we keep trying (the camera may just be asleep).
                if !everConnected && attempt >= 6 {
                    fail(error, message: Self.giveUpMessage(for: error))
                    break
                }
                // Every third failure, start Bluetooth over completely: the in-app version
                // of turning the iPhone's Bluetooth off and on.
                if method == .bluetooth, attempt % 3 == 0 { bluetooth.reset(hard: true) }
                // Someone joining by hand keeps the network and password in view while the
                // camera is woken again.
                if !(error is WakeAgain && showsJoinCard) {
                    phase = .reconnecting(attempt: attempt, reason: reason)
                }
                lastTry = Self.shortReason(for: error)
                status = "Trying again…"
                let delay = min(Double(attempt), 5.0)
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
        // Stopped from outside (Disconnect, Cancel, a Settings change): that set the phase.
        guard loopID == id, !Task.isCancelled else { return }
        loop = nil
        status = nil
        lastTry = nil
        // Gave up, or has to pair: the stage says so. Otherwise back to Connect.
        if case .failed = phase { return }
        if phase == .needsPairing { return }
        refreshIdlePhase()
    }

    private func fail(_ error: Error, message: String) {
        failure = error
        status = nil
        lastTry = nil
        phase = .failed(message)
    }

    private func askToPairAgain(note: String) {
        SavedCameraStore.forget()
        savedCamera = nil
        repairNote = note
        phase = .needsPairing
    }

    /// An error as a sentence for the screen.
    static func sentence(_ error: Error) -> String {
        var text = ((error as? LocalizedError)?.errorDescription ?? "\(error)").trimmingCharacters(in: .whitespaces)
        if let last = text.last, !".!?".contains(last) { text += "." }
        return text
    }

    /// What the stage says once it stops trying: the reason, and advice that fits it. It names
    /// no button: the stage has Try again, the library Reconnect.
    static func giveUpMessage(for error: Error) -> String {
        let reason = sentence(error)
        if let bt = error as? BluetoothLink.BTError {
            switch bt {
            case .off: return "Bluetooth is off on this iPhone. Turn it on, and Downlink connects by itself."
            case .notFound, .unauthorized, .unsupported, .rejected, .forgotten, .needsRepair: return reason
            case .timeout, .disconnected, .missing:
                return reason + " If it keeps happening, turn the camera's Bluetooth off and on."
            }
        }
        if error is WakeAgain { return reason + " If it keeps happening, turn the camera's Bluetooth off and on." }
        return reason + " If it keeps happening, turn the camera off and on."
    }

    /// Why a try failed, in a few words, for under the loader while it tries again.
    static func shortReason(for error: Error) -> String {
        if let bt = error as? BluetoothLink.BTError {
            switch bt {
            case .notFound: return "Couldn't find the camera over Bluetooth. Is it on?"
            case .timeout: return "The camera didn't answer over Bluetooth. Is it on?"
            case .disconnected: return "The camera's Bluetooth disconnected."
            case .missing: return "The camera's Bluetooth didn't answer as expected."
            default: break
            }
        }
        return sentence(error)
    }

    private func establish() async throws {
        guard !isSimulatorTarget else { return finish(try await openSession()) }

        switch method {
        case .bluetooth:
            guard let saved = savedCamera else { phase = .needsPairing; throw CancellationError() }
            // Already on the camera's Wi-Fi? Only the camera answering proves it: plenty of
            // home routers also hand out 192.168.0.x addresses.
            if rewake == nil, CameraWiFi.isOnCameraNetwork(cameraIP: cameraIP),
               let s = try? await openSession() {
                return finish(s)
            }
            try Task.checkCancellation()
            if !showsJoinCard {
                phase = .wakingCamera
                status = "Waking the camera over Bluetooth…"
            }
            switch rewake {
            case .freshLink: bluetooth.reset(hard: false)
            case .sameLink: bluetooth.forgetAccessPointState()
            case nil: break
            }
            wakeStarted = Date()
            let creds = try await bluetooth.wakeWiFi(for: saved)
            rewake = nil
            // Only what the camera says from here on counts. Some bodies close Bluetooth as
            // their Wi-Fi comes up; for them a missing link means nothing.
            heardWhileWaiting = WiFiWait.Heard()
            let linkUp = bluetooth.isReady
            savedCamera = SavedCameraStore.load() ?? saved
            let joined = await CameraWiFi.tryAutoJoin(ssid: creds.ssid, password: creds.password)
            // Without the Hotspot entitlement (free signing) the iPhone can't be moved onto the
            // camera's network: iOS stays on a working home Wi-Fi it already knows. So unless the
            // join above worked, show the network and password every time.
            let wait = WiFiWait(autoJoin: joined,
                                watchLink: linkUp)
            let waiting: Phase = wait.autoJoin ? .connecting : .joinWiFi(ssid: creds.ssid, password: creds.password)
            do {
                finish(try await openWhenCameraAnswers(showing: waiting, timeout: 300, wait: wait))
            } catch WakeAgain.noAnswer {
                missedAnswers += 1
                if !WiFiWait.expectsAutoJoin(joinPending: wifiJoinPending, missedAnswers: missedAnswers) {
                    // The network may have been removed from the iPhone: show it to join by hand.
                    Log.shared.info("The iPhone isn't joining \(creds.ssid) by itself; showing it to join")
                    wifiJoinPending = true
                }
                throw WakeAgain.noAnswer
            }

        case .cameraWiFiMenu:
            finish(try await openWhenCameraAnswers(showing: .joinWiFi(ssid: "FUJIFILM-…", password: nil), timeout: 180))
        }
    }

    /// The network-and-password card is up.
    private var showsJoinCard: Bool {
        if case .joinWiFi = phase { return true }
        return false
    }

    private func logStage(_ stage: String) {
        let seconds = Date().timeIntervalSince(wakeStarted)
        Log.shared.info("\(stage) after \(String(format: "%.1f", seconds)) s")
    }

    private func openSession() async throws -> CameraSession {
        Log.shared.info("Connecting to the camera…")
        status = "Connecting to the camera…"
        let s = try await dial()
        // Stopped while it opened (Cancel, Disconnect, a Settings change): this loop is over and
        // must not install it. Close it properly, so the camera doesn't hold on to it.
        if Task.isCancelled {
            Log.shared.info("Connected just as connecting was stopped; closing that connection")
            await s.close(graceful: true)
            throw CancellationError()
        }
        return s
    }

    private func dial() async throws -> CameraSession {
        #if DEBUG
        if let dialForTesting { return try await dialForTesting() }
        #endif
        let mode: CameraSession.Mode = method == .bluetooth ? .xapp : .legacyWiFi
        let (host, port) = Self.endpoint(cameraIP)
        return try await CameraSession.open(ip: host, port: port, mode: mode, clientName: Self.clientName)
    }

    /// The camera address as host and port. Real cameras listen on 55740; a camera simulator
    /// can be put elsewhere ("127.0.0.1:56740"), so several can run side by side for tests.
    nonisolated static func endpoint(_ address: String) -> (host: String, port: Int32) {
        let parts = address.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 2, let port = Int32(parts[1]), (1...65535).contains(port), !parts[0].isEmpty {
            return (String(parts[0]), port)
        }
        return (address, 55740)
    }

    /// Keeps trying until the camera itself answers, showing `waiting` meanwhile (the
    /// network to join, when the iPhone can't join it automatically).
    ///
    /// With `wait` (Bluetooth wakes), gives up early with `WakeAgain` when the camera turns
    /// its Wi-Fi off, drops Bluetooth or, if the iPhone joins by itself, doesn't answer in
    /// time; the loop then wakes it again. Nothing here talks Bluetooth, so a
    /// slow link can't hold up the tries.
    private func openWhenCameraAnswers(showing waiting: Phase, timeout: TimeInterval,
                                       wait: WiFiWait? = nil) async throws -> CameraSession {
        let start = Date()
        var lastError: Error?
        var onNetwork = CameraWiFi.isOnCameraNetwork(cameraIP: cameraIP)
        let waitingStatus = "Waiting for the camera's Wi-Fi…"
        status = waitingStatus
        while true {
            try Task.checkCancellation()
            if phase != waiting { phase = waiting }
            if CameraWiFi.isOnCameraNetwork(cameraIP: cameraIP) {
                if !onNetwork, wait != nil { logStage("iPhone joined a \(Self.subnet(of: cameraIP)) network") }
                onNetwork = true
                do {
                    let s = try await openSession()
                    if wait != nil { logStage("Camera answered") }
                    return s
                } catch let e as CameraError where !e.isCancelled {
                    // Wrong network (a home router refuses) or the camera isn't ready yet.
                    lastError = e
                    status = waitingStatus
                }
            } else {
                onNetwork = false
            }
            if let wait, let why = wait.check(waited: Date().timeIntervalSince(start), heard: heardWhileWaiting) {
                throw why
            }
            // Checked after a try, not before it: iOS suspends the app while you join the network
            // in Settings, and back after the deadline it must still try the network you joined.
            if Date().timeIntervalSince(start) >= timeout { break }
            try await Task.sleep(nanoseconds: 2_000_000_000)
        }
        if case .joinWiFi(let ssid, _) = waiting {
            // Over Bluetooth, wake it again: its Wi-Fi may have gone off unannounced.
            if wait != nil { throw WakeAgain.joinTimedOut(ssid) }
            throw BluetoothLink.BTError.timeout("waiting to join \(ssid)")
        }
        throw lastError ?? BluetoothLink.BTError.timeout("waiting for the camera's Wi-Fi")
    }

    /// The iPhone's Wi-Fi addresses, for the log: a different one after a drop means iOS moved
    /// to another network, the same one that the camera hung up.
    private static var wifiAddresses: String {
        let all = CameraWiFi.wifiIPv4Addresses()
        return all.isEmpty ? "off" : all.joined(separator: ", ")
    }

    /// "192.168.0.x" for 192.168.0.1.
    private static func subnet(of ip: String) -> String {
        ip.split(separator: ".").prefix(3).joined(separator: ".") + ".x"
    }

    private func finish(_ s: CameraSession) {
        session = s
        status = nil
        lastTry = nil
        failure = nil
        cameraName = s.cameraName.isEmpty ? (savedCamera?.name ?? "Camera") : s.cameraName
        connectionGeneration += 1
        phase = .connected
        Log.shared.info("Connected to \(cameraName) (iPhone Wi-Fi \(Self.wifiAddresses))")
        if method == .bluetooth, !isSimulatorTarget {
            // The iPhone found the camera's network, so it will join by itself next time.
            wifiJoinPending = false
            missedAnswers = 0
        }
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
                // After Disconnect, only Connect brings the camera back, not work left running.
                if stayDisconnected { throw CancellationError() }
                if loop == nil {
                    if waitsForYou { throw NotConnected(reason: notConnectedReason) }
                    connect()
                }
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

    /// After a batch of downloads (a transfer, the speed test): the camera's resize setting back
    /// as setup left it. A stop that cut a big request short leaves the connection out of step;
    /// it's handed back for a reconnect.
    func finishDownloads() async {
        guard let s = session else { return }
        guard await s.isUsable() else {
            reportConnectionLost(CameraError(code: Int32(DS_ERR_IO), action: "Stopping mid-file"))
            return
        }
        do {
            try await s.endDownloads()
        } catch let e as CameraError where e.isConnectionLost {
            reportConnectionLost(e)
        } catch {
            Log.shared.verbose("Finishing downloads: \(error)")
        }
    }

    /// Speed test: the camera's Bluetooth notifications off for a while (see BluetoothLink).
    func quietBluetooth() -> [CBUUID] { bluetooth.quietNotifications() }
    func resumeBluetooth(_ uuids: [CBUUID]) { bluetooth.resumeNotifications(uuids) }

    // MARK: App lifecycle

    /// Leaving the app keeps the camera for as long as iOS lets the app run in the background
    /// (about 30 s), so a quick look at Photos doesn't cost a reconnect. A few seconds before
    /// iOS suspends the app it says goodbye to the camera properly: a camera left with a
    /// session that was never closed can refuse new ones until its Bluetooth or power is cycled.
    ///
    /// Only a live session is closed. Bluetooth and any setup in progress are left alone,
    /// because joining the camera's Wi-Fi by hand means leaving for the Settings app, and
    /// the camera may switch its Wi-Fi off if Bluetooth goes.
    ///
    /// A running transfer carries on in the background while there's time, then pauses at a
    /// photo boundary before the goodbye, and carries on once you're back (TransferQueue). It
    /// used to keep its session open through the suspension, which is what leaves the camera
    /// refusing the next connection.
    func appDidEnterBackground(transfer: BackgroundTransfer) {
        guard phase == .connected, session != nil, backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Keep the camera connected") { [weak self] in
            // Out of time sooner than expected: stop the transfer, start the goodbye, and let
            // iOS suspend the app.
            guard let self else { return }
            if transfer.isRunning() { transfer.pause(true) }
            self.closeForBackground()
            self.endBackgroundTask()
        }
        let entered = Date()
        Log.shared.info("App in background: staying connected while iOS allows")
        backgroundGoodbye = Task { [weak self] in
            // The goodbye takes a few hundredths of a second; leave it plenty.
            while !Task.isCancelled {
                let left = Self.backgroundTimeRemaining(since: entered)
                if left <= Self.goodbyeLead { break }
                if left <= Self.pauseLead, transfer.isRunning() {
                    // Time to stop at the next photo boundary; near the end, at once (the photo
                    // under way is sent again).
                    transfer.pause(left <= Self.cutLead)
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            guard !Task.isCancelled, let self else { return }
            self.backgroundGoodbye = nil
            if transfer.isRunning() { transfer.pause(true) } // still saving its last photo, or out of time early
            self.closeForBackground()
        }
    }

    /// A transfer the background goodbye pauses first (see `appDidEnterBackground`).
    struct BackgroundTransfer {
        var isRunning: () -> Bool
        /// Stop once the photo under way is saved, or with `true` at once.
        var pause: (_ now: Bool) -> Void
    }

    /// Seconds of background time left when a transfer is asked to stop at its next photo, when
    /// it's stopped mid-photo instead, and when the session is closed. A photo takes a few
    /// seconds to come across and be saved.
    private static let pauseLead: TimeInterval = 15
    private static let cutLead: TimeInterval = 9
    private static let goodbyeLead: TimeInterval = 5

    /// How much longer iOS lets the app run in the background. Tests can make it shorter
    /// (`-downlink.backgroundSeconds 20`): the simulator never runs out.
    private static func backgroundTimeRemaining(since entered: Date) -> TimeInterval {
        let left = UIApplication.shared.backgroundTimeRemaining
        #if DEBUG
        let budget = UserDefaults.standard.double(forKey: "downlink.backgroundSeconds")
        if budget > 0 { return min(left, budget - Date().timeIntervalSince(entered)) }
        #endif
        return left
    }

    @ObservationIgnored private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    /// Waits in the background, then closes the session just before iOS suspends the app.
    @ObservationIgnored private var backgroundGoodbye: Task<Void, Never>?

    private func closeForBackground() {
        backgroundGoodbye?.cancel()
        backgroundGoodbye = nil
        guard let s = session else { return endBackgroundTask() }
        Log.shared.info("App in background: closing the camera session")
        session = nil
        bluetooth.forgetAccessPointState()
        disconnect()
        sayGoodbye(to: s)
        let goodbye = closing
        Task {
            await goodbye?.value
            self.endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    func appDidBecomeActive() {
        if backgroundGoodbye != nil {
            // Back before the goodbye. The session may still have dropped meanwhile.
            backgroundGoodbye?.cancel()
            backgroundGoodbye = nil
            Log.shared.info(session != nil ? "Back in the app; still connected" : "Back in the app; reconnecting")
        }
        endBackgroundTask()
        if UserDefaults.standard.bool(forKey: "downlink.demoJoinWiFi") { return }
        if stayDisconnected { return }
        if session == nil, loop == nil, phase != .needsPairing, phase != .pairing {
            // After giving up: coming back is when the camera is most likely on, so look again,
            // unless only you can fix what stopped it.
            if case .failed = phase, !retriesByItself { return }
            connect()
        }
    }

    /// After a give-up: whether trying again without being asked could work.
    private var retriesByItself: Bool {
        guard let bt = failure as? BluetoothLink.BTError else { return true }
        if bt.waitsForBluetooth { return bluetooth.isPoweredOn }
        return !bt.isPermanent
    }

    /// Bluetooth came on (or Downlink was allowed to use it): carry on if that's what stopped it.
    /// Called by the Bluetooth link; internal so tests can stand in for it.
    func bluetoothCameOn() {
        guard case .failed = phase, let bt = failure as? BluetoothLink.BTError, bt.waitsForBluetooth,
              !stayDisconnected, loop == nil else { return }
        Log.shared.info("Bluetooth is on; connecting")
        connect()
    }
}

/// Why a wait for the camera on Wi-Fi was given up, so the loop wakes it again.
enum WakeAgain: LocalizedError, Equatable {
    case wifiOff, linkDropped, noAnswer, joinTimedOut(String)
    /// Asked several times, the camera never reported its Wi-Fi on.
    case wifiNotStarted

    var errorDescription: String? {
        switch self {
        case .wifiOff: return "The camera turned its Wi-Fi off."
        case .linkDropped: return "The camera's Bluetooth disconnected."
        case .noAnswer: return "The camera didn't answer within \(Int(WiFiWait.answerWindow)) seconds."
        case .joinTimedOut(let ssid): return "Timed out waiting to join \(ssid)."
        case .wifiNotStarted: return "The camera didn't turn its Wi-Fi on."
        }
    }

    /// Whether to wake the camera again over a fresh Bluetooth link. A link that just said
    /// the Wi-Fi went off is alive, and one that dropped gets replaced anyway. Closing a live
    /// link can make the camera drop the next one about 20 s in (GeoShutter saw this on an
    /// X100VI), so only silence earns a fresh one.
    var needsFreshLink: Bool {
        switch self {
        case .wifiOff, .linkDropped: return false
        case .noAnswer, .joinTimedOut, .wifiNotStarted: return true
        }
    }
}

/// Decides, while the iPhone joins the camera's Wi-Fi, when waiting is pointless and the
/// camera should be woken again. Kept apart from the loop so it can be tested without one.
struct WiFiWait {
    /// In field logs the camera answered 14 to 25 s after reporting its Wi-Fi on, most of it
    /// iOS joining the network. Past this it isn't coming.
    static let answerWindow: TimeInterval = 45

    /// What the camera said over Bluetooth during the wait.
    struct Heard: Equatable {
        /// It reported its access point off (again).
        var wifiOff = false
        var linkDropped = false
    }

    /// The iPhone joins by itself (the network is saved on it). Someone joining by hand in
    /// Settings can take minutes, so then there's no deadline.
    var autoJoin: Bool
    /// The Bluetooth link was up when the wait began. Some bodies close it as their Wi-Fi
    /// comes up; for them a missing link means nothing.
    var watchLink: Bool

    /// Nil to keep waiting, or why to wake the camera again.
    func check(waited: TimeInterval, heard: Heard) -> WakeAgain? {
        if heard.wifiOff { return .wifiOff }
        if heard.linkDropped && watchLink { return .linkDropped }
        if autoJoin && waited > Self.answerWindow { return .noAnswer }
        return nil
    }

    /// The iPhone is expected to join by itself unless the network is new to it, or two waits
    /// in a row ran out (it may have been removed from the iPhone).
    static func expectsAutoJoin(joinPending: Bool, missedAnswers: Int) -> Bool {
        !joinPending && missedAnswers < 2
    }
}
