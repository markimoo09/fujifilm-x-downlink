import Foundation

/// One queue for cache files written in the background, so writes to the same file land
/// in the order they were made (an older snapshot never overwrites a newer one).
let cacheWriteQueue = DispatchQueue(label: "downlink.cache-writes", qos: .utility)

/// Which files have already been saved to Photos, so reconnecting or transferring
/// again never creates duplicates. Keyed by camera name + file identity.
final class TransferLedger: @unchecked Sendable {
    static let shared = TransferLedger()

    struct Stored: Codable {
        /// Every photo with a copy on this iPhone, whatever its size.
        var keys: Set<String> = []
        var lastTransfer: [String: Date] = [:]
        /// The ones whose copy here is only the camera's smaller one (see `insert(_:size:)`).
        /// Optional so ledgers written before there was a choice still decode.
        var smaller: Set<String>?
    }

    private let lock = NSLock()
    private var stored: Stored
    private let url: URL

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("transfer-ledger.json")
        stored = (try? JSONDecoder().decode(Stored.self, from: Data(contentsOf: url))) ?? Stored()
        // Keys saved while the size was part of a photo's identity.
        let migrated = Set(stored.keys.map(CameraObject.keyWithoutSize))
        if migrated != stored.keys {
            stored.keys = migrated
            save(stored)
        }
    }

    private func key(camera: String, object: CameraObject) -> String { "\(camera)|\(object.stableKey)" }

    /// True if any copy of the photo is on this iPhone, original or smaller.
    func contains(camera: String, object: CameraObject) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return stored.keys.contains(key(camera: camera, object: object))
    }

    /// Which copy of the photo is on this iPhone, or nil if none.
    func copy(camera: String, object: CameraObject) -> TransferSize? {
        lock.lock(); defer { lock.unlock() }
        return stored.copy(of: key(camera: camera, object: object))
    }

    func record(camera: String, object: CameraObject, size: TransferSize = .original) {
        lock.lock()
        stored.insert(key(camera: camera, object: object), size: size)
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
        let saved = (try? JSONDecoder().decode([String: Int].self, from: Data(contentsOf: url))) ?? [:]
        // Keys saved while the size was part of a photo's identity.
        ratings = Dictionary(saved.map { (CameraObject.keyWithoutSize($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
        dirty = ratings.count != saved.count || ratings.keys.contains { saved[$0] == nil }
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
        let url = url
        cacheWriteQueue.async {
            if let data = try? JSONEncoder().encode(snapshot) { try? data.write(to: url, options: .atomic) }
        }
    }
}

/// File details (name, size, date) from earlier connections, per camera, so reconnecting
/// doesn't ask the camera about every photo again. Checked against the camera before use.
enum ObjectCache {
    private static func url(camera: String) -> URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("objects", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safe = String(camera.map { $0.isLetter || $0.isNumber ? $0 : "_" })
        return dir.appendingPathComponent((safe.isEmpty ? "camera" : safe) + ".json")
    }

    /// Read off the main thread, after any save or forget still queued.
    static func load(camera: String) async -> [UInt32: CameraObject] {
        let file = url(camera: camera)
        return await withCheckedContinuation { cont in
            cacheWriteQueue.async {
                guard let data = try? Data(contentsOf: file),
                      let list = try? JSONDecoder().decode([CameraObject].self, from: data) else { return cont.resume(returning: [:]) }
                cont.resume(returning: Dictionary(list.map { ($0.handle, $0) }, uniquingKeysWith: { a, _ in a }))
            }
        }
    }

    static func save(_ objects: [UInt32: CameraObject], camera: String) {
        let list = Array(objects.values)
        let file = url(camera: camera)
        cacheWriteQueue.async {
            if let data = try? JSONEncoder().encode(list) { try? data.write(to: file, options: .atomic) }
        }
    }

    /// Queued behind any save still pending, so a late save can't bring the memory back.
    static func forget(camera: String) {
        let file = url(camera: camera)
        cacheWriteQueue.async { try? FileManager.default.removeItem(at: file) }
    }
}
