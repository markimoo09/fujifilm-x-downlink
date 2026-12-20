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
        /// Per camera, when the newest photo sent was taken, as the camera wrote it
        /// ("20261213T073500"), for "Since last transfer". It used to be the iPhone's time of the
        /// last save (`lastTransfer`, still in older ledgers and ignored now), which hid every
        /// photo a stopped run hadn't reached. Optional so older ledgers still decode.
        var newestSent: [String: String]?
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
        // Ledgers from before `newestSent`: work it out from the photos already sent, whose
        // keys carry their capture time. The old wall-clock date is dropped: it hid the photos
        // a stopped run never sent (13 December), and this brings them back.
        if stored.newestSent == nil {
            stored.newestSent = Self.newestSent(in: stored.keys)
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
        if let taken = Self.captureStamp(object.dateString), taken > (stored.newestSent?[camera] ?? "") {
            stored.newestSent = (stored.newestSent ?? [:]).merging([camera: taken]) { _, new in new }
        }
        let snapshot = stored
        lock.unlock()
        save(snapshot)
    }

    /// "Since last transfer" shows photos taken after this: when the newest photo sent from this
    /// camera was taken, by the camera's clock. Transfers go oldest first, so a stopped run's
    /// leftovers are all newer and stay listed, and the iPhone's clock never comes into it.
    /// nil before the first transfer.
    func lastTransfer(camera: String) -> Date? {
        lock.lock(); defer { lock.unlock() }
        return stored.newestSent?[camera].flatMap { PTPDate.parse($0) }
    }

    /// A run sent photos taken after one it couldn't send: "Since last transfer" moves back to
    /// the newest photo sent before `object`, so the one that failed is still listed to retry.
    /// (The newer ones that went across show too, marked as on this iPhone.)
    func keepListed(camera: String, object: CameraObject) {
        keepListed(camera: camera, dateString: object.dateString)
    }

    /// The same, for a photo known by its camera date only (one in an unfinished run).
    func keepListed(camera: String, dateString: String) {
        guard let taken = Self.captureStamp(dateString) else { return }
        lock.lock()
        guard let newest = stored.newestSent?[camera], newest >= taken else { lock.unlock(); return }
        let sentBefore = Self.newestSent(in: stored.keys, camera: camera, before: taken)
        stored.newestSent?[camera] = sentBefore
        let snapshot = stored
        lock.unlock()
        save(snapshot)
    }

    /// The first 15 characters of a camera date ("20261213T073500"), which sort in time order;
    /// nil for a file without one.
    static func captureStamp(_ dateString: String) -> String? {
        dateString.count >= 15 ? String(dateString.prefix(15)) : nil
    }

    /// The newest capture stamp per camera among ledger keys ("camera|filename|date"), or for
    /// one camera only, and only stamps before `before`.
    static func newestSent(in keys: Set<String>) -> [String: String] {
        var newest: [String: String] = [:]
        for key in keys {
            guard let (camera, stamp) = cameraAndStamp(key) else { continue }
            if stamp > newest[camera] ?? "" { newest[camera] = stamp }
        }
        return newest
    }

    private static func newestSent(in keys: Set<String>, camera: String, before: String) -> String? {
        keys.compactMap(cameraAndStamp).filter { $0.camera == camera && $0.stamp < before }.map(\.stamp).max()
    }

    private static func cameraAndStamp(_ key: String) -> (camera: String, stamp: String)? {
        let parts = key.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count >= 3, let stamp = captureStamp(String(parts[parts.count - 1])) else { return nil }
        return (parts.dropLast(2).joined(separator: "|"), stamp)
    }

    /// Forgets every transfer, an unfinished one included.
    func reset() {
        lock.lock()
        stored = Stored()
        let snapshot = stored
        lock.unlock()
        save(snapshot)
        UnfinishedRunStore.shared.remove()
    }

    var count: Int { lock.lock(); defer { lock.unlock() }; return stored.keys.count }

    private func save(_ s: Stored) {
        if let data = try? JSONEncoder().encode(s) { try? data.write(to: url, options: .atomic) }
    }
}

/// A transfer under way, kept on disk so that if the app is ended mid-run (swiped away, or
/// iOS ending it in the background) the next launch can say how far it got and carry on.
/// Written when a run starts and as each photo is saved; removed when the run finishes, or
/// once you've stopped it and closed its card.
struct UnfinishedRun: Codable, Equatable {
    let camera: String
    /// Every photo in the run by name and date (`CameraObject.stableKey`), oldest first.
    let keys: [String]
    /// The ones saved to Photos so far.
    var saved: Set<String> = []
    let started: Date
    /// Why it's paused, if it is (see `TransferQueue.pause(reason:now:)`).
    var paused: String?

    /// The ones not saved yet (failed ones included), oldest first.
    var unsent: [String] { keys.filter { !saved.contains($0) } }
}

/// Where the unfinished run lives: Application Support, one small file, written straight
/// away (a run writes it once per photo, and it has to be there if the app is ended next).
struct UnfinishedRunStore {
    let url: URL

    static let shared: UnfinishedRunStore = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return UnfinishedRunStore(url: dir.appendingPathComponent("unfinished-transfer.json"))
    }()

    func load() -> UnfinishedRun? {
        try? JSONDecoder().decode(UnfinishedRun.self, from: Data(contentsOf: url))
    }

    func save(_ run: UnfinishedRun) {
        if let data = try? JSONEncoder().encode(run) { try? data.write(to: url, options: .atomic) }
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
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
