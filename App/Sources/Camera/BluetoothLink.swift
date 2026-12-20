import CoreBluetooth
import Foundation

/// What we remember about a camera after pairing over Bluetooth.
struct SavedCamera: Codable, Equatable {
    var peripheralID: UUID
    var name: String
    /// Legacy pairing token from the camera's advertisement (older bodies).
    var token: Data?
    var ssid: String?
    var password: String?
    var securePairing: Bool
    /// The number written during Fujifilm's secure registration at pairing. The camera
    /// expects exactly this number on every later connection.
    var identificationNumber: Data?
}

enum SavedCameraStore {
    private static let key = "downlink.savedCamera.v1"

    static func load() -> SavedCamera? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        var cam = try? JSONDecoder().decode(SavedCamera.self, from: data)
        cam?.password = Keychain.read(account: "camera-wifi")
        return cam
    }

    static func save(_ cam: SavedCamera) {
        var stripped = cam
        stripped.password = nil
        if let data = try? JSONEncoder().encode(stripped) { UserDefaults.standard.set(data, forKey: key) }
        if let pw = cam.password { Keychain.write(pw, account: "camera-wifi") } else { Keychain.delete(account: "camera-wifi") }
    }

    static func forget() {
        UserDefaults.standard.removeObject(forKey: key)
        Keychain.delete(account: "camera-wifi")
    }
}

/// Talks to the camera over Bluetooth LE: pairing, and asking it to start its Wi-Fi.
///
/// The sequence follows Fujifilm's own app as documented by Fuji_Remote: secure
/// registration on every connection, subscriptions in the app's order, the clock when the
/// camera asks, and a Wi-Fi launch that waits for the camera to report its access point.
/// Bodies with token pairing only fall back to libfuji's older sequence.
///
/// Reliability rules (the official app gets these wrong, which is why people end up
/// toggling Bluetooth on the phone and camera):
/// - The link only counts as usable once it is connected, discovered and handshaken.
///   Any failure tears the whole link down, so the next try starts clean instead of
///   writing to a half-dead connection forever.
/// - Every timeout belongs to one specific wait. A late timer can't fail a newer wait.
/// - `reset(hard: true)` throws away the Bluetooth manager and every cached peripheral,
///   the nearest an app can get to turning the phone's Bluetooth off and on.
@MainActor
final class BluetoothLink: NSObject {
    enum BTError: LocalizedError {
        case off, unauthorized, unsupported, timeout(String), notFound, disconnected, missing(String), rejected(String), forgotten, needsRepair

        var errorDescription: String? {
            switch self {
            case .off: return "Bluetooth is turned off on this iPhone."
            case .unauthorized: return "Downlink isn't allowed to use Bluetooth. Turn it on in Settings → Downlink."
            case .unsupported: return "This iPhone doesn't support Bluetooth LE."
            case .timeout(let what): return "Timed out \(what)."
            case .notFound: return "Couldn't find the camera over Bluetooth. Make sure it's on and its Bluetooth is on. If you paired it with another phone since, pair again here."
            case .disconnected: return "The camera's Bluetooth disconnected."
            case .missing(let what): return "The camera didn't offer \(what)."
            case .rejected(let why): return why
            case .forgotten: return "The camera no longer recognises this iPhone. In iPhone Settings → Bluetooth, forget the camera, then pair again here."
            case .needsRepair: return "Downlink now pairs the way Fujifilm's app does, so the camera needs pairing once more."
            }
        }

        /// Retrying won't help; the person has to do something.
        var isPermanent: Bool {
            switch self {
            case .forgotten, .needsRepair, .unauthorized, .unsupported, .rejected: return true
            default: return false
            }
        }

        /// Bluetooth is off, or Downlink isn't allowed to use it: nothing to retry until that
        /// changes, and it says when it does (`onPoweredOn`).
        var waitsForBluetooth: Bool {
            switch self {
            case .off, .unauthorized: return true
            default: return false
            }
        }
    }

    struct WiFiCredentials: Equatable {
        var ssid: String
        var password: String?
    }

    // GATT UUIDs. Names follow Fujifilm's app as documented by Fuji_Remote
    // (github.com/daveroz/Fuji_Remote); older bodies are covered by libfuji's list.
    private enum UUIDs {
        // Older "token" pairing (pre-2020 firmware). Recent bodies still offer it.
        static let pairToken = CBUUID(string: "aba356eb-9633-4e60-b73f-f52516dbd671")
        // Secure registration, what Fujifilm's app uses on every recent body.
        static let identificationNumber = CBUUID(string: "f557d96b-8284-4667-8793-b971c1deca2a")
        static let clientName = CBUUID(string: "85b9163e-62d1-49ff-a6f5-054b4630d4a1")

        static let cameraName = CBUUID(string: "bf6dc9cf-3606-4ec9-a4c8-d77576e93ea4") // also the Wi-Fi name
        static let password = CBUUID(string: "e809256a-915c-4967-92e8-53b7d4cad213")
        static let apState = CBUUID(string: "a68e3f66-0fcc-4395-8d4c-aa980b5877fa")
        static let dateSyncState = CBUUID(string: "f9150137-5d40-4801-a8dc-f7fc5b01da50")
        static let utcAndTimeZone = CBUUID(string: "c52edbce-1fe2-4ecc-9483-907e6592be9e")
        static let legacyTime = CBUUID(string: "b9bfd37f-ccad-4d36-a1ee-018e792b3edf")
        static let functionLaunch = CBUUID(string: "600655e6-3637-42f1-8fb2-44efc5c63b13")
        static let deviceName = CBUUID(string: "2A00")

        /// Subscribed right after registration, in the order Fujifilm's app uses. The camera
        /// relies on all of them: without location sync state it never even asks for the time.
        static let registrationSubscriptions: [CBUUID] = [
            "a68e3f66-0fcc-4395-8d4c-aa980b5877fa", // AP state
            "bd17ba04-b76b-4892-a545-b73ba1f74dae", // transfer state
            "f9150137-5d40-4801-a8dc-f7fc5b01da50", // date sync state
            "ad06c7b7-f41a-46f4-a29a-712055319122", // location sync state
            "bf6dc9cf-3606-4ec9-a4c8-d77576e93ea4", // camera name
            "75823784-fbb7-4b71-abae-cd9a34072e3c", // logging setting
        ].map { CBUUID(string: $0) }

        /// Optional ones Fujifilm's app adds; a refusal is ignored.
        static let liveSubscriptions: [CBUUID] = [
            "f90f7d3a-3b64-45c6-ab21-933900184837", // power switch
            "7170fd5a-56d9-4c19-b043-7a7047d8e1a0", // connect while off
            "aab609c4-94dd-4d89-bc60-665d5090b828", // location sync setting
            "c95d91ae-b247-4d6d-8661-7dd5d6a0f85b", // location sync interval
            "e6692c5c-b7cd-44f4-95fc-eda07ce32560", // vitals
        ].map { CBUUID(string: $0) }

        /// libfuji's list for bodies with token pairing only.
        static let legacySubscriptions: [CBUUID] = [
            "bf6dc9cf-3606-4ec9-a4c8-d77576e93ea4", "a68e3f66-0fcc-4395-8d4c-aa980b5877fa",
            "bd17ba04-b76b-4892-a545-b73ba1f74dae", "f9150137-5d40-4801-a8dc-f7fc5b01da50",
            "ad06c7b7-f41a-46f4-a29a-712055319122", "049ec406-ef75-4205-a390-08fe209c51f0",
        ].map { CBUUID(string: $0) }
    }

    /// Wi-Fi launch codes: 3 opens the camera for browsing and importing, 4 for remote shooting.
    private static let wifiForImport: UInt16 = 3

    private static let fujifilmCompanyID: [UInt8] = [0xD8, 0x04]

    /// A pending wait plus the token its timeout must match.
    private struct Waiter<T> {
        let token: Int
        let cont: CheckedContinuation<T, Error>
    }

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var characteristics: [CBUUID: CBCharacteristic] = [:]

    private var nextToken = 0
    private var stateWaiters: [CheckedContinuation<Void, Error>] = []
    private var scanWaiter: Waiter<(CBPeripheral, Data)>?
    private var scanMatch: ((CBPeripheral, Data) -> Bool)?
    private var connectWaiter: Waiter<Void>?
    private var discoveryWaiter: Waiter<Void>?
    private var servicesLeft = 0
    private var readWaiters: [CBUUID: Waiter<Data>] = [:]
    private var writeWaiters: [CBUUID: Waiter<Void>] = [:]
    private var subscribeWaiters: [CBUUID: Waiter<Void>] = [:]
    /// Notifications that arrived with nobody waiting, oldest first.
    private var notifications: [CBUUID: [Data]] = [:]
    private var notificationWaiters: [CBUUID: Waiter<Data?>] = [:]

    var clientName = "Downlink"
    /// Called when the camera's Bluetooth link drops.
    var onDisconnect: (() -> Void)?
    /// Called when the camera reports its access point on (true) or off (false).
    var onWiFiState: ((Bool) -> Void)?
    /// A milestone of waking the camera ("Bluetooth connected"); the owner logs how long it took.
    var onStage: ((String) -> Void)?
    /// What the person should be doing right now during pairing, or nil.
    var onPairingStep: ((String?) -> Void)?
    /// What a wake is doing now, in words for the screen ("Looking for the camera over Bluetooth…").
    var onStatus: ((String) -> Void)?
    /// Bluetooth is on and usable (again).
    var onPoweredOn: (() -> Void)?

    var isPoweredOn: Bool { central.state == .poweredOn }

    /// Confirming on the iPhone and pressing OK on the camera takes people a while.
    private static let confirmTimeout: TimeInterval = 90
    /// The most a whole wake may take. A normal one takes 10 to 25 s. CoreBluetooth never
    /// gives up on a connect by itself, and some steps can wait far longer than this.
    static let wakeLimit: TimeInterval = 60

    /// Connected, discovered and registered: safe to ask for Wi-Fi.
    private(set) var isReady = false
    /// The camera's last report of its access point: true once it said it's up.
    private var accessPointUp = false
    /// The wake in progress, if any. A wake that was abandoned or replaced must not tear
    /// down the link a newer one is using.
    private var currentWake: Int?

    override init() {
        super.init()
        makeCentral()
    }

    private func makeCentral() {
        central = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: true])
    }

    private func token() -> Int { nextToken += 1; return nextToken }

    // MARK: Public flow

    /// First-time pairing. The camera must be in "Pairing Registration" mode.
    func pair() async throws -> SavedCamera {
        do {
            try await waitUntilPoweredOn()
            let (found, mfg) = try await scan(timeout: 45) { _, mfg in
                if mfg.count < 7 { Log.shared.verbose("Saw a Fujifilm camera that isn't in pairing mode"); return false }
                return true
            }
            Log.shared.info("Found camera over Bluetooth: \(found.name ?? "unnamed")")
            onPairingStep?("Found it. Connecting…")
            defer { onPairingStep?(nil) }
            let token = mfg.count >= 7 ? mfg.subdata(in: 3..<7) : nil
            try await connect(found, timeout: 20)
            try await discoverEverything()

            // Prefer the secure registration whenever the camera offers it. Recent bodies such
            // as the X-M5 also keep the old token service, but with token pairing they never
            // report anything and ignore requests to start Wi-Fi.
            let secure = characteristics[UUIDs.identificationNumber] != nil
            Log.shared.info(secure ? "Using secure registration" : "Using token pairing")
            var idNumber: Data?
            if secure {
                onPairingStep?("Check the codes match, tap Pair on the iPhone, then press OK on the camera")
                idNumber = try await register(storedID: nil)
                Log.shared.info("Registered with the camera")
            } else {
                guard let token else { throw BTError.rejected("The camera isn't in pairing mode. On the camera, start Pairing Registration and try again.") }
                onPairingStep?("Tap Pair on the iPhone, then press OK on the camera")
                try await legacyHandshake(token: token)
                await subscribe(UUIDs.legacySubscriptions, required: [])
            }
            onPairingStep?("Paired. Finishing up…")

            let creds = try await readWiFiCredentials()
            let name = (try? await readString(UUIDs.deviceName)) ?? found.name ?? "Fujifilm camera"
            try Task.checkCancellation()
            isReady = true

            let saved = SavedCamera(peripheralID: found.identifier, name: name, token: token, ssid: creds.ssid,
                                    password: creds.password, securePairing: secure, identificationNumber: idNumber)
            SavedCameraStore.save(saved)
            Log.shared.info("Paired with \(name)")
            return saved
        } catch {
            reset(hard: false)
            throw error
        }
    }

    /// Reconnects to an already-paired camera (if needed) and asks it to start Wi-Fi.
    /// Returns the network to join. On any failure the link is torn down. Gives up after
    /// `wakeLimit` seconds however far it got.
    func wakeWiFi(for saved: SavedCamera) async throws -> WiFiCredentials {
        let wake = token()
        currentWake = wake
        defer { if currentWake == wake { currentWake = nil } }
        scheduleTimeout(Self.wakeLimit) { [weak self] in
            guard let self, self.currentWake == wake else { return }
            Log.shared.info("Waking the camera took over \(Int(Self.wakeLimit)) s; dropping this try")
            self.abandonWake(BTError.timeout("waking the camera over Bluetooth"))
        }
        do {
            try await waitUntilPoweredOn()
            if !isReady { try await openLink(to: saved, wake: wake) }

            let ssid = (try? await readString(UUIDs.cameraName)) ?? saved.ssid ?? ""
            guard !ssid.isEmpty else { throw BTError.rejected("The camera didn't give its Wi-Fi name. Try again.") }

            if accessPointUp, let pw = saved.password {
                // Already on; asking again would only restart it under someone joining.
                stage("Camera Wi-Fi already on")
                return WiFiCredentials(ssid: ssid, password: pw)
            }

            // A wake whose loop was stopped mustn't switch the camera's Wi-Fi on after all.
            try Task.checkCancellation()
            onStatus?("Asking the camera to turn on its Wi-Fi…")
            Log.shared.info("Asking the camera to turn on Wi-Fi…")
            notifications[UUIDs.apState] = nil
            try await launchWiFi()
            var password = saved.password
            if characteristics[UUIDs.password] != nil, let pw = try? await readString(UUIDs.password) {
                password = pw.isEmpty ? nil : pw
            }
            let creds = WiFiCredentials(ssid: ssid, password: password)
            if creds.ssid != saved.ssid || creds.password != saved.password {
                var updated = saved
                updated.ssid = creds.ssid
                updated.password = creds.password
                SavedCameraStore.save(updated)
            }

            // The camera answers on AP state a few seconds later: 1 = up, 0 = busy.
            var busy = 0
            var launches = 1
            while true {
                let answer: Data?
                do {
                    answer = try await nextNotification(UUIDs.apState, timeout: 12)
                } catch where peripheral == nil && creds.password != nil {
                    // Some bodies close Bluetooth as their Wi-Fi comes up. The launch went
                    // through, and we already have what we need to join.
                    Log.shared.info("Camera closed Bluetooth after starting Wi-Fi")
                    return creds
                }
                guard let answer else {
                    let hearsState = characteristics[UUIDs.apState]?.isNotifying ?? false
                    switch WiFiLaunch.afterSilence(launches: launches, hearsState: hearsState) {
                    case .joinAnyway:
                        Log.shared.info("Camera can't report its Wi-Fi; trying to join anyway")
                    case .askAgain:
                        // Right after a session ends the camera ignores the request while it
                        // shuts its Wi-Fi down (about 10 s on the X-M5).
                        Log.shared.info("Camera didn't answer; asking again")
                        launches += 1
                        try await launchWiFi()
                        continue
                    case .giveUp:
                        Log.shared.info("Camera didn't turn its Wi-Fi on after \(launches) requests")
                        throw WakeAgain.wifiNotStarted
                    }
                    break
                }
                let state = Self.u16(answer).map { $0 & 0x7FFF }
                if state != 0 {
                    stage("Camera Wi-Fi on")
                    break
                }
                Log.shared.info("Camera Wi-Fi state: 0")
                busy += 1
                if busy >= 18 {
                    throw BTError.rejected("The camera is busy. Leave its menus or playback, wait a few seconds and try again.")
                }
                try await Task.sleep(nanoseconds: busy < 3 ? 200_000_000 : 1_000_000_000)
                try await launchWiFi()
            }
            return creds
        } catch {
            if currentWake == wake { reset(hard: false) }
            throw error
        }
    }

    /// Stops a wake in progress (its loop was stopped). Its link isn't ready to use anyway.
    func cancelWake() {
        guard currentWake != nil else { return }
        abandonWake(CancellationError())
    }

    /// Stops a pairing in progress (Cancel on the pairing card). Everything it waits for,
    /// Bluetooth powering on included, ends with `CancellationError`.
    func cancelPairing() {
        let waiting = stateWaiters
        stateWaiters.removeAll()
        waiting.forEach { $0.resume(throwing: CancellationError()) }
        reset(hard: false, because: CancellationError())
    }

    /// The camera may switch its Wi-Fi off after a session ends without saying so: ask
    /// for it again on the next wake instead of trusting the last report.
    func forgetAccessPointState() {
        accessPointUp = false
    }

    private func abandonWake(_ error: Error) {
        currentWake = nil
        // Also release a wait for Bluetooth to power on, which has no timer of its own.
        let waiting = stateWaiters
        stateWaiters.removeAll()
        waiting.forEach { $0.resume(throwing: error) }
        reset(hard: false, because: error)
    }

    /// Drops the link. `hard` also replaces the Bluetooth manager, discarding every
    /// cached peripheral and any connection iOS is still trying to make.
    func reset(hard: Bool, because error: Error = BTError.disconnected) {
        if let p = peripheral { central.cancelPeripheralConnection(p) }
        peripheral?.delegate = nil
        peripheral = nil
        characteristics.removeAll()
        isReady = false
        accessPointUp = false
        failEverything(error)
        if hard {
            Log.shared.info("Restarting Bluetooth")
            central.stopScan()
            central.delegate = nil
            stateWaiters.forEach { $0.resume(throwing: BTError.disconnected) }
            stateWaiters.removeAll()
            makeCentral()
        }
    }

    func disconnect() { reset(hard: false) }

    // MARK: Link setup

    private func openLink(to saved: SavedCamera, wake: Int) async throws {
        Log.shared.info("Connecting to \(saved.name) over Bluetooth…")
        onStatus?("Connecting to the camera over Bluetooth…")
        // Fastest path: the peripheral iOS already knows.
        var connected = false
        if let known = central.retrievePeripherals(withIdentifiers: [saved.peripheralID]).first {
            do {
                try await connect(known, timeout: 12)
                connected = true
            } catch let e as BTError where e.isPermanent {
                throw e
            } catch {
                // Cancelled, or this wake was given up (it ran out of time): that's not a failed
                // connect, and a scan now would carry on, and link up, for nobody.
                if error is CancellationError || currentWake != wake { throw error }
                Log.shared.info("Direct Bluetooth connect failed (\(error.localizedDescription)); scanning instead")
            }
        }
        // Otherwise find it by its advertisement. Only the exact camera we paired with
        // counts: matching by name would let any nearby device calling itself "X-M5"
        // receive the pairing token or hand us a Wi-Fi network to join.
        if !connected {
            onStatus?("Looking for the camera over Bluetooth…")
            let (found, _) = try await scan(timeout: 20) { p, _ in p.identifier == saved.peripheralID }
            try await connect(found, timeout: 15)
        }
        stage("Bluetooth connected")
        try await discoverEverything()
        if characteristics[UUIDs.identificationNumber] != nil {
            // Paired the old way (an earlier Downlink), or the number was lost: the camera
            // won't accept a registration now, only right after pairing.
            guard let stored = saved.identificationNumber else { throw BTError.needsRepair }
            _ = try await register(storedID: stored)
        } else if let token = saved.token {
            try await legacyHandshake(token: token)
            await subscribe(UUIDs.legacySubscriptions, required: [])
        }
        // subscribe() stops quietly if the link dropped; don't call a dead link ready.
        guard peripheral != nil else { throw BTError.disconnected }
        isReady = true
        stage("Registered with the camera")
    }

    private func stage(_ what: String) {
        if let onStage { onStage(what) } else { Log.shared.info(what) }
    }

    // MARK: Registration

    /// Fujifilm's registration, run on every connection: read the identification number,
    /// write ours back, give our name, then subscribe in the camera's expected order.
    ///
    /// On the pairing connection ours is the camera's number with byte 3 set to 0x20. Later
    /// it must be that same stored number: echoing what the camera offers then makes it drop
    /// the link and ignore us for a minute or two. Returns the number written.
    private func register(storedID: Data?) async throws -> Data {
        let offered = try await readThroughPairing(UUIDs.identificationNumber)
        guard offered.count == 4 else { throw BTError.rejected("Unexpected pairing reply from the camera.") }
        var ours = offered
        if let storedID, storedID.count == 4 {
            ours = storedID
        } else {
            ours[ours.startIndex + 3] = 0x20
        }
        try await write(UUIDs.identificationNumber, ours, timeout: 15)
        try await write(UUIDs.clientName, Self.clientNameBytes(clientName))
        await subscribe(UUIDs.registrationSubscriptions + UUIDs.liveSubscriptions,
                        required: Set(UUIDs.registrationSubscriptions))
        guard peripheral != nil else { throw BTError.disconnected }
        return ours
    }

    /// The first read of an encrypted value starts iOS's pairing prompt. While it's waiting
    /// for the person, the camera may answer with an authentication error: keep asking.
    private func readThroughPairing(_ uuid: CBUUID) async throws -> Data {
        let deadline = Date().addingTimeInterval(Self.confirmTimeout)
        while true {
            do {
                return try await read(uuid, timeout: Self.confirmTimeout)
            } catch let e as BTError {
                if case .timeout = e {
                    throw BTError.rejected("Pairing wasn't confirmed in time. Start Pairing Registration on the camera again, tap Pair, and confirm on both within 30 seconds.")
                }
                throw e
            } catch {
                guard Self.isAuthError(error), Date() < deadline else { throw error }
                Log.shared.verbose("Waiting for the pairing to be confirmed (\(error.localizedDescription))")
                try await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    private static func isAuthError(_ error: Error) -> Bool {
        if let att = error as? CBATTError {
            return [.insufficientAuthentication, .insufficientEncryption, .insufficientAuthorization,
                    .insufficientEncryptionKeySize].contains(att.code)
        }
        if let cb = error as? CBError { return cb.code == .encryptionTimedOut }
        return false
    }

    /// Fujifilm's app writes the name as UTF-8 plus a NUL, at most 30 bytes in all.
    nonisolated static func clientNameBytes(_ name: String) -> Data {
        var utf8 = Array(name.utf8.prefix(29))
        // Don't cut a character in half.
        while !utf8.isEmpty, String(bytes: utf8, encoding: .utf8) == nil { utf8.removeLast() }
        return Data(utf8 + [0])
    }

    private func legacyHandshake(token: Data) async throws {
        do {
            try await write(UUIDs.pairToken, token, timeout: Self.confirmTimeout)
        } catch let e as BTError {
            if case .timeout = e {
                throw BTError.rejected("The camera wasn't confirmed in time. Start Pairing Registration on the camera again, tap Pair, and press OK on the camera when it asks.")
            }
            throw e
        } catch {
            throw BTError.rejected("The camera rejected this iPhone. Pair again from the camera's Pairing Registration menu.")
        }
        try await write(UUIDs.clientName, Self.clientNameBytes(clientName))
    }

    private func readWiFiCredentials() async throws -> WiFiCredentials {
        let ssid = try await readString(UUIDs.cameraName)
        var password: String?
        if characteristics[UUIDs.password] != nil {
            password = try? await readString(UUIDs.password)
        }
        return WiFiCredentials(ssid: ssid, password: (password?.isEmpty ?? true) ? nil : password)
    }

    private func launchWiFi() async throws {
        // A dropped link has no characteristics either; that's worth a retry, not a "can't".
        guard peripheral != nil else { throw BTError.disconnected }
        guard characteristics[UUIDs.functionLaunch] != nil else {
            throw BTError.rejected("This camera can't start its Wi-Fi from Bluetooth. Start it from the camera's menu instead (Settings → Connection method).")
        }
        let code = Self.wifiForImport
        try await write(UUIDs.functionLaunch, Data([UInt8(code & 0xFF), UInt8(code >> 8)]))
    }

    /// Subscribes one at a time, in order, waiting for the camera to accept each.
    private func subscribe(_ list: [CBUUID], required: Set<CBUUID>) async {
        for uuid in list {
            guard let c = characteristics[uuid], let p = peripheral,
                  c.properties.contains(.notify) || c.properties.contains(.indicate) else {
                if required.contains(uuid) { Log.shared.info("Camera has no \(uuid.uuidString.prefix(8)) to subscribe to") }
                continue
            }
            if let old = subscribeWaiters.removeValue(forKey: uuid) { old.cont.resume(throwing: BTError.timeout("superseded subscribe")) }
            p.setNotifyValue(true, for: c)
            let t = token()
            scheduleTimeout(5) { [weak self] in
                guard let self, let w = self.subscribeWaiters[uuid], w.token == t else { return }
                self.subscribeWaiters[uuid] = nil
                w.cont.resume(throwing: BTError.timeout("subscribing"))
            }
            do {
                try await withCheckedThrowingContinuation { subscribeWaiters[uuid] = Waiter(token: t, cont: $0) }
            } catch {
                Log.shared.info("Subscribe to \(uuid.uuidString.prefix(8)) failed: \(error.localizedDescription)")
                if peripheral == nil { return }
            }
        }
    }

    /// Speed test: turns off the camera's notifications for a while, to see whether its
    /// Bluetooth chatter slows its Wi-Fi. The link itself stays up. Returns what was on, for
    /// `resumeNotifications`.
    func quietNotifications() -> [CBUUID] {
        guard let p = peripheral, p.state == .connected else { return [] }
        let on = characteristics.values.filter(\.isNotifying)
        for c in on { p.setNotifyValue(false, for: c) }
        return on.map(\.uuid)
    }

    func resumeNotifications(_ uuids: [CBUUID]) {
        guard let p = peripheral, p.state == .connected else { return }
        for uuid in uuids {
            if let c = characteristics[uuid], !c.isNotifying { p.setNotifyValue(true, for: c) }
        }
    }

    /// The camera asked for the time: send the phone's clock in UTC plus its time zone.
    private func sendTime() {
        if characteristics[UUIDs.utcAndTimeZone] != nil {
            Log.shared.info("Setting the camera's clock")
            let packet = Self.timePacket(now: Date(), zone: .current)
            Task { try? await write(UUIDs.utcAndTimeZone, packet) }
        } else if characteristics[UUIDs.legacyTime] != nil {
            Log.shared.info("Setting the camera's clock (local time)")
            let packet = Self.localTimePacket(now: Date(), zone: .current)
            Task { try? await write(UUIDs.legacyTime, packet) }
        }
    }

    /// Fujifilm's UTC_AND_TIMEZONE, 12 bytes: UTC year (u16 LE), month, day, hour, minute,
    /// second, the zone's standard offset in hundredths of an hour (i32 LE, +5:30 = 550),
    /// then 1 if daylight saving time is on. Layout from Fuji_Remote and GeoShutter, which
    /// took it from Fujifilm's app.
    ///
    /// The X-M5 takes the fields as UTC and adds the offset: set at 21:15:16 in Manila
    /// (13:15:16 UTC), it stamped a JPEG 21:15:16 +08:00, the right moment.
    nonisolated static func timePacket(now: Date, zone: TimeZone) -> Data {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let dst = zone.isDaylightSavingTime(for: now)
        let standard = zone.secondsFromGMT(for: now) - Int(zone.daylightSavingTimeOffset(for: now))
        let hundredths = Int32((Double(standard) * 100 / 3600).rounded())
        let o = UInt32(bitPattern: hundredths)
        var bytes = dateBytes(now, in: utc)
        bytes += [UInt8(o & 0xFF), UInt8((o >> 8) & 0xFF), UInt8((o >> 16) & 0xFF), UInt8(o >> 24)]
        bytes.append(dst ? 1 : 0)
        return Data(bytes)
    }

    /// Fujifilm's older DATE_TIME, 7 bytes: the phone's local year (u16 LE), month, day, hour,
    /// minute and second, with no zone. Only for bodies without UTC_AND_TIMEZONE.
    nonisolated static func localTimePacket(now: Date, zone: TimeZone) -> Data {
        var local = Calendar(identifier: .gregorian)
        local.timeZone = zone
        return Data(dateBytes(now, in: local))
    }

    private nonisolated static func dateBytes(_ date: Date, in calendar: Calendar) -> [UInt8] {
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = UInt16(c.year ?? 2026)
        return [UInt8(year & 0xFF), UInt8(year >> 8), UInt8(c.month ?? 1), UInt8(c.day ?? 1),
                UInt8(c.hour ?? 0), UInt8(c.minute ?? 0), UInt8(c.second ?? 0)]
    }

    nonisolated static func u16(_ d: Data) -> UInt16? {
        guard d.count >= 2 else { return d.first.map(UInt16.init) }
        return UInt16(d[d.startIndex]) | UInt16(d[d.startIndex + 1]) << 8
    }

    /// The next notification on `uuid`: one already queued, or one within `timeout`.
    /// Nil if none arrives in time.
    private func nextNotification(_ uuid: CBUUID, timeout: TimeInterval) async throws -> Data? {
        if var queued = notifications[uuid], !queued.isEmpty {
            let first = queued.removeFirst()
            notifications[uuid] = queued
            return first
        }
        guard peripheral != nil else { throw BTError.disconnected }
        if let old = notificationWaiters.removeValue(forKey: uuid) { old.cont.resume(returning: nil) }
        let t = token()
        scheduleTimeout(timeout) { [weak self] in
            guard let self, let w = self.notificationWaiters[uuid], w.token == t else { return }
            self.notificationWaiters[uuid] = nil
            w.cont.resume(returning: nil)
        }
        return try await withCheckedThrowingContinuation { notificationWaiters[uuid] = Waiter(token: t, cont: $0) }
    }

    private func handleNotification(_ uuid: CBUUID, _ value: Data) {
        let hex = value.map { String(format: "%02x", $0) }.joined()
        if uuid == UUIDs.password {
            Log.shared.verbose("Camera BT notify \(uuid.uuidString.prefix(8))")
        } else {
            Log.shared.verbose("Camera BT notify \(uuid.uuidString.prefix(8)): \(hex)")
        }
        if uuid == UUIDs.dateSyncState, Self.u16(value) == 1 { sendTime() }
        if uuid == UUIDs.apState, let s = Self.u16(value) {
            accessPointUp = (s & 0x7FFF) == 1
            onWiFiState?((s & 0x7FFF) != 0)
        }
        if let w = notificationWaiters.removeValue(forKey: uuid) {
            w.cont.resume(returning: value)
        } else if uuid == UUIDs.apState {
            notifications[uuid, default: []].append(value)
        }
    }

    // MARK: Primitives

    private func waitUntilPoweredOn() async throws {
        switch central.state {
        case .poweredOn: return
        case .unauthorized: throw BTError.unauthorized
        case .unsupported: throw BTError.unsupported
        case .poweredOff: throw BTError.off
        default:
            try await withCheckedThrowingContinuation { stateWaiters.append($0) }
        }
    }

    private func scan(timeout: TimeInterval, match: @escaping (CBPeripheral, Data) -> Bool) async throws -> (CBPeripheral, Data) {
        if let old = scanWaiter { scanWaiter = nil; old.cont.resume(throwing: BTError.timeout("superseded scan")) }
        scanMatch = match
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        Log.shared.info("Looking for the camera over Bluetooth…")
        let t = token()
        scheduleTimeout(timeout) { [weak self] in
            guard let self, let w = self.scanWaiter, w.token == t else { return }
            self.scanWaiter = nil
            self.central.stopScan()
            w.cont.resume(throwing: BTError.notFound)
        }
        return try await withCheckedThrowingContinuation { scanWaiter = Waiter(token: t, cont: $0) }
    }

    private func connect(_ p: CBPeripheral, timeout: TimeInterval) async throws {
        if let old = peripheral, old !== p { central.cancelPeripheralConnection(old) }
        // After a reset the old link may still be closing. Let it finish, or its late
        // "disconnected" would land on this new attempt.
        for _ in 0..<20 where p.state == .disconnecting {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        peripheral = p
        p.delegate = self
        characteristics.removeAll()
        isReady = false
        if let old = connectWaiter { connectWaiter = nil; old.cont.resume(throwing: BTError.timeout("superseded connect")) }
        central.connect(p)
        let t = token()
        scheduleTimeout(timeout) { [weak self] in
            guard let self, let w = self.connectWaiter, w.token == t else { return }
            self.connectWaiter = nil
            // Without this iOS keeps trying in the background and the next attempt
            // collides with it.
            self.central.cancelPeripheralConnection(p)
            // Forget it too, or the late "disconnected" from this cancel fails the scan
            // that follows (it did, twice, in field logs).
            if self.peripheral === p {
                self.peripheral = nil
                self.characteristics.removeAll()
            }
            w.cont.resume(throwing: BTError.timeout("connecting over Bluetooth (is the camera on?)"))
        }
        try await withCheckedThrowingContinuation { connectWaiter = Waiter(token: t, cont: $0) }
    }

    private func discoverEverything() async throws {
        guard let p = peripheral else { throw BTError.disconnected }
        servicesLeft = 0
        if let old = discoveryWaiter { discoveryWaiter = nil; old.cont.resume(throwing: BTError.timeout("superseded discovery")) }
        p.discoverServices(nil)
        let t = token()
        scheduleTimeout(20) { [weak self] in
            guard let self, let w = self.discoveryWaiter, w.token == t else { return }
            self.discoveryWaiter = nil
            w.cont.resume(throwing: BTError.timeout("reading the camera's Bluetooth services"))
        }
        try await withCheckedThrowingContinuation { discoveryWaiter = Waiter(token: t, cont: $0) }
    }

    private func read(_ uuid: CBUUID, timeout: TimeInterval = 10) async throws -> Data {
        guard let p = peripheral, let c = characteristics[uuid] else { throw BTError.missing(uuid.uuidString) }
        if let old = readWaiters.removeValue(forKey: uuid) { old.cont.resume(throwing: BTError.timeout("superseded read")) }
        p.readValue(for: c)
        let t = token()
        scheduleTimeout(timeout) { [weak self] in
            guard let self, let w = self.readWaiters[uuid], w.token == t else { return }
            self.readWaiters[uuid] = nil
            w.cont.resume(throwing: BTError.timeout("reading from the camera"))
        }
        return try await withCheckedThrowingContinuation { readWaiters[uuid] = Waiter(token: t, cont: $0) }
    }

    private func readString(_ uuid: CBUUID) async throws -> String {
        let data = try await read(uuid)
        let trimmed = data.prefix { $0 != 0 }
        return String(decoding: trimmed, as: UTF8.self)
    }

    private func write(_ uuid: CBUUID, _ value: Data, timeout: TimeInterval = 10) async throws {
        guard let p = peripheral, let c = characteristics[uuid] else { throw BTError.missing(uuid.uuidString) }
        if !c.properties.contains(.write) {
            p.writeValue(value, for: c, type: .withoutResponse)
            return
        }
        if let old = writeWaiters.removeValue(forKey: uuid) { old.cont.resume(throwing: BTError.timeout("superseded write")) }
        p.writeValue(value, for: c, type: .withResponse)
        let t = token()
        scheduleTimeout(timeout) { [weak self] in
            guard let self, let w = self.writeWaiters[uuid], w.token == t else { return }
            self.writeWaiters[uuid] = nil
            w.cont.resume(throwing: BTError.timeout("writing to the camera"))
        }
        try await withCheckedThrowingContinuation { writeWaiters[uuid] = Waiter(token: t, cont: $0) }
    }

    private func scheduleTimeout(_ seconds: TimeInterval, _ body: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { MainActor.assumeIsolated { body() } }
    }

    private func failEverything(_ error: Error) {
        if let w = scanWaiter { scanWaiter = nil; central.stopScan(); w.cont.resume(throwing: error) }
        connectWaiter?.cont.resume(throwing: error); connectWaiter = nil
        discoveryWaiter?.cont.resume(throwing: error); discoveryWaiter = nil
        let reads = readWaiters.values; readWaiters.removeAll()
        reads.forEach { $0.cont.resume(throwing: error) }
        let writes = writeWaiters.values; writeWaiters.removeAll()
        writes.forEach { $0.cont.resume(throwing: error) }
        let subs = subscribeWaiters.values; subscribeWaiters.removeAll()
        subs.forEach { $0.cont.resume(throwing: error) }
        let waits = notificationWaiters.values; notificationWaiters.removeAll()
        waits.forEach { $0.cont.resume(throwing: error) }
        notifications.removeAll()
    }

    /// Turns the one CoreBluetooth error that needs the person's help into a clear message.
    fileprivate static func translate(_ error: Error?) -> Error {
        guard let error else { return BTError.disconnected }
        if let cb = error as? CBError, cb.code == .peerRemovedPairingInformation { return BTError.forgotten }
        return error
    }
}

extension BluetoothLink: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated {
            guard central === self.central else { return }
            let waiters = stateWaiters
            switch central.state {
            case .poweredOn:
                stateWaiters.removeAll()
                waiters.forEach { $0.resume() }
                onPoweredOn?()
            case .poweredOff, .unauthorized, .unsupported, .resetting:
                // Every CBPeripheral is invalid after this; start from scratch next time.
                let err: BTError = central.state == .unauthorized ? .unauthorized : central.state == .unsupported ? .unsupported : .off
                if central.state != .resetting {
                    stateWaiters.removeAll()
                    waiters.forEach { $0.resume(throwing: err) }
                }
                let wasReady = isReady || peripheral != nil
                peripheral = nil
                characteristics.removeAll()
                isReady = false
                failEverything(err)
                if wasReady { onDisconnect?() }
            default: break
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        MainActor.assumeIsolated {
            guard central === self.central,
                  let mfg = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
                  mfg.count >= 2, Array(mfg.prefix(2)) == BluetoothLink.fujifilmCompanyID else { return }
            guard let w = scanWaiter, scanMatch?(peripheral, mfg) ?? true else { return }
            scanWaiter = nil
            central.stopScan()
            w.cont.resume(returning: (peripheral, mfg))
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        MainActor.assumeIsolated {
            guard central === self.central, peripheral === self.peripheral else { return }
            Log.shared.verbose("Bluetooth connected")
            connectWaiter?.cont.resume(); connectWaiter = nil
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            guard central === self.central, peripheral === self.peripheral else { return }
            Log.shared.verbose("Bluetooth connect failed \(error.map { "(\($0.localizedDescription))" } ?? "")")
            isReady = false
            connectWaiter?.cont.resume(throwing: BluetoothLink.translate(error)); connectWaiter = nil
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            guard central === self.central, peripheral === self.peripheral else { return }
            Log.shared.verbose("Bluetooth disconnected \(error.map { "(\($0.localizedDescription))" } ?? "")")
            let wasReady = isReady
            isReady = false
            accessPointUp = false
            characteristics.removeAll()
            self.peripheral = nil
            failEverything(BluetoothLink.translate(error))
            if wasReady { onDisconnect?() }
        }
    }
}

extension BluetoothLink: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        MainActor.assumeIsolated {
            guard peripheral === self.peripheral else { return }
            let services = peripheral.services ?? []
            if let error { discoveryWaiter?.cont.resume(throwing: BluetoothLink.translate(error)); discoveryWaiter = nil; return }
            // Add, not set: a second round (after the camera updates its services) must
            // finish too before discovery counts as done.
            servicesLeft += services.count
            if servicesLeft <= 0 { servicesLeft = 0; discoveryWaiter?.cont.resume(); discoveryWaiter = nil }
            for s in services { peripheral.discoverCharacteristics(nil, for: s) }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        MainActor.assumeIsolated {
            guard peripheral === self.peripheral else { return }
            for c in service.characteristics ?? [] { characteristics[c.uuid] = c }
            servicesLeft -= 1
            if servicesLeft <= 0 {
                servicesLeft = 0
                Log.shared.verbose("Discovered \(characteristics.count) Bluetooth characteristics")
                discoveryWaiter?.cont.resume(); discoveryWaiter = nil
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        MainActor.assumeIsolated {
            // The camera rearranges its services right after connecting (the X-M5 does this
            // at the start of pairing). Not a failure: forget the stale characteristics and
            // read the services again. A discovery in progress simply finishes afterwards.
            guard peripheral === self.peripheral else { return }
            Log.shared.verbose("Camera updated its Bluetooth services; reading them again")
            let stale = Set(invalidatedServices.flatMap { $0.characteristics ?? [] }.map(\.uuid))
            for uuid in stale { characteristics[uuid] = nil }
            peripheral.discoverServices(nil)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated {
            guard peripheral === self.peripheral else { return }
            let uuid = characteristic.uuid
            if let w = readWaiters.removeValue(forKey: uuid) {
                if let error { w.cont.resume(throwing: BluetoothLink.translate(error)) } else { w.cont.resume(returning: characteristic.value ?? Data()) }
                return
            }
            // Unsolicited: a notification or indication.
            guard error == nil else { return }
            handleNotification(uuid, characteristic.value ?? Data())
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated {
            guard peripheral === self.peripheral else { return }
            let id = characteristic.uuid.uuidString.prefix(8)
            let waiter = subscribeWaiters.removeValue(forKey: characteristic.uuid)
            if let error {
                Log.shared.info("Camera refused notifications on \(id): \(error.localizedDescription)")
                waiter?.cont.resume(throwing: BluetoothLink.translate(error))
            } else {
                Log.shared.verbose("Notifications \(characteristic.isNotifying ? "on" : "off") for \(id)")
                waiter?.cont.resume()
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated {
            guard peripheral === self.peripheral, let w = writeWaiters.removeValue(forKey: characteristic.uuid) else { return }
            if let error { w.cont.resume(throwing: BluetoothLink.translate(error)) } else { w.cont.resume() }
        }
    }
}

/// What to do when the camera says nothing after being asked to start its Wi-Fi. Kept apart
/// from the link so it can be tested without a camera.
enum WiFiLaunch {
    /// Requests in a row the camera may ignore before the link is replaced.
    static let maxLaunches = 3

    enum Next: Equatable {
        /// Send the request again on the same link.
        case askAgain
        /// The camera can't report its Wi-Fi state: assume it's coming up.
        case joinAnyway
        /// Wake it again over a fresh Bluetooth link.
        case giveUp
    }

    /// `launches`: requests sent so far. `hearsState`: notifications on the Wi-Fi state are on,
    /// so silence means the request was ignored rather than unreported.
    static func afterSilence(launches: Int, hearsState: Bool) -> Next {
        guard hearsState else { return .joinAnyway }
        return launches < maxLaunches ? .askAgain : .giveUp
    }
}
