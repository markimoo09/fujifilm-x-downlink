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
}

enum SavedCameraStore {
    private static let key = "darkslide.savedCamera.v1"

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
/// This is a Swift port of libfuji's bluetooth.c (itself derived from furble), using
/// the same GATT services and the same order of operations.
@MainActor
final class BluetoothLink: NSObject {
    enum BTError: LocalizedError {
        case off, unauthorized, unsupported, timeout(String), notFound, disconnected, missing(String), rejected(String)

        var errorDescription: String? {
            switch self {
            case .off: return "Bluetooth is turned off on this iPhone."
            case .unauthorized: return "Darkslide isn't allowed to use Bluetooth. Turn it on in Settings → Darkslide."
            case .unsupported: return "This iPhone doesn't support Bluetooth LE."
            case .timeout(let what): return "Timed out \(what)."
            case .notFound: return "Couldn't find the camera. Make sure it's on and in pairing mode."
            case .disconnected: return "The camera's Bluetooth disconnected."
            case .missing(let what): return "The camera didn't offer \(what)."
            case .rejected(let why): return why
            }
        }
    }

    struct WiFiCredentials: Equatable {
        var ssid: String
        var password: String?
    }

    // GATT UUIDs (from libfuji/lib/bluetooth.c)
    private enum UUIDs {
        static let pairService = CBUUID(string: "91f1de68-dff6-466e-8b65-ff13b0f16fb8")
        static let pairToken = CBUUID(string: "aba356eb-9633-4e60-b73f-f52516dbd671")
        static let clientName = CBUUID(string: "85b9163e-62d1-49ff-a6f5-054b4630d4a1")
        static let securePairService = CBUUID(string: "123d8f06-62a1-4935-9322-833c531ee225")
        static let secureStatus = CBUUID(string: "f557d96b-8284-4667-8793-b971c1deca2a")
        static let ssid = CBUUID(string: "bf6dc9cf-3606-4ec9-a4c8-d77576e93ea4")
        static let password = CBUUID(string: "e809256a-915c-4967-92e8-53b7d4cad213")
        static let wifiReady = CBUUID(string: "82a9f452-c5ce-4ef5-8203-3fc9a47f8171") // NOT9
        static let ind1 = CBUUID(string: "a68e3f66-0fcc-4395-8d4c-aa980b5877fa")
        static let timeRequest = CBUUID(string: "f9150137-5d40-4801-a8dc-f7fc5b01da50") // NOT1
        static let timeWrite = CBUUID(string: "b9bfd37f-ccad-4d36-a1ee-018e792b3edf")
        static let shutter = CBUUID(string: "7fcf49c6-4ff0-4777-a03d-1a79166af7a8")
        static let wifiTrigger = CBUUID(string: "600655e6-3637-42f1-8fb2-44efc5c63b13")
        static let deviceName = CBUUID(string: "2A00")

        /// Characteristics libfuji subscribes to on secure (newer) bodies.
        static let secureSubscriptions: [CBUUID] = [
            "a68e3f66-0fcc-4395-8d4c-aa980b5877fa", "bd17ba04-b76b-4892-a545-b73ba1f74dae",
            "f9150137-5d40-4801-a8dc-f7fc5b01da50", "ad06c7b7-f41a-46f4-a29a-712055319122",
            "7170fd5a-56d9-4c19-b043-7a7047d8e1a0", "bf6dc9cf-3606-4ec9-a4c8-d77576e93ea4",
            "75823784-fbb7-4b71-abae-cd9a34072e3c", "e6692c5c-b7cd-44f4-95fc-eda07ce32560",
            "aab609c4-94dd-4d89-bc60-665d5090b828", "2a125640-706d-4dd1-b420-c0f4ab93c361",
            "82a9f452-c5ce-4ef5-8203-3fc9a47f8171", "deef7187-3f43-4364-9e22-11a8c8a15951",
            "c95d91ae-b247-4d6d-8661-7dd5d6a0f85b",
        ].map { CBUUID(string: $0) }

        /// And on legacy (older) bodies.
        static let legacySubscriptions: [CBUUID] = [
            "bf6dc9cf-3606-4ec9-a4c8-d77576e93ea4", "a68e3f66-0fcc-4395-8d4c-aa980b5877fa",
            "bd17ba04-b76b-4892-a545-b73ba1f74dae", "f9150137-5d40-4801-a8dc-f7fc5b01da50",
            "ad06c7b7-f41a-46f4-a29a-712055319122", "049ec406-ef75-4205-a390-08fe209c51f0",
        ].map { CBUUID(string: $0) }
    }

    private static let fujifilmCompanyID: [UInt8] = [0xD8, 0x04]

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var characteristics: [CBUUID: CBCharacteristic] = [:]

    private var stateWaiters: [CheckedContinuation<Void, Error>] = []
    private var scanWaiter: CheckedContinuation<(CBPeripheral, Data), Error>?
    private var requireToken = false
    private var connectWaiter: CheckedContinuation<Void, Error>?
    private var discoveryWaiter: CheckedContinuation<Void, Error>?
    private var servicesLeft = 0
    private var readWaiters: [CBUUID: CheckedContinuation<Data, Error>] = [:]
    private var writeWaiters: [CBUUID: CheckedContinuation<Void, Error>] = [:]
    private var notifyWaiters: [CBUUID: CheckedContinuation<Data, Error>] = [:]

    var clientName = "Darkslide"
    /// Called when the camera's Bluetooth link drops.
    var onDisconnect: (() -> Void)?

    private(set) var isConnected = false

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: true])
    }

    // MARK: Public flow

    /// First-time pairing. The camera must be in "Pairing Registration" mode.
    func pair() async throws -> SavedCamera {
        try await waitUntilPoweredOn()
        let (found, mfg) = try await scan(requireToken: true, timeout: 45)
        Log.shared.info("Found camera over Bluetooth: \(found.name ?? "unnamed")")
        let token = mfg.count >= 7 ? mfg.subdata(in: 3..<7) : nil
        try await connect(found, timeout: 20)
        try await discoverEverything()

        let secure = characteristics[UUIDs.pairToken] == nil
        if secure {
            try await secureHandshake()
        } else {
            guard let token else { throw BTError.rejected("The camera isn't in pairing mode. On the camera, start Pairing Registration and try again.") }
            try await legacyHandshake(token: token)
        }

        let creds = try await readWiFiCredentials()
        let name = (try? await readString(UUIDs.deviceName)) ?? found.name ?? "Fujifilm camera"
        await subscribeAll(secure: secure)

        let saved = SavedCamera(peripheralID: found.identifier, name: name, token: token, ssid: creds.ssid, password: creds.password, securePairing: secure)
        SavedCameraStore.save(saved)
        Log.shared.info("Paired with \(name)")
        return saved
    }

    /// Reconnects to an already-paired camera (if needed) and asks it to start Wi-Fi.
    /// Returns the network to join.
    func wakeWiFi(for saved: SavedCamera) async throws -> WiFiCredentials {
        try await waitUntilPoweredOn()
        if !isConnected {
            guard let p = central.retrievePeripherals(withIdentifiers: [saved.peripheralID]).first else {
                throw BTError.notFound
            }
            Log.shared.info("Connecting to \(saved.name) over Bluetooth…")
            try await connect(p, timeout: 30)
            try await discoverEverything()
            if saved.securePairing {
                try await secureHandshake()
            } else if let token = saved.token {
                try await legacyHandshake(token: token)
            }
            await subscribeAll(secure: saved.securePairing)
        }

        let creds = (try? await readWiFiCredentials()) ?? WiFiCredentials(ssid: saved.ssid ?? "", password: saved.password)
        if creds.ssid != saved.ssid || creds.password != saved.password {
            var updated = saved
            updated.ssid = creds.ssid
            updated.password = creds.password
            SavedCameraStore.save(updated)
        }

        Log.shared.info("Asking the camera to turn on Wi-Fi…")
        // X App releases the shutter first, probably in case it got stuck.
        try? await write(UUIDs.shutter, Data([0x01, 0x00]))
        try? await write(UUIDs.shutter, Data([0x00, 0x00]))
        try await Task.sleep(nanoseconds: 1_000_000_000)
        try await write(UUIDs.wifiTrigger, Data([0x04, 0x00]))

        // The camera reports 01 on NOT9 once its access point is up.
        var ready = false
        for _ in 0..<10 {
            if let v = try? await read(UUIDs.wifiReady), v.first == 0x01 { ready = true; break }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        if !ready {
            Log.shared.info("Camera didn't confirm Wi-Fi yet; trying to connect anyway.")
        }
        return creds
    }

    func disconnect() {
        if let p = peripheral { central.cancelPeripheralConnection(p) }
    }

    // MARK: Handshakes

    private func legacyHandshake(token: Data) async throws {
        do {
            try await write(UUIDs.pairToken, token)
        } catch {
            throw BTError.rejected("The camera rejected this iPhone. Pair again from the camera's Pairing Registration menu.")
        }
        try await write(UUIDs.clientName, Data(clientName.utf8))
    }

    private func secureHandshake() async throws {
        // Reading this characteristic makes iOS show its Bluetooth pairing prompt the first time.
        var status = try await read(UUIDs.secureStatus, timeout: 60)
        guard status.count == 4 else { throw BTError.rejected("Unexpected pairing reply from the camera.") }
        status[3] = 0x20
        try await write(UUIDs.secureStatus, status)
        try await write(UUIDs.clientName, Data(clientName.utf8))
    }

    private func readWiFiCredentials() async throws -> WiFiCredentials {
        let ssid = try await readString(UUIDs.ssid)
        var password: String?
        if characteristics[UUIDs.password] != nil {
            password = try? await readString(UUIDs.password)
        }
        return WiFiCredentials(ssid: ssid, password: (password?.isEmpty ?? true) ? nil : password)
    }

    private func subscribeAll(secure: Bool) async {
        let list = secure ? UUIDs.secureSubscriptions : UUIDs.legacySubscriptions
        for uuid in list {
            guard let c = characteristics[uuid], let p = peripheral,
                  c.properties.contains(.notify) || c.properties.contains(.indicate) else { continue }
            p.setNotifyValue(true, for: c)
        }
    }

    private func sendTime() {
        let now = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: Date())
        let year = UInt16(now.year ?? 2026)
        let bytes: [UInt8] = [UInt8(year & 0xFF), UInt8(year >> 8), UInt8(now.month ?? 1), UInt8(now.day ?? 1),
                              UInt8(now.hour ?? 0), UInt8(now.minute ?? 0), UInt8(now.second ?? 0)]
        Task { try? await write(UUIDs.timeWrite, Data(bytes)) }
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

    private func scan(requireToken: Bool, timeout: TimeInterval) async throws -> (CBPeripheral, Data) {
        self.requireToken = requireToken
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        Log.shared.info("Looking for the camera over Bluetooth…")
        scheduleTimeout(timeout) { [weak self] in
            guard let self, let w = self.scanWaiter else { return }
            self.scanWaiter = nil
            self.central.stopScan()
            w.resume(throwing: BTError.notFound)
        }
        return try await withCheckedThrowingContinuation { scanWaiter = $0 }
    }

    private func connect(_ p: CBPeripheral, timeout: TimeInterval) async throws {
        peripheral = p
        p.delegate = self
        characteristics.removeAll()
        central.connect(p)
        scheduleTimeout(timeout) { [weak self] in
            guard let self, let w = self.connectWaiter else { return }
            self.connectWaiter = nil
            self.central.cancelPeripheralConnection(p)
            w.resume(throwing: BTError.timeout("connecting over Bluetooth (is the camera on?)"))
        }
        try await withCheckedThrowingContinuation { connectWaiter = $0 }
    }

    private func discoverEverything() async throws {
        guard let p = peripheral else { throw BTError.disconnected }
        p.discoverServices(nil)
        scheduleTimeout(20) { [weak self] in
            guard let self, let w = self.discoveryWaiter else { return }
            self.discoveryWaiter = nil
            w.resume(throwing: BTError.timeout("reading the camera's Bluetooth services"))
        }
        try await withCheckedThrowingContinuation { discoveryWaiter = $0 }
    }

    private func read(_ uuid: CBUUID, timeout: TimeInterval = 10) async throws -> Data {
        guard let p = peripheral, let c = characteristics[uuid] else { throw BTError.missing(uuid.uuidString) }
        if let old = readWaiters.removeValue(forKey: uuid) { old.resume(throwing: BTError.timeout("superseded read")) }
        p.readValue(for: c)
        scheduleTimeout(timeout) { [weak self] in
            guard let self, let w = self.readWaiters.removeValue(forKey: uuid) else { return }
            w.resume(throwing: BTError.timeout("reading from the camera"))
        }
        return try await withCheckedThrowingContinuation { readWaiters[uuid] = $0 }
    }

    private func readString(_ uuid: CBUUID) async throws -> String {
        let data = try await read(uuid)
        let trimmed = data.prefix { $0 != 0 }
        return String(decoding: trimmed, as: UTF8.self)
    }

    private func write(_ uuid: CBUUID, _ value: Data) async throws {
        guard let p = peripheral, let c = characteristics[uuid] else { throw BTError.missing(uuid.uuidString) }
        if !c.properties.contains(.write) {
            p.writeValue(value, for: c, type: .withoutResponse)
            return
        }
        if let old = writeWaiters.removeValue(forKey: uuid) { old.resume(throwing: BTError.timeout("superseded write")) }
        p.writeValue(value, for: c, type: .withResponse)
        scheduleTimeout(10) { [weak self] in
            guard let self, let w = self.writeWaiters.removeValue(forKey: uuid) else { return }
            w.resume(throwing: BTError.timeout("writing to the camera"))
        }
        try await withCheckedThrowingContinuation { writeWaiters[uuid] = $0 }
    }

    private func scheduleTimeout(_ seconds: TimeInterval, _ body: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { MainActor.assumeIsolated { body() } }
    }

    private func failEverything(_ error: Error) {
        connectWaiter?.resume(throwing: error); connectWaiter = nil
        discoveryWaiter?.resume(throwing: error); discoveryWaiter = nil
        for (_, w) in readWaiters { w.resume(throwing: error) }
        readWaiters.removeAll()
        for (_, w) in writeWaiters { w.resume(throwing: error) }
        writeWaiters.removeAll()
        for (_, w) in notifyWaiters { w.resume(throwing: error) }
        notifyWaiters.removeAll()
    }
}

extension BluetoothLink: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated {
            let waiters = stateWaiters
            switch central.state {
            case .poweredOn:
                stateWaiters.removeAll()
                waiters.forEach { $0.resume() }
            case .poweredOff, .unauthorized, .unsupported:
                stateWaiters.removeAll()
                let err: BTError = central.state == .unauthorized ? .unauthorized : central.state == .unsupported ? .unsupported : .off
                waiters.forEach { $0.resume(throwing: err) }
                if central.state == .poweredOff { isConnected = false; failEverything(err) }
            default: break
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        MainActor.assumeIsolated {
            guard let mfg = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
                  mfg.count >= 2, Array(mfg.prefix(2)) == BluetoothLink.fujifilmCompanyID else { return }
            if requireToken && mfg.count < 7 {
                Log.shared.verbose("Saw a Fujifilm camera that isn't in pairing mode (\(peripheral.name ?? "?"))")
                return
            }
            guard let w = scanWaiter else { return }
            scanWaiter = nil
            central.stopScan()
            w.resume(returning: (peripheral, mfg))
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        MainActor.assumeIsolated {
            isConnected = true
            Log.shared.verbose("Bluetooth connected")
            connectWaiter?.resume(); connectWaiter = nil
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            isConnected = false
            connectWaiter?.resume(throwing: error ?? BTError.disconnected); connectWaiter = nil
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            isConnected = false
            Log.shared.verbose("Bluetooth disconnected \(error.map { "(\($0.localizedDescription))" } ?? "")")
            failEverything(BTError.disconnected)
            onDisconnect?()
        }
    }
}

extension BluetoothLink: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        MainActor.assumeIsolated {
            let services = peripheral.services ?? []
            if let error { discoveryWaiter?.resume(throwing: error); discoveryWaiter = nil; return }
            servicesLeft = services.count
            if services.isEmpty { discoveryWaiter?.resume(); discoveryWaiter = nil }
            for s in services { peripheral.discoverCharacteristics(nil, for: s) }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        MainActor.assumeIsolated {
            for c in service.characteristics ?? [] { characteristics[c.uuid] = c }
            servicesLeft -= 1
            if servicesLeft <= 0 {
                Log.shared.verbose("Discovered \(characteristics.count) Bluetooth characteristics")
                discoveryWaiter?.resume(); discoveryWaiter = nil
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated {
            let uuid = characteristic.uuid
            if let w = readWaiters.removeValue(forKey: uuid) {
                if let error { w.resume(throwing: error) } else { w.resume(returning: characteristic.value ?? Data()) }
                return
            }
            // Unsolicited: a notification or indication.
            if uuid == UUIDs.timeRequest { sendTime() }
            if let w = notifyWaiters.removeValue(forKey: uuid) { w.resume(returning: characteristic.value ?? Data()) }
            Log.shared.verbose("Camera BT notify \(uuid.uuidString.prefix(8)): \(characteristic.value?.map { String(format: "%02x", $0) }.joined() ?? "")")
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated {
            guard let w = writeWaiters.removeValue(forKey: characteristic.uuid) else { return }
            if let error { w.resume(throwing: error) } else { w.resume() }
        }
    }
}
