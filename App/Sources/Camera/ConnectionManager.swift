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
        didSet { UserDefaults.standard.set(method.rawValue, forKey: "downlink.method"); disconnect() ; refreshIdlePhase() }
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
        phase = .pairing
        Task {
            do {
                savedCamera = try await bluetooth.pair()
                repairNote = nil
                // The iPhone may not know this camera's network yet: show it until it answers.
                wifiJoinPending = true
                phase = .idle
                // Unless pairing was cancelled with Disconnect meanwhile.
                if !stayDisconnected { connect() }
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
        stayDisconnected = false
        guard loop == nil else { return }
        loopID &+= 1
        let id = loopID
        loop = Task { await runLoop(id: id) }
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

    func disconnect() {
        loop?.cancel()
        loop = nil
        keepAlive?.cancel()
        keepAlive = nil
        lostSignal?.resume(); lostSignal = nil
        // A wake still running belonged to the loop that just stopped.
        bluetooth.cancelWake()
        if let s = session {
            session = nil
            bluetooth.forgetAccessPointState()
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
        let where_ = UIApplication.shared.applicationState == .background ? "in the background" : "in the app"
        Log.shared.error("Connection lost: \(error) (\(where_); iPhone Wi-Fi \(Self.wifiAddresses))")
        session = nil
        bluetooth.forgetAccessPointState()
        keepAlive?.cancel()
        keepAlive = nil
        Task { await s.close(graceful: false) }
        lostSignal?.resume(); lostSignal = nil
    }

    /// Suspends until there's a live session. Throws if the calling task is cancelled, or
    /// if you disconnected, since then no session is coming.
    func waitUntilConnected() async throws {
        while session == nil {
            try Task.checkCancellation()
            if stayDisconnected { throw CancellationError() }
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
                    phase = .failed(reason + " If it keeps happening, turn the camera's Bluetooth off and on, then tap Try again.")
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
            if rewake == nil, CameraWiFi.isOnCameraNetwork(cameraIP: cameraIP),
               let s = try? await openSession() {
                return finish(s)
            }
            try Task.checkCancellation()
            if !showsJoinCard { phase = .wakingCamera }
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
        while Date().timeIntervalSince(start) < timeout {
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
                }
            } else {
                onNetwork = false
            }
            if let wait, let why = wait.check(waited: Date().timeIntervalSince(start), heard: heardWhileWaiting) {
                throw why
            }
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
    /// the camera may switch its Wi-Fi off if Bluetooth goes. A running transfer keeps its
    /// session, so it can carry on for as long as iOS allows.
    func appDidEnterBackground(transferRunning: @escaping () -> Bool) {
        guard phase == .connected, session != nil, backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Keep the camera connected") { [weak self] in
            // Out of time sooner than expected: start the goodbye and let iOS suspend the app.
            guard let self else { return }
            if !transferRunning() { self.closeForBackground() }
            self.endBackgroundTask()
        }
        Log.shared.info("App in background: staying connected while iOS allows")
        backgroundGoodbye = Task { [weak self] in
            // The goodbye takes a few hundredths of a second; leave it plenty.
            while !Task.isCancelled, UIApplication.shared.backgroundTimeRemaining > 5 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            guard !Task.isCancelled, let self else { return }
            self.backgroundGoodbye = nil
            if transferRunning() {
                Log.shared.info("App about to be suspended mid-transfer; keeping the session")
                self.endBackgroundTask()
            } else {
                self.closeForBackground()
            }
        }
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
        closing = Task {
            CameraSession.requestCancel()
            await s.close(graceful: true)
            CameraSession.clearCancel()
            self.endBackgroundTask()
            self.closing = nil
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
            if case .failed = phase { return }
            connect()
        }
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
