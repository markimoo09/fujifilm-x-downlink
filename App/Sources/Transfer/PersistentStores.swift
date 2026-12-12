import Foundation

/// Which files have already been saved to Photos, so reconnecting or transferring
/// again never creates duplicates. Keyed by camera name + file identity.
final class TransferLedger: @unchecked Sendable {
    static let shared = TransferLedger()

    private struct Stored: Codable {
        var keys: Set<String> = []
        var lastTransfer: [String: Date] = [:]
    }

    private let lock = NSLock()
    private var stored: Stored
    private let url: URL

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("transfer-ledger.json")
        stored = (try? JSONDecoder().decode(Stored.self, from: Data(contentsOf: url))) ?? Stored()
    }

    private func key(camera: String, object: CameraObject) -> String { "\(camera)|\(object.stableKey)" }

    func contains(camera: String, object: CameraObject) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return stored.keys.contains(key(camera: camera, object: object))
    }

    func record(camera: String, object: CameraObject) {
        lock.lock()
        stored.keys.insert(key(camera: camera, object: object))
        stored.lastTransfer[camera] = Date()
        let snapshot = stored
        lock.unlock()
        save(snapshot)
    }

    /// When the last transfer from this camera finished, for "Since last transfer".
    func lastTransfer(camera: String) -> Date? {
        lock.lock(); defer { lock.unlock() }
        return stored.lastTransfer[camera]
    }

    func reset() {
        lock.lock()
        stored = Stored()
        let snapshot = stored
        lock.unlock()
        save(snapshot)
    }

    var count: Int { lock.lock(); defer { lock.unlock() }; return stored.keys.count }

    private func save(_ s: Stored) {
        if let data = try? JSONEncoder().encode(s) { try? data.write(to: url, options: .atomic) }
    }
}

/// Star ratings already read from the camera, so reconnecting doesn't re-read headers.
final class RatingCache: @unchecked Sendable {
    static let shared = RatingCache()

    private let lock = NSLock()
    private var ratings: [String: Int]
    private let url: URL
    private var dirty = false

    private init() {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        url = dir.appendingPathComponent("ratings.json")
        ratings = (try? JSONDecoder().decode([String: Int].self, from: Data(contentsOf: url))) ?? [:]
    }

    func rating(camera: String, object: CameraObject) -> Int? {
        lock.lock(); defer { lock.unlock() }
        return ratings["\(camera)|\(object.stableKey)"]
    }

    func set(_ rating: Int, camera: String, object: CameraObject) {
        lock.lock()
        ratings["\(camera)|\(object.stableKey)"] = rating
        dirty = true
        lock.unlock()
    }

    func flush() {
        lock.lock()
        guard dirty else { lock.unlock(); return }
        dirty = false
        let snapshot = ratings
        lock.unlock()
        if let data = try? JSONEncoder().encode(snapshot) { try? data.write(to: url, options: .atomic) }
    }
}
