import Foundation
import Observation
import UIKit

/// One photo/video on the card plus what we've learned about it.
struct CameraItem: Identifiable, Hashable {
    var object: CameraObject
    /// nil = not read yet (only read when the rating filter needs it).
    var rating: Int?
    /// True once we've tried to read the rating (even if the file had none).
    var ratingChecked = false
    var alreadyTransferred = false

    var id: UInt32 { object.handle }
}

/// The list of files on the camera, filtered the way you asked.
///
/// Scans newest-first so recent shots show up right away, reads star ratings from small
/// file headers only for files that pass the other filters, and caches what it learns.
@MainActor
@Observable
final class CameraLibrary {
    private(set) var items: [CameraItem] = []      // newest first
    private(set) var totalOnCard = 0
    private(set) var isScanning = false
    private(set) var scanProgress: (done: Int, total: Int) = (0, 0)
    /// We stopped scanning older files because they're outside the date filter.
    private(set) var stoppedEarly = false
    private(set) var checkingRatings = 0
    private(set) var lastError: String?

    var filter: PhotoFilter {
        didSet {
            guard filter != oldValue else { return }
            FilterStore.save(filter)
            refreshTransferredFlags()
            scheduleScan()
        }
    }
    var skipAlreadyTransferred = true

    private let connection: ConnectionManager
    private var scanTask: Task<Void, Never>?
    private var thumbs = NSCache<NSNumber, UIImage>()
    private var thumbLoading: Set<UInt32> = []
    private var lastGeneration = -1
    private var cameraKey: String { connection.cameraName }

    init(connection: ConnectionManager) {
        self.connection = connection
        self.filter = FilterStore.load()
        thumbs.countLimit = 400
    }

    var lastTransferDate: Date? { TransferLedger.shared.lastTransfer(camera: cameraKey) }

    /// Items that pass every filter (rating known and matching).
    var matching: [CameraItem] {
        let last = lastTransferDate
        return items.filter { item in
            guard filter.matchesKind(item.object.kind),
                  filter.matchesDate(item.object.captureDate, lastTransfer: last),
                  filter.matchesRating(item.rating) == true else { return false }
            return true
        }
    }

    /// What the Transfer button will send.
    var toTransfer: [CameraItem] {
        let base = skipAlreadyTransferred ? matching.filter { !$0.alreadyTransferred } : matching
        return base.filter { !excluded.contains($0.object.stableKey) }
    }

    /// Photos the user tapped to leave out of this transfer.
    var excluded: Set<String> = []

    func isExcluded(_ item: CameraItem) -> Bool { excluded.contains(item.object.stableKey) }

    func toggleExcluded(_ item: CameraItem) {
        let key = item.object.stableKey
        if excluded.contains(key) { excluded.remove(key) } else { excluded.insert(key) }
    }

    // MARK: Scanning

    /// Called whenever the connection comes (back) up.
    func connectionChanged() {
        guard connection.phase.isConnected, connection.connectionGeneration != lastGeneration else { return }
        lastGeneration = connection.connectionGeneration
        thumbAttempts.removeAll()
        scheduleScan(forceRecount: true)
    }

    func scanFurther() {
        stoppedEarly = false
        scheduleScan(ignoreDateStop: true)
    }

    func rescan() {
        items.removeAll()
        thumbs.removeAllObjects()
        thumbAttempts.removeAll()
        scheduleScan(forceRecount: true)
    }

    private func scheduleScan(forceRecount: Bool = false, ignoreDateStop: Bool = false) {
        scanTask?.cancel()
        scanTask = Task { [weak self] in
            await self?.scan(forceRecount: forceRecount, ignoreDateStop: ignoreDateStop)
        }
    }

    private func scan(forceRecount: Bool, ignoreDateStop: Bool) async {
        guard connection.session != nil else { return }
        isScanning = true
        lastError = nil
        defer { isScanning = false; RatingCache.shared.flush() }
        do {
            let count = try await connection.withSession { try await $0.objectCount() }
            if count != totalOnCard || forceRecount {
                // Keep what we already know if the card only grew (you took more photos).
                if count < totalOnCard { items.removeAll() }
                totalOnCard = count
            }
            try await listObjects(count: count, ignoreDateStop: ignoreDateStop)
            try await readRatingsIfNeeded()
        } catch is CancellationError {
        } catch {
            lastError = "\(error)"
            Log.shared.error("Scan failed: \(error)")
        }
    }

    /// Walks the card from newest to oldest so recent shots appear first, and so a date
    /// filter lets us stop once we're clearly past the photos you asked for.
    private func listObjects(count: Int, ignoreDateStop: Bool) async throws {
        let known = Dictionary(uniqueKeysWithValues: items.map { ($0.object.handle, $0) })
        var result: [CameraItem] = []
        let lowerBound = ignoreDateStop ? nil : filter.earliestDate(lastTransfer: lastTransferDate)
        var olderInARow = 0
        stoppedEarly = false
        scanProgress = (0, count)
        guard count > 0 else { items = []; return }

        let newestFirst = try await cameraListsNewestFirst(count: count, known: known)
        let order: [Int] = newestFirst ? Array(0..<count) : Array((0..<count).reversed())

        for (done, index) in order.enumerated() {
            try Task.checkCancellation()
            scanProgress = (done + 1, count)
            guard let handle = try await connection.withSession({ try await $0.handle(at: index) }) else { continue }

            var item: CameraItem
            if let existing = known[handle] {
                item = existing
            } else {
                guard let obj = try await info(handle) else { continue }
                item = CameraItem(object: obj)
                item.rating = RatingCache.shared.rating(camera: cameraKey, object: obj)
                item.ratingChecked = item.rating != nil
            }
            item.alreadyTransferred = TransferLedger.shared.contains(camera: cameraKey, object: item.object)
            result.append(item)

            // Publish in batches so the grid fills in as we go.
            if result.count % 12 == 0 { publish(result, keepingOlderThan: known) }

            if let lowerBound, let date = item.object.captureDate {
                olderInARow = date < lowerBound ? olderInARow + 1 : 0
                if olderInARow >= 20 {
                    stoppedEarly = done + 1 < count
                    break
                }
            }
        }
        publish(result, keepingOlderThan: known)
    }

    /// Object info, or nil for entries the camera won't describe (folders and the like).
    /// Connection problems still throw so the caller reconnects.
    private func info(_ handle: UInt32) async throws -> CameraObject? {
        do {
            let obj = try await connection.withSession { try await $0.objectInfo(handle: handle) }
            return obj.filename.isEmpty || obj.format == 0x3001 /* folder */ ? nil : obj
        } catch let e as CameraError where !e.isConnectionLost && !e.isCancelled {
            Log.shared.verbose("Skipping handle \(handle): \(e)")
            return nil
        }
    }

    /// Cameras differ: the X App-style gallery list is newest first, the older one oldest first.
    /// Compare both ends of the list to find out.
    private func cameraListsNewestFirst(count: Int, known: [UInt32: CameraItem]) async throws -> Bool {
        guard count > 1 else { return true }
        func object(at index: Int) async throws -> CameraObject? {
            guard let h = try await connection.withSession({ try await $0.handle(at: index) }) else { return nil }
            if let k = known[h] { return k.object }
            return try await info(h)
        }
        guard let first = try await object(at: 0), let last = try await object(at: count - 1) else { return false }
        if let a = first.captureDate, let b = last.captureDate, a != b { return a > b }
        // Same timestamp: fall back to the file number (DSCF1234).
        return Self.fileNumber(first.filename) > Self.fileNumber(last.filename)
    }

    static func fileNumber(_ name: String) -> Int {
        Int(name.filter(\.isNumber)) ?? 0
    }

    private func publish(_ newest: [CameraItem], keepingOlderThan known: [UInt32: CameraItem]) {
        let seen = Set(newest.map(\.id))
        let rest = items.filter { !seen.contains($0.id) && known[$0.id] != nil }
        items = newest + rest
    }

    /// Reads star ratings for items that pass the type/date filters and don't have one yet.
    private func readRatingsIfNeeded() async throws {
        guard filter.needsRating else { return }
        let last = lastTransferDate
        let candidates = items.filter {
            !$0.ratingChecked && filter.matchesKind($0.object.kind) && filter.matchesDate($0.object.captureDate, lastTransfer: last)
        }
        checkingRatings = candidates.count
        defer { checkingRatings = 0 }
        for candidate in candidates {
            try Task.checkCancellation()
            let rating = try await readRating(candidate.object)
            if let i = items.firstIndex(where: { $0.id == candidate.id }) {
                items[i].rating = rating ?? 0
                items[i].ratingChecked = true
            }
            RatingCache.shared.set(rating ?? 0, camera: cameraKey, object: candidate.object)
            checkingRatings -= 1
        }
    }

    private func readRating(_ obj: CameraObject) async throws -> Int? {
        switch obj.kind {
        case .jpeg:
            return try await readJPEGRating(handle: obj.handle, at: 0, limit: obj.size)
        case .raw:
            // RAF files carry a full JPEG preview; its offset is a big-endian u32 at byte 84.
            let header = try await connection.withSession { try await $0.readBytes(handle: obj.handle, offset: 0, length: 160) }
            guard header.count >= 92 else { return nil }
            let off = header[84..<88].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            guard off > 0, off < obj.size else { return nil }
            return try await readJPEGRating(handle: obj.handle, at: off, limit: obj.size - off)
        default:
            return nil // HEIF/video ratings aren't read yet; they count as unrated.
        }
    }

    private func readJPEGRating(handle: UInt32, at offset: UInt32, limit: UInt32) async throws -> Int? {
        var length: UInt32 = min(65_536, limit)
        while true {
            let len = length
            let data = try await connection.withSession { try await $0.readBytes(handle: handle, offset: offset, length: len) }
            switch RatingReader.parse(data) {
            case .done(let result): return result.rating
            case .notJPEG: return nil
            case .needMoreBytes(let n):
                let next = min(UInt32(n), limit, 524_288)
                if next <= length || data.count < Int(length) { return nil }
                length = next
            }
        }
    }

    // MARK: Thumbnails

    func thumbnail(for item: CameraItem) -> UIImage? { thumbs.object(forKey: NSNumber(value: item.id)) }

    private var thumbAttempts: [UInt32: Int] = [:]

    func loadThumbnail(for item: CameraItem) {
        let handle = item.id
        guard thumbs.object(forKey: NSNumber(value: handle)) == nil, !thumbLoading.contains(handle),
              connection.session != nil, thumbAttempts[handle, default: 0] < 3 else { return }
        thumbLoading.insert(handle)
        thumbAttempts[handle, default: 0] += 1
        Task {
            var image: UIImage?
            do {
                if let data = try await connection.withSession(retries: 0, { try await $0.thumbnail(handle: handle) }) {
                    image = UIImage(data: data)
                }
            } catch {
                Log.shared.verbose("Thumbnail \(handle) failed: \(error)")
            }
            thumbLoading.remove(handle)
            if let image {
                thumbs.setObject(image, forKey: NSNumber(value: handle))
                // Nudge observers.
                if let i = items.firstIndex(where: { $0.id == handle }) { items[i] = items[i] }
            } else if let current = items.first(where: { $0.id == handle }) {
                // The camera can be busy (a scan, a reconnect); try again shortly.
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                loadThumbnail(for: current)
            }
        }
    }

    // MARK: Previews

    private var previews = NSCache<NSString, UIImage>()

    func cachedPreview(for item: CameraItem) -> UIImage? { previews.object(forKey: item.object.stableKey as NSString) }

    /// A phone-sized copy for the lightbox: the camera resizes it for us, then it's kept in Caches.
    func preview(for item: CameraItem) async -> UIImage? {
        let key = item.object.stableKey
        if let hit = previews.object(forKey: key as NSString) { return hit }
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("previews", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safe = String(key.map { $0.isLetter || $0.isNumber ? $0 : "_" })
        let file = dir.appendingPathComponent(safe + ".jpg")
        if let image = UIImage(contentsOfFile: file.path) {
            previews.setObject(image, forKey: key as NSString)
            return image
        }
        guard item.object.kind == .jpeg || item.object.kind == .heif, connection.session != nil else { return nil }
        let handle = item.id
        do {
            try await connection.withSession(retries: 1) { session in
                try await session.download(handle: handle, fullSize: false, to: file) { _, _ in }
            }
        } catch {
            try? FileManager.default.removeItem(at: file)
            return nil
        }
        guard let image = UIImage(contentsOfFile: file.path) else { return nil }
        previews.setObject(image, forKey: key as NSString)
        return image
    }

    // MARK: Transfer bookkeeping

    func markTransferred(_ handle: UInt32) {
        if let i = items.firstIndex(where: { $0.id == handle }) { items[i].alreadyTransferred = true }
    }

    func refreshTransferredFlags() {
        for i in items.indices {
            items[i].alreadyTransferred = TransferLedger.shared.contains(camera: cameraKey, object: items[i].object)
        }
    }
}
