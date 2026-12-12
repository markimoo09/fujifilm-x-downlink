import Foundation
import Observation
import UIKit

/// One photo/video on the card plus what we've learned about it.
struct CameraItem: Identifiable, Hashable {
    var object: CameraObject
    /// nil = not read yet (read for the rating filter, or when its thumbnail loads).
    var rating: Int?
    /// True once we've tried to read the rating (even if the file had none).
    var ratingChecked = false
    var alreadyTransferred = false

    var id: UInt32 { object.handle }
}

/// A day's worth of matching photos, newest first.
struct DayGroup: Identifiable {
    /// Start of the day, or nil for files without a date.
    let day: Date?
    let items: [CameraItem]
    var id: Date { day ?? .distantPast }
}

/// One thumbnail, observed on its own so a cell redraws the moment its picture arrives
/// (and only that cell).
@MainActor
@Observable
final class ThumbSlot {
    var image: UIImage?
}

/// The list of files on the camera, filtered the way you asked.
///
/// Scans newest-first so recent shots show up right away and remembers what it learned
/// (file details, ratings, thumbnails) so the next connection is nearly instant.
/// Thumbnails for what's on screen jump ahead of the scan.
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

    private let connection: ConnectionManager
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var lastGeneration = -1
    /// Set by `rescan`; the next scan throws away the remembered file details first.
    @ObservationIgnored private var forgetRemembered = false
    /// The card listing was spot-checked on this connection at this count, so filter
    /// changes don't check it again.
    @ObservationIgnored private var trustedListing: (generation: Int, count: Int)?
    private var cameraKey: String { connection.cameraName }

    init(connection: ConnectionManager) {
        self.connection = connection
        self.filter = FilterStore.load()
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

    /// `matching`, split into days (newest day first).
    var matchingByDay: [DayGroup] {
        Self.groupByDay(matching)
    }

    static func groupByDay(_ items: [CameraItem], calendar: Calendar = .current) -> [DayGroup] {
        var groups: [DayGroup] = []
        var current: [CameraItem] = []
        var currentDay: Date?? = nil
        for item in items {
            let day = item.object.captureDate.map { calendar.startOfDay(for: $0) }
            if let cd = currentDay, cd == day {
                current.append(item)
            } else {
                if let cd = currentDay { groups.append(DayGroup(day: cd, items: current)) }
                currentDay = .some(day)
                current = [item]
            }
        }
        if let cd = currentDay { groups.append(DayGroup(day: cd, items: current)) }
        // The camera's order is newest first, but merge any day that shows up twice.
        var merged: [Date?: [CameraItem]] = [:]
        var order: [Date?] = []
        for g in groups {
            if merged[g.day] == nil { order.append(g.day) }
            merged[g.day, default: []] += g.items
        }
        return order
            .sorted { ($0 ?? .distantPast) > ($1 ?? .distantPast) }
            .map { DayGroup(day: $0, items: merged[$0] ?? []) }
    }

    // MARK: Selection

    /// Photos picked for the next transfer, by stable identity. Nothing is picked until
    /// you pick it.
    private(set) var selected: Set<String> = []

    /// What the Transfer button will send.
    var toTransfer: [CameraItem] {
        matching.filter { selected.contains($0.object.stableKey) }
    }

    func isSelected(_ item: CameraItem) -> Bool { selected.contains(item.object.stableKey) }

    func toggleSelected(_ item: CameraItem) {
        let key = item.object.stableKey
        if selected.contains(key) { selected.remove(key) } else { selected.insert(key) }
    }

    /// What "select all" picks from `items`: the ones not on this iPhone yet, or all of
    /// them if every one already is.
    static func selectable(_ items: [CameraItem]) -> [CameraItem] {
        let fresh = items.filter { !$0.alreadyTransferred }
        return fresh.isEmpty ? items : fresh
    }

    /// True when everything "select all" would pick is already picked.
    func allSelected(_ items: [CameraItem]) -> Bool {
        let target = Self.selectable(items)
        return !target.isEmpty && target.allSatisfy { selected.contains($0.object.stableKey) }
    }

    /// Select all of `items` (see `selectable`), or clear them all if they're already selected.
    func toggleAll(_ items: [CameraItem]) {
        if allSelected(items) {
            for item in items { selected.remove(item.object.stableKey) }
        } else {
            for item in Self.selectable(items) { selected.insert(item.object.stableKey) }
        }
    }

    func clearSelection() { selected.removeAll() }

    /// After a transfer, drop what was sent from the selection.
    func deselect(_ items: [CameraItem]) {
        for item in items { selected.remove(item.object.stableKey) }
    }

    // MARK: Scanning

    /// Called whenever the connection comes (back) up.
    func connectionChanged() {
        guard connection.phase.isConnected, connection.connectionGeneration != lastGeneration else { return }
        lastGeneration = connection.connectionGeneration
        thumbFailures.removeAll()
        scheduleScan(forceRecount: true)
        startThumbWorker()
    }

    func scanFurther() {
        stoppedEarly = false
        scheduleScan(ignoreDateStop: true)
    }

    func rescan() {
        items.removeAll()
        thumbFailures.removeAll()
        trustedListing = nil
        forgetRemembered = true
        scheduleScan(forceRecount: true)
    }

    /// One scan at a time: the new one starts only after the cancelled one has stopped,
    /// so the old one can't publish its list or flip `isScanning` under the new one.
    private func scheduleScan(forceRecount: Bool = false, ignoreDateStop: Bool = false) {
        let previous = scanTask
        previous?.cancel()
        scanTask = Task { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled else { return }
            if self.forgetRemembered {
                // After the old scan's last save, so that save can't bring the memory back.
                self.forgetRemembered = false
                ObjectCache.forget(camera: self.cameraKey)
            }
            await self.scan(forceRecount: forceRecount, ignoreDateStop: ignoreDateStop)
        }
    }

    private func scan(forceRecount: Bool, ignoreDateStop: Bool) async {
        guard connection.session != nil else { return }
        isScanning = true
        lastError = nil
        defer { isScanning = false; RatingCache.shared.flush() }
        do {
            let count = try await camera { try await $0.objectCount() }
            if count != totalOnCard || forceRecount {
                // Keep what we already know if the card only grew (you took more photos).
                if count < totalOnCard { items.removeAll(); trustedListing = nil }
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
        var result: [CameraItem] = []
        let lowerBound = ignoreDateStop ? nil : filter.earliestDate(lastTransfer: lastTransferDate)
        var olderInARow = 0
        stoppedEarly = false
        scanProgress = (0, count)
        guard count > 0 else { items = []; return }

        let handles = try await camera { try await $0.handles(count: count) }
        let camera = cameraKey
        var (cache, cacheDirty) = try await rememberedObjects(camera: camera, handles: handles.compactMap { $0 }, count: count)
        try Task.checkCancellation()
        let known = Dictionary(items.map { ($0.object.handle, $0) }, uniquingKeysWith: { a, _ in a })
        defer { if cacheDirty { ObjectCache.save(cache, camera: camera) } }

        func object(for handle: UInt32) async throws -> CameraObject? {
            if let k = known[handle] { return k.object }
            if let c = cache[handle] { return c }
            await yieldToThumbnails()
            guard let obj = try await info(handle) else { return nil }
            cache[handle] = obj
            cacheDirty = true
            return obj
        }

        let newestFirst = try await cameraListsNewestFirst(handles: handles, object: object)
        let order: [Int] = newestFirst ? Array(0..<count) : Array((0..<count).reversed())

        for (done, index) in order.enumerated() {
            try Task.checkCancellation()
            scanProgress = (done + 1, count)
            guard let handle = handles[index] else { continue }

            var item: CameraItem
            if let existing = known[handle] {
                item = existing
            } else {
                let obj = try await object(for: handle)
                // Cancelled while waiting on the camera: a newer scan owns the list now.
                try Task.checkCancellation()
                guard let obj else { continue }
                item = CameraItem(object: obj)
                item.rating = RatingCache.shared.rating(camera: camera, object: obj)
                item.ratingChecked = item.rating != nil
            }
            item.alreadyTransferred = TransferLedger.shared.contains(camera: camera, object: item.object)
            result.append(item)

            // Publish in batches so the grid fills in as we go; save what we learned now
            // and then, so a dropped connection doesn't lose it.
            if result.count % 24 == 0 {
                publish(result, keepingOlderThan: known)
                if cacheDirty, result.count % 96 == 0 { ObjectCache.save(cache, camera: camera); cacheDirty = false }
            }

            if let lowerBound, let date = item.object.captureDate {
                olderInARow = date < lowerBound ? olderInARow + 1 : 0
                if olderInARow >= 20 {
                    stoppedEarly = done + 1 < count
                    break
                }
            }
        }
        try Task.checkCancellation()
        publish(result, keepingOlderThan: known)
    }

    /// What we know about each handle from earlier scans and earlier connections, if the
    /// card still matches. Both the list on screen and the saved memory are checked: after
    /// photos are deleted or another card goes in, a handle can name a different file, and
    /// trusting it would show (and transfer) the wrong photo. Any difference throws both away.
    /// Returns the memory, trimmed to handles on the card, and whether it needs saving.
    private func rememberedObjects(camera: String, handles: [UInt32], count: Int) async throws -> ([UInt32: CameraObject], Bool) {
        var remembered = await ObjectCache.load(camera: camera)
        let saved = remembered.count
        for item in items { remembered[item.id] = item.object }
        let onCard = Set(handles)
        remembered = remembered.filter { onCard.contains($0.key) }
        var dirty = remembered.count != saved

        let generation = connection.connectionGeneration
        if let t = trustedListing, t.generation == generation, t.count == count {
            return (remembered, dirty)
        }
        let matches = try await Self.rememberedStillMatches(remembered, handles: handles) { try await self.info($0) }
        try Task.checkCancellation()
        if !matches {
            Log.shared.info("Card changed since last time; reading it again")
            items.removeAll()
            remembered = [:]
            dirty = saved > 0
        } else if !remembered.isEmpty {
            Log.shared.verbose("Using \(remembered.count) remembered file details")
        }
        trustedListing = (generation, count)
        return (remembered, dirty)
    }

    /// Spot-checks remembered file details against the camera: both ends of the card's list
    /// and three points between. A deletion renumbers everything after it, which the far
    /// end catches; a new photo at the near end, which the first one catches.
    static func rememberedStillMatches(_ remembered: [UInt32: CameraObject], handles: [UInt32],
                                       fetch: (UInt32) async throws -> CameraObject?) async throws -> Bool {
        let present = handles.filter { remembered[$0] != nil }
        guard !present.isEmpty else { return true }
        let n = present.count - 1
        var checked = Set<UInt32>()
        for index in [0, n / 4, n / 2, 3 * n / 4, n] {
            let h = present[index]
            guard checked.insert(h).inserted else { continue }
            if try await fetch(h) != remembered[h] { return false }
        }
        return true
    }

    /// A camera call for the library's background work (scan, thumbnails, previews).
    /// Unlike a bare `withSession`, it never dials the camera: after you disconnect, or the
    /// app closes the session for the background, it stops instead of reconnecting.
    /// A link that drops mid-call is still retried once the connection loop is back.
    private func camera<T>(retries: Int = 2, _ body: (CameraSession) async throws -> T) async throws -> T {
        guard connection.session != nil else { throw CancellationError() }
        return try await connection.withSession(retries: retries, body)
    }

    /// Object info, or nil for entries the camera won't describe (folders and the like).
    /// Connection problems still throw so the caller reconnects.
    private func info(_ handle: UInt32) async throws -> CameraObject? {
        do {
            let obj = try await camera { try await $0.objectInfo(handle: handle) }
            return obj.filename.isEmpty || obj.format == 0x3001 /* folder */ ? nil : obj
        } catch let e as CameraError where !e.isConnectionLost && !e.isCancelled {
            Log.shared.verbose("Skipping handle \(handle): \(e)")
            return nil
        }
    }

    /// Cameras differ: the X App-style gallery list is newest first, the older one oldest first.
    /// Compare both ends of the list to find out.
    private func cameraListsNewestFirst(handles: [UInt32?],
                                        object: (UInt32) async throws -> CameraObject?) async throws -> Bool {
        let present = handles.compactMap { $0 }
        guard present.count > 1 else { return true }
        guard let first = try await object(present.first!), let last = try await object(present.last!) else { return false }
        if let a = first.captureDate, let b = last.captureDate, a != b { return a > b }
        // Same timestamp: fall back to the file number (DSCF1234).
        return Self.fileNumber(first.filename) > Self.fileNumber(last.filename)
    }

    static func fileNumber(_ name: String) -> Int {
        Int(name.filter(\.isNumber)) ?? 0
    }

    private func publish(_ newest: [CameraItem], keepingOlderThan known: [UInt32: CameraItem]) {
        let seen = Set(newest.map(\.id))
        // Keep what changed meanwhile: ratings read by the thumbnail loader, photos
        // transferred while the scan ran.
        let current = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let fresh = newest.map { n -> CameraItem in
            guard let c = current[n.id], c.object == n.object else { return n }
            var merged = n
            if c.ratingChecked && !n.ratingChecked {
                merged.rating = c.rating
                merged.ratingChecked = true
            }
            merged.alreadyTransferred = n.alreadyTransferred || c.alreadyTransferred
            return merged
        }
        let rest = items.filter { !seen.contains($0.id) && known[$0.id] != nil }
        items = fresh + rest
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
            if let i = items.firstIndex(where: { $0.id == candidate.id }), items[i].ratingChecked {
                checkingRatings -= 1
                continue // the thumbnail loader got there first
            }
            await yieldToThumbnails()
            let header = try await readHeader(candidate.object)
            setRating(header?.result.rating ?? 0, for: candidate.object)
            checkingRatings -= 1
        }
    }

    private func setRating(_ rating: Int, for object: CameraObject) {
        if let i = items.firstIndex(where: { $0.id == object.handle && $0.object == object }) {
            items[i].rating = rating
            items[i].ratingChecked = true
        }
        RatingCache.shared.set(rating, camera: cameraKey, object: object)
    }

    /// The start of a photo's file, parsed: rating, orientation and the small thumbnail
    /// the camera embeds in the header. `data` is what was read (ranges point into it).
    private func readHeader(_ obj: CameraObject) async throws -> (data: Data, result: RatingReader.Result)? {
        switch obj.kind {
        case .jpeg:
            return try await readJPEGHeader(handle: obj.handle, at: 0, limit: obj.size)
        case .raw:
            // RAF files carry a full JPEG preview; its offset is a big-endian u32 at byte 84.
            let header = try await camera { try await $0.readBytes(handle: obj.handle, offset: 0, length: 160) }
            guard header.count >= 92 else { return nil }
            let off = header[header.startIndex + 84..<header.startIndex + 88].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            guard off > 0, off < obj.size else { return nil }
            return try await readJPEGHeader(handle: obj.handle, at: off, limit: obj.size - off)
        default:
            return nil // HEIF/video ratings aren't read yet; they count as unrated.
        }
    }

    private func readJPEGHeader(handle: UInt32, at offset: UInt32, limit: UInt32) async throws -> (data: Data, result: RatingReader.Result)? {
        // The X-M5 writes a ~64 KB EXIF segment (with the thumbnail), then the XMP with the
        // rating, ending near 78 KB. Reading 96 KB gets both in one trip instead of two.
        var length: UInt32 = min(98_304, limit)
        while true {
            let len = length
            let data = try await camera { try await $0.readBytes(handle: handle, offset: offset, length: len) }
            switch RatingReader.parse(data) {
            case .done(let result): return (data, result)
            case .notJPEG: return nil
            case .needMoreBytes(let n):
                let next = min(UInt32(n), limit, 524_288)
                if next <= length || data.count < Int(length) { return nil }
                length = next
            }
        }
    }

    // MARK: Thumbnails

    @ObservationIgnored private var slots: [String: ThumbSlot] = [:]
    /// Thumbnails wanted on screen, most recently wanted last (loaded first).
    @ObservationIgnored private var wanted: [CameraItem] = []
    @ObservationIgnored private var thumbWorker: Task<Void, Never>?
    @ObservationIgnored private var thumbFailures: [String: Int] = [:]

    /// The slot a cell watches for this item's thumbnail.
    func thumbSlot(for item: CameraItem) -> ThumbSlot {
        let key = item.object.stableKey
        if let slot = slots[key] { return slot }
        let slot = ThumbSlot()
        slots[key] = slot
        return slot
    }

    func thumbnail(for item: CameraItem) -> UIImage? { slots[item.object.stableKey]?.image }

    /// A cell came on screen: show its thumbnail as soon as possible.
    func wantThumbnail(for item: CameraItem) {
        let slot = thumbSlot(for: item)
        guard slot.image == nil else { return }
        let key = item.object.stableKey
        // Saved from an earlier connection? Then no camera needed.
        let file = ThumbDisk.url(camera: cameraKey, key: key)
        if FileManager.default.fileExists(atPath: file.path) {
            Task.detached(priority: .userInitiated) {
                let image = UIImage(contentsOfFile: file.path)?.preparingForDisplay()
                await MainActor.run {
                    if let image { slot.image = image } else { self.enqueue(item) }
                }
            }
            return
        }
        enqueue(item)
    }

    /// A cell left the screen before its thumbnail arrived: don't bother with it now.
    func dropThumbnail(for item: CameraItem) {
        wanted.removeAll { $0.object.stableKey == item.object.stableKey }
    }

    private func enqueue(_ item: CameraItem) {
        let key = item.object.stableKey
        guard thumbFailures[key, default: 0] < 2 else { return }
        wanted.removeAll { $0.object.stableKey == key }
        wanted.append(item)
        startThumbWorker()
    }

    private func startThumbWorker() {
        guard thumbWorker == nil, !wanted.isEmpty, connection.session != nil else { return }
        thumbWorker = Task { [weak self] in
            await self?.runThumbWorker()
            self?.thumbWorker = nil
            // Something may have been wanted while the last one finished.
            if let self, !self.wanted.isEmpty, self.connection.session != nil { self.startThumbWorker() }
        }
    }

    private func runThumbWorker() async {
        defer { RatingCache.shared.flush() } // ratings read along the way
        while let item = wanted.popLast() {
            guard connection.session != nil, !Task.isCancelled else {
                wanted.append(item) // try again once reconnected
                return
            }
            let slot = thumbSlot(for: item)
            if slot.image != nil { continue }
            do {
                if let image = try await fetchThumbnail(item) {
                    slot.image = image
                } else {
                    thumbFailures[item.object.stableKey, default: 0] += 1
                }
            } catch let e as CameraError where e.isConnectionLost {
                // Out of retries (GetThumb has none): close the dead session so the
                // connection loop reconnects; `connectionChanged` restarts this worker.
                connection.reportConnectionLost(e)
                wanted.append(item)
                return
            } catch is CancellationError {
                wanted.append(item)
                return
            } catch {
                Log.shared.verbose("Thumbnail \(item.object.filename) failed: \(error)")
                thumbFailures[item.object.stableKey, default: 0] += 1
            }
        }
    }

    /// Lets thumbnails for what's on screen go first; the scan carries on between them.
    private func yieldToThumbnails() async {
        var waited = 0
        while thumbWorker != nil, !wanted.isEmpty, waited < 100 {
            try? await Task.sleep(nanoseconds: 30_000_000)
            waited += 1
        }
    }

    /// Gets a thumbnail from the camera, turned the right way up, and saves it.
    /// JPEGs (and RAFs) carry a small thumbnail in their header, which also holds the
    /// rating and orientation, so one read gets all three.
    private func fetchThumbnail(_ item: CameraItem) async throws -> UIImage? {
        let obj = item.object
        var orientation = 1
        var pixelSize: CGSize?
        var data: Data?
        if obj.kind == .jpeg || obj.kind == .raw, let header = try await readHeader(obj) {
            if !item.ratingChecked { setRating(header.result.rating ?? 0, for: obj) }
            orientation = header.result.orientation ?? 1
            pixelSize = header.result.pixelSize
            if let range = header.result.thumbnail, range.upperBound <= header.data.count {
                let start = header.data.startIndex
                data = header.data[(start + range.lowerBound)..<(start + range.upperBound)]
            }
        }
        if data == nil {
            data = try await camera(retries: 0) { try await $0.thumbnail(handle: obj.handle) }
        }
        guard let data, let decoded = UIImage(data: data), let cg = decoded.cgImage else { return nil }
        let trimmed = UIImage(cgImage: Self.trimLetterbox(cg, imageSize: pixelSize))
        let image = Self.upright(trimmed, exifOrientation: orientation)
        ThumbDisk.save(image, camera: cameraKey, key: obj.stableKey)
        return image
    }

    /// Cuts off the black bands Fujifilm adds to fit a 3:2 photo into its 160×120 thumbnail
    /// (they'd show as stripes in a square cell). `imageSize` is the full image's stored
    /// size; with none, the thumbnail is returned as is. Trims a pixel more on the band
    /// sides, where JPEG blocks smear black into the picture.
    static func trimLetterbox(_ cg: CGImage, imageSize: CGSize?) -> CGImage {
        guard let size = imageSize, size.width > 0, size.height > 0, cg.width > 4, cg.height > 4 else { return cg }
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        let aspect = size.width / size.height
        let rect: CGRect
        if w / h < aspect * 0.98 {          // bands above and below
            let content = w / aspect
            let top = ((h - content) / 2).rounded(.up) + 1
            rect = CGRect(x: 0, y: top, width: w, height: h - 2 * top)
        } else if w / h > aspect * 1.02 {   // bands left and right
            let content = h * aspect
            let left = ((w - content) / 2).rounded(.up) + 1
            rect = CGRect(x: left, y: 0, width: w - 2 * left, height: h)
        } else {
            return cg
        }
        guard rect.width >= 8, rect.height >= 8 else { return cg }
        return cg.cropping(to: rect) ?? cg
    }

    /// Applies an EXIF orientation by redrawing, so the saved file is upright too.
    static func upright(_ image: UIImage, exifOrientation: Int) -> UIImage {
        guard exifOrientation != 1, let cg = image.cgImage else { return image }
        let o: UIImage.Orientation
        switch exifOrientation {
        case 2: o = .upMirrored
        case 3: o = .down
        case 4: o = .downMirrored
        case 5: o = .leftMirrored
        case 6: o = .right
        case 7: o = .rightMirrored
        case 8: o = .left
        default: o = .up
        }
        let oriented = UIImage(cgImage: cg, scale: image.scale, orientation: o)
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        return UIGraphicsImageRenderer(size: oriented.size, format: format).image { _ in
            oriented.draw(in: CGRect(origin: .zero, size: oriented.size))
        }
    }

    // MARK: Previews

    @ObservationIgnored private var previews = NSCache<NSString, UIImage>()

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
            useAsThumbnailIfMissing(image, for: item)
            return image
        }
        guard item.object.kind == .jpeg || item.object.kind == .heif, connection.session != nil else { return nil }
        let handle = item.id
        do {
            try await camera(retries: 1) { session in
                try await session.download(handle: handle, fullSize: false, to: file) { _, _ in }
            }
        } catch {
            try? FileManager.default.removeItem(at: file)
            return nil
        }
        guard let image = UIImage(contentsOfFile: file.path) else { return nil }
        previews.setObject(image, forKey: key as NSString)
        useAsThumbnailIfMissing(image, for: item)
        return image
    }

    /// Opening a photo gives us a better picture than any thumbnail; use it in the grid too.
    private func useAsThumbnailIfMissing(_ preview: UIImage, for item: CameraItem) {
        let slot = thumbSlot(for: item)
        guard slot.image == nil else { return }
        let side: CGFloat = 320
        let scale = min(1, side / max(preview.size.width, preview.size.height))
        let size = CGSize(width: preview.size.width * scale, height: preview.size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let small = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            preview.draw(in: CGRect(origin: .zero, size: size))
        }
        slot.image = small
        ThumbDisk.save(small, camera: cameraKey, key: item.object.stableKey)
    }

    // MARK: Transfer bookkeeping

    func markTransferred(_ handle: UInt32) {
        if let i = items.firstIndex(where: { $0.id == handle }) {
            items[i].alreadyTransferred = true
            selected.remove(items[i].object.stableKey)
        }
    }

    func refreshTransferredFlags() {
        for i in items.indices {
            items[i].alreadyTransferred = TransferLedger.shared.contains(camera: cameraKey, object: items[i].object)
        }
    }
}

/// Thumbnails saved in Caches so reconnecting shows them straight away.
enum ThumbDisk {
    static let directory: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        // v2: letterbox bands trimmed. The first version's files kept them; drop those.
        let old = caches.appendingPathComponent("thumbs", isDirectory: true)
        DispatchQueue.global(qos: .utility).async { try? FileManager.default.removeItem(at: old) }
        let dir = caches.appendingPathComponent("thumbs-v2", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static func url(camera: String, key: String) -> URL {
        let safe = String("\(camera)_\(key)".map { $0.isLetter || $0.isNumber ? $0 : "_" })
        return directory.appendingPathComponent(safe + ".jpg")
    }

    static func save(_ image: UIImage, camera: String, key: String) {
        let file = url(camera: camera, key: key)
        guard let data = image.jpegData(compressionQuality: 0.8) else { return }
        DispatchQueue.global(qos: .utility).async { try? data.write(to: file, options: .atomic) }
    }
}
