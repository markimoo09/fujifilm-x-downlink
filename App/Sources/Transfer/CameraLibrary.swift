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
    /// Counts as on this iPhone for the next transfer: a copy is here at the size you'd send
    /// it at now (see `TransferSize.isOnIPhone`).
    var alreadyTransferred = false
    /// Which copy is on this iPhone, if any: a photo sent smaller can still be sent as the original.
    var onIPhone: TransferSize?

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
/// A new photo costs one camera trip: its info and its header (rating, orientation and
/// thumbnail) are read together, and the grid fills in a few at a time with thumbnails in
/// place. Thumbnails for what's on screen jump ahead of the scan.
@MainActor
@Observable
final class CameraLibrary {
    private(set) var items: [CameraItem] = [] {    // newest first
        didSet { itemsVersion &+= 1 }
    }
    @ObservationIgnored private var itemsVersion = 0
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
    /// Set when a header read found another file under a remembered handle; the next scan
    /// throws away the remembered file details first.
    @ObservationIgnored private var forgetRemembered = false
    /// Where the current scan's camera time goes, for the log.
    @ObservationIgnored private var stats = ScanStats()
    /// The card listing was spot-checked on this connection at this count, so filter
    /// changes don't check it again.
    @ObservationIgnored private var trustedListing: (generation: Int, count: Int)?
    private var cameraKey: String { connection.cameraName }

    init(connection: ConnectionManager) {
        self.connection = connection
        self.filter = FilterStore.load()
    }

    /// Where "Since last transfer" starts: the ledger's, or while a transfer runs, the one it
    /// had when the run started (see `holdSinceLastTransfer`).
    var lastTransferDate: Date? { heldBound.map(\.date) ?? TransferLedger.shared.lastTransfer(camera: cameraKey) }

    /// Each photo a run saves moves "Since last transfer" on; the grid keeps the bound it had
    /// when the run started until the run is over, so nothing leaves the screen mid-run.
    func holdSinceLastTransfer() { heldBound = HeldBound(date: TransferLedger.shared.lastTransfer(camera: cameraKey)) }
    func releaseSinceLastTransfer() { heldBound = nil }
    private struct HeldBound { let date: Date? }
    private var heldBound: HeldBound?

    /// Items that pass every filter (rating known and matching).
    var matching: [CameraItem] { shown().items }

    /// `matching`, split into days (newest day first).
    var matchingByDay: [DayGroup] { shown().days }

    /// The photos showing. Several views ask for them each time anything changes, so they're
    /// worked out once and kept until something they depend on is different. Working them out on
    /// every look froze the app while a big card was loading: each tap, each thumbnail and each
    /// step of "Reading 12 of 1015" filtered the whole card up to five times over.
    private struct Shown {
        struct Key: Equatable {
            let items: Int
            let filter: PhotoFilter
            let lastTransfer: Date?
            /// "Today" and "Last 7 days" move on at midnight.
            let today: Date
            let utc: Bool
        }
        let key: Key
        let items: [CameraItem]
        let days: [DayGroup]
    }
    @ObservationIgnored private var shownCache: Shown?

    private func shown() -> Shown {
        let all = items // read even when the kept answer will do, so the view asking hears of changes
        let key = Shown.Key(items: itemsVersion, filter: filter, lastTransfer: lastTransferDate,
                            today: Calendar.current.startOfDay(for: Date()), utc: PTPDate.reportsUTC)
        if let kept = shownCache, kept.key == key { return kept }
        let matching = all.filter { shows($0, lastTransfer: key.lastTransfer) }
        let fresh = Shown(key: key, items: matching, days: Self.groupByDay(matching))
        shownCache = fresh
        return fresh
    }

    private func shows(_ item: CameraItem, lastTransfer: Date?) -> Bool {
        filter.matchesKind(item.object.kind)
            && filter.matchesDate(item.object.captureDate, lastTransfer: lastTransfer, sent: item.onIPhone != nil)
            && filter.matchesRating(item.rating) == true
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
    private(set) var selected: Set<String> = [] {
        didSet { selectionVersion &+= 1 }
    }
    @ObservationIgnored private var selectionVersion = 0

    /// What the Transfer button will send. Kept like `shown()`: the header and the dock ask for
    /// it several times on every tap.
    var toTransfer: [CameraItem] {
        let picked = selected, shown = shown()
        if let kept = toTransferCache, kept.selection == selectionVersion, kept.shown == shown.key { return kept.items }
        let items = picked.isEmpty ? [] : shown.items.filter { picked.contains($0.object.stableKey) }
        toTransferCache = (selectionVersion, shown.key, items)
        return items
    }
    @ObservationIgnored private var toTransferCache: (selection: Int, shown: Shown.Key, items: [CameraItem])?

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
            selected.subtract(items.map(\.object.stableKey))
        } else {
            selected.formUnion(Self.selectable(items).map(\.object.stableKey))
        }
    }

    func clearSelection() { selected.removeAll() }

    /// Picks photos by name and date, listed or not: one not listed yet is picked once it is
    /// (carrying on a transfer that didn't finish).
    func select(keys: [String]) { selected.formUnion(keys) }

    /// After a transfer, drop what was sent from the selection.
    func deselect(_ items: [CameraItem]) {
        selected.subtract(items.map(\.object.stableKey))
    }

    // MARK: Scanning

    /// Called whenever the connection comes (back) up.
    func connectionChanged() {
        guard connection.phase.isConnected, connection.connectionGeneration != lastGeneration else { return }
        lastGeneration = connection.connectionGeneration
        thumbFailures.removeAll()
        scheduleScan(forceRecount: true) // starts the thumbnail worker once the card is checked
    }

    /// You disconnected on purpose: forget this card's listing and selection so the
    /// connect screen shows. What's saved on disk (file details, ratings, thumbnails)
    /// stays, so the next connection fills in quickly.
    func reset() {
        scanTask?.cancel()
        scanTask = nil
        refusalRetry?.cancel()
        refusalRetries = 0
        thumbWorker?.cancel()
        wanted.removeAll()
        items.removeAll()
        selected.removeAll()
        totalOnCard = 0
        isScanning = false
        stoppedEarly = false
        checkingRatings = 0
        lastError = nil
        trustedListing = nil
        lastGeneration = -1
    }

    func scanFurther() {
        stoppedEarly = false
        scheduleScan(ignoreDateStop: true)
    }

    /// Pull to refresh: checks this connection's listing again and fills in what's missing
    /// (thumbnails, ratings). It can't find photos shot since connecting: the camera makes its
    /// list of files when the connection opens, so those show after a reconnect (the X-M5 can't
    /// shoot while connected anyway). The remembered file details stay (the spot check still
    /// drops them if the card changed). This used to delete them, even with no camera
    /// connected, so a pull while waiting to connect made the next connection describe every
    /// file again.
    func rescan() {
        guard connection.session != nil else { return }
        Log.shared.info("Checking the card again")
        refusalRetry?.cancel()
        refusalRetries = 0
        thumbFailures.removeAll()
        trustedListing = nil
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

    /// The camera refused to describe photos it had just listed, several in a row. It hasn't
    /// lost them: it's in another mode (live view that failed to start left it in remote mode,
    /// in the owner's 13 December log). Those used to count as "not a file" and hundreds of
    /// photos dropped out of the grid. Now the scan stops there, the list stays as it was, and
    /// the scan tries again a little later (2, 4, 8 s), then says so; pull to refresh tries
    /// again. Not a reconnect: the link is fine, and a camera left with a session it never
    /// closed can refuse new ones until it's switched off and on.
    private func retryAfterRefusals() {
        refusalRetries += 1
        guard refusalRetries <= 3 else {
            Log.shared.error("The camera still refuses to describe its photos; keeping the list")
            refusalRetries = 0
            lastError = "The camera stopped answering for its photos. Pull down to try again."
            return
        }
        let wait = UInt64(1) << UInt64(refusalRetries)
        Log.shared.error("The camera refused to describe photos it had just listed; keeping the list and checking again in \(wait) s")
        refusalRetry?.cancel()
        refusalRetry = Task { [weak self] in
            try? await Task.sleep(nanoseconds: wait * 1_000_000_000)
            guard let self, !Task.isCancelled, self.connection.session != nil else { return }
            self.scheduleScan()
        }
    }

    @ObservationIgnored private var refusalRetries = 0
    @ObservationIgnored private var refusalRetry: Task<Void, Never>?

    private func scan(forceRecount: Bool, ignoreDateStop: Bool) async {
        guard connection.session != nil else { return }
        isScanning = true
        refusedInARow = 0
        refusedHandles.removeAll()
        lastError = nil
        stats = ScanStats()
        defer { isScanning = false; checkingRatings = 0; RatingCache.shared.flush() }
        do {
            let count = try await camera { try await $0.objectCount() }
            if count != totalOnCard || forceRecount {
                // Keep what we already know if the card only grew (you took more photos).
                if count < totalOnCard { items.removeAll(); trustedListing = nil }
                totalOnCard = count
            }
            try await listObjects(count: count, ignoreDateStop: ignoreDateStop)
            refusalRetries = 0
            isScanning = false
            RatingCache.shared.flush()
            await prefetchThumbnails()
        } catch is CancellationError {
        } catch is ConnectionManager.NotConnected {
            // Nothing is connecting: the connection says why, and the scan runs again once it's back.
        } catch is CameraRefusingError {
            retryAfterRefusals()
        } catch {
            lastError = "\(error)"
            Log.shared.error("Scan failed: \(error)")
        }
    }

    /// Walks the card from newest to oldest so recent shots appear first, and so a date
    /// filter lets us stop once we're clearly past the photos you asked for.
    ///
    /// A file seen for the first time is described and, if it will show and its rating or
    /// thumbnail isn't saved yet, has its header read in the same camera trip. The grid is
    /// updated a few photos at a time, with their thumbnails already in place.
    private func listObjects(count: Int, ignoreDateStop: Bool) async throws {
        let lastTransfer = lastTransferDate
        let lowerBound = ignoreDateStop ? nil : filter.earliestDate(lastTransfer: lastTransfer)
        var olderInARow = 0
        stoppedEarly = false
        scanProgress = (0, count)
        guard count > 0 else { items = []; return }

        let handles = try await camera { try await $0.handles(count: count) }
        let camera = cameraKey
        var (cache, cacheDirty) = try await rememberedObjects(camera: camera, handles: handles, count: count)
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

        // Unknown order: newest first as listed, and no early stop (see below).
        let newestFirst = try await Self.listsNewestFirst(handles: handles.compactMap { $0 }, object: object)
        let order: [Int] = newestFirst != false ? Array(0..<count) : Array((0..<count).reversed())

        var policy = HeaderPolicy(filter: filter, lastTransfer: lastTransfer, camera: camera)
        var inlineThumbnails = Self.inlineThumbnails
        checkingRatings = known.values.filter { policy.needsRating($0.object, rating: savedRating($0.object)) }.count
        var batch = PublishBatcher()
        var result: [CameraItem] = []
        func publishBatch() {
            publish(result, keepingOlderThan: known)
            if batch.waiting > 0, stats.firstShown == nil { stats.firstShown = stats.elapsed }
            batch.published()
        }

        var progressShown = Date()
        for (done, index) in order.enumerated() {
            // Remembered photos go by without waiting on the camera: let taps and scrolling in
            // now and then, rather than holding the screen for the whole card.
            if done % 25 == 24 { await Task.yield() }
            try Task.checkCancellation()
            // A few times a second is as fast as anyone reads it.
            if done == 0 || done + 1 == count || Date().timeIntervalSince(progressShown) >= 0.25 {
                scanProgress = (done + 1, count)
                progressShown = Date()
            }
            guard let handle = handles[index] else { continue }

            let obj: CameraObject
            if let remembered = known[handle]?.object ?? cache[handle] {
                obj = remembered
                let rating = savedRating(obj)
                if policy.wantsHeader(obj, rating: rating, thumbnailKnown: hasThumbnail(obj)) {
                    await yieldToThumbnails()
                    try await loadVisuals(obj)
                    if known[handle] != nil, policy.needsRating(obj, rating: rating) { checkingRatings = max(0, checkingRatings - 1) }
                }
            } else {
                await yieldToThumbnails()
                let p = policy
                guard let found = try await describe(handle, read: { p.firstRead($0) }) else { continue }
                // Cancelled while waiting on the camera: a newer scan owns the list now.
                try Task.checkCancellation()
                obj = found.object
                cache[handle] = obj
                cacheDirty = true
                if found.start != nil { await measureGetThumbOnce(obj, header: found) }
                if policy.wantsHeader(obj, rating: savedRating(obj), thumbnailKnown: hasThumbnail(obj)) {
                    try await loadVisuals(obj, described: true, start: found.start)
                }
            }
            let item = makeItem(obj, from: known[handle])
            result.append(item)

            // Show new photos a few at a time; save what we learned now and then, so a
            // dropped connection doesn't lose it.
            if known[handle] == nil, shows(item, lastTransfer: lastTransfer) {
                batch.add()
                if inlineThumbnails > 0 {
                    inlineThumbnails -= 1
                    policy.thumbnails = inlineThumbnails > 0
                }
            }
            if batch.isDue() { publishBatch() }
            if cacheDirty, result.count % 96 == 0 { ObjectCache.save(cache, camera: camera); cacheDirty = false }

            // Only once the order is known: walking an oldest-first card from the wrong end, the
            // first 20 photos are all old, and the scan stopped before reaching the new ones.
            if newestFirst != nil, let lowerBound, let date = item.object.captureDate {
                olderInARow = date < lowerBound ? olderInARow + 1 : 0
                if olderInARow >= 20 {
                    stoppedEarly = done + 1 < count
                    break
                }
            }
        }
        try Task.checkCancellation()
        publishBatch()
        Log.shared.info(stats.listing(files: result.count, of: count))
    }

    /// What we know about each handle from earlier scans and earlier connections, if the
    /// card still matches. Both the list on screen and the saved memory are checked: after
    /// photos are deleted or another card goes in, a handle can name a different file, and
    /// trusting it would show (and transfer) the wrong photo. Any difference throws both away.
    /// A remembered list goes on screen before the check, which takes it back if the card
    /// changed; nothing is read from the camera for it until the check has passed.
    /// Returns the memory, trimmed to handles on the card, and whether it needs saving.
    private func rememberedObjects(camera: String, handles: [UInt32?], count: Int) async throws -> ([UInt32: CameraObject], Bool) {
        let present = handles.compactMap { $0 }
        var remembered = await ObjectCache.load(camera: camera)
        let saved = remembered.count
        for item in items { remembered[item.id] = item.object }
        let onCard = Set(present)
        remembered = remembered.filter { onCard.contains($0.key) }
        var dirty = remembered.count != saved

        let generation = connection.connectionGeneration
        if let t = trustedListing, t.generation == generation, t.count == count {
            return (remembered, dirty)
        }
        if items.isEmpty { showRemembered(remembered, handles: present) }
        let checkStart = Date()
        // A transfer already found a photo under another handle: no spot check can vouch for it.
        var matches = false
        if !knownChanged {
            matches = try await Self.rememberedStillMatches(remembered, handles: present) { handle in
                let object = try await self.info(handle)
                // A photo listed a moment ago that the camera won't describe: it's refusing
                // (see `retryAfterRefusals`), not showing that the card changed.
                if object == nil, self.refusedInARow > 0 { throw CameraRefusingError() }
                return object
            }
        }
        try Task.checkCancellation()
        knownChanged = false
        if !matches {
            Log.shared.info("Card changed since last time; reading it again")
            items.removeAll()
            remembered = [:]
            dirty = saved > 0
        } else if !remembered.isEmpty {
            Log.shared.info("Card has \(count) files; using \(remembered.count) remembered (checked in \(ms(Date().timeIntervalSince(checkStart))))")
        }
        trustedListing = (generation, count)
        startThumbWorker()
        return (remembered, dirty)
    }

    /// Puts the remembered list on screen in the card's order, without asking the camera.
    private func showRemembered(_ remembered: [UInt32: CameraObject], handles: [UInt32]) {
        let ends = handles.filter { remembered[$0] != nil }
        guard let first = ends.first.flatMap({ remembered[$0] }), let last = ends.last.flatMap({ remembered[$0] }) else { return }
        let ordered = Self.listsNewestFirst(first: first, last: last) ? handles : Array(handles.reversed())
        items = ordered.compactMap { remembered[$0] }.map { makeItem($0) }
        if !matching.isEmpty { stats.firstShown = stats.elapsed }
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
            guard let now = try await fetch(h), let then = remembered[h], now.isSameFile(as: then) else { return false }
        }
        return true
    }

    /// A remembered handle names another file now: photos were deleted or the card swapped
    /// since the spot check. Start over without the memory. While a transfer has the camera the
    /// photos stay on screen (the scan waits for the transfer, and the transfer checks each
    /// photo itself before sending it); they're read again once it's over.
    private func cardChanged() {
        guard listingTrusted else { return } // already starting over
        Log.shared.info("Card changed under a remembered photo; reading it again")
        if cameraPauses == 0 { items.removeAll() }
        // Requests for the old list would each find their photo changed and start over again.
        wanted.removeAll()
        trustedListing = nil
        forgetRemembered = true
        scheduleScan(forceRecount: true)
    }

    /// A transfer found one of its photos under another handle: the card changed while the
    /// camera was off (photos shot or deleted, and the camera numbered its list afresh). Once
    /// the transfer is over the card is read again from scratch, whatever the spot check says.
    func cardChangedUnderTransfer() {
        Log.shared.info("Card changed under the transfer; reading it again once it's over")
        wanted.removeAll()
        trustedListing = nil
        forgetRemembered = true
        knownChanged = true
        scheduleScan(forceRecount: true)
    }

    /// Set by `cardChangedUnderTransfer`: the next check of the remembered listing fails.
    @ObservationIgnored private var knownChanged = false

    /// A camera call for the library's background work (scan, thumbnails, previews).
    /// Unlike a bare `withSession`, it never dials the camera: after you disconnect, or the
    /// app closes the session for the background, it stops instead of reconnecting.
    /// A link that drops mid-call is still retried once the connection loop is back.
    /// While a transfer runs it waits (see `pauseCameraWork`), unless `duringTransfer` is set.
    private func camera<T>(retries: Int = 2, duringTransfer: Bool = false,
                           _ body: (CameraSession) async throws -> T) async throws -> T {
        while cameraPauses > 0 && !duringTransfer {
            try await Task.sleep(nanoseconds: 250_000_000) // throws once cancelled
        }
        guard connection.session != nil else { throw CancellationError() }
        return try await connection.withSession(retries: retries, body)
    }

    /// Transfers pause the scan, header reads and thumbnails, so the camera spends the run on
    /// the files being sent: every command slipped in between two files is time it isn't
    /// sending. Opening a photo still works. Pauses nest; work carries on once all are resumed.
    func pauseCameraWork() { cameraPauses += 1 }
    func resumeCameraWork() { cameraPauses = max(0, cameraPauses - 1) }
    @ObservationIgnored private var cameraPauses = 0

    /// GetObjectInfo, plus the first bytes of the file when `read` asks for them, in one
    /// camera trip. nil for entries the camera won't describe (folders and the like).
    /// Connection problems still throw so the caller reconnects.
    private func describe(_ handle: UInt32, read: @escaping @Sendable (CameraObject) -> UInt32? = { _ in nil }) async throws -> CameraSession.Described? {
        // Refused once this scan: not asked again (finding the list order asks for the ends
        // before the walk reaches them, and vcam refuses its first two entries every time).
        guard !refusedHandles.contains(handle) else { return nil }
        do {
            let found = try await camera { try await $0.objectInfo(handle: handle, thenRead: read) }
            refusedInARow = 0
            stats.add(found)
            let obj = found.object
            return obj.filename.isEmpty || obj.format == 0x3001 /* folder */ ? nil : found
        } catch let e as CameraError where !e.isConnectionLost && !e.isCancelled {
            // The odd entry the camera won't describe is skipped; several in a row means the
            // camera is refusing (see `retryAfterRefusals`).
            if e.code == Int32(DS_ERR_CHECK_CODE), refusedHandles.insert(handle).inserted {
                refusedInARow += 1
                if refusedInARow >= 3 { throw CameraRefusingError() }
            }
            Log.shared.verbose("Skipping handle \(handle): \(e)")
            return nil
        }
    }

    /// Check-code refusals from GetObjectInfo since the last photo the camera described, each
    /// handle counted once.
    @ObservationIgnored private var refusedInARow = 0
    /// The handles refused this scan.
    @ObservationIgnored private var refusedHandles: Set<UInt32> = []

    private func info(_ handle: UInt32) async throws -> CameraObject? {
        try await describe(handle)?.object
    }

    /// Which way the camera lists, from the nearest photo it will describe at each end of
    /// `handles` (up to five in: it may refuse the odd entry there, as vcam does its first
    /// two). nil if that can't be told. It used to describe only the very ends, and when one
    /// failed assume oldest first; with a date filter on, the scan then stopped early from
    /// the wrong end ("Listed 49 of 122 files", none to show under Today).
    static func listsNewestFirst(handles: [UInt32], object: (UInt32) async throws -> CameraObject?) async throws -> Bool? {
        guard handles.count > 1 else { return true }
        func nearest(_ end: [UInt32]) async throws -> CameraObject? {
            for handle in end.prefix(5) { if let found = try await object(handle) { return found } }
            return nil
        }
        guard let first = try await nearest(handles), let last = try await nearest(Array(handles.reversed())),
              first.handle != last.handle else { return nil }
        return listsNewestFirst(first: first, last: last)
    }

    /// Cameras differ: the X App-style gallery list is newest first, the older one oldest first.
    /// Comparing both ends of the list tells which.
    static func listsNewestFirst(first: CameraObject, last: CameraObject) -> Bool {
        if let a = first.captureDate, let b = last.captureDate, a != b { return a > b }
        // Same timestamp: fall back to the file number (DSCF1234).
        return fileNumber(first.filename) > fileNumber(last.filename)
    }

    static func fileNumber(_ name: String) -> Int {
        Int(name.filter(\.isNumber)) ?? 0
    }

    /// An item for `obj` with what's saved about it: its rating, and whether it's on this
    /// iPhone already.
    private func makeItem(_ obj: CameraObject, from existing: CameraItem? = nil) -> CameraItem {
        var item = existing ?? CameraItem(object: obj)
        if let rating = RatingCache.shared.rating(camera: cameraKey, object: obj) {
            item.rating = rating
            item.ratingChecked = true
        }
        item.onIPhone = TransferLedger.shared.copy(camera: cameraKey, object: obj)
        item.alreadyTransferred = countsAsOnIPhone(item)
        return item
    }

    private func savedRating(_ obj: CameraObject) -> Int? {
        RatingCache.shared.rating(camera: cameraKey, object: obj)
    }

    private func publish(_ newest: [CameraItem], keepingOlderThan known: [UInt32: CameraItem]) {
        let seen = Set(newest.map(\.id))
        // Keep what changed meanwhile: ratings read by the thumbnail loader, photos
        // transferred while the scan ran.
        let current = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let fresh = newest.map { n -> CameraItem in
            guard let c = current[n.id], c.object.isSameFile(as: n.object) else { return n }
            var merged = n
            if c.ratingChecked && !n.ratingChecked {
                merged.rating = c.rating
                merged.ratingChecked = true
            }
            merged.onIPhone = TransferSize.best(n.onIPhone, c.onIPhone)
            merged.alreadyTransferred = countsAsOnIPhone(merged)
            return merged
        }
        let rest = items.filter { !seen.contains($0.id) && known[$0.id] != nil }
        items = fresh + rest
    }

    private func setRating(_ rating: Int, for object: CameraObject) {
        if let i = items.firstIndex(where: { $0.id == object.handle && $0.object.isSameFile(as: object) }),
           items[i].rating != rating || !items[i].ratingChecked {
            var item = items[i]
            item.rating = rating
            item.ratingChecked = true
            items[i] = item // one change, not two: each has the grid look at its list again
        }
        RatingCache.shared.set(rating, camera: cameraKey, object: object)
    }

    /// The start of a photo's file, parsed: rating, orientation and the small thumbnail
    /// the camera embeds in the header. `data` is what was read (ranges point into it).
    /// `first` is the start of the file, when it was read along with the file's info.
    private func readHeader(_ obj: CameraObject, first: Data?) async throws -> (data: Data, result: RatingReader.Result)? {
        switch obj.kind {
        case .jpeg:
            return try await readJPEGHeader(handle: obj.handle, at: 0, limit: obj.size, first: first)
        case .raw:
            // RAF files carry a full JPEG preview; its offset is a big-endian u32 at byte 84.
            var header = first ?? Data()
            if header.count < 92 { header = try await readBytes(obj.handle, offset: 0, length: 160) }
            guard header.count >= 92 else { return nil }
            let off = header[header.startIndex + 84..<header.startIndex + 88].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            guard off > 0, off < obj.size else { return nil }
            return try await readJPEGHeader(handle: obj.handle, at: off, limit: obj.size - off, first: nil)
        default:
            return nil // HEIF/video ratings aren't read yet; they count as unrated.
        }
    }

    private func readJPEGHeader(handle: UInt32, at offset: UInt32, limit: UInt32, first: Data?) async throws -> (data: Data, result: RatingReader.Result)? {
        var length: UInt32 = min(HeaderPolicy.jpegHeaderBytes, limit)
        var pending = first
        while true {
            let len = length
            let data: Data
            if let p = pending { data = p } else { data = try await readBytes(handle, offset: offset, length: len) }
            pending = nil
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

    /// A read that couldn't ride along with the file's info (a RAF's preview, a header longer
    /// than expected). The bridge describes the file again first if anything came between.
    private func readBytes(_ handle: UInt32, offset: UInt32, length: UInt32) async throws -> Data {
        let start = Date()
        defer { stats.extraRead(Date().timeIntervalSince(start)) }
        return try await camera { try await $0.readBytes(handle: handle, offset: offset, length: length) }
    }

    // MARK: Thumbnails

    @ObservationIgnored private var slots: [String: ThumbSlot] = [:]
    /// Thumbnails wanted on screen, most recently wanted last (loaded first).
    @ObservationIgnored private var wanted: [CameraItem] = []
    @ObservationIgnored private var thumbWorker: Task<Void, Never>?
    @ObservationIgnored private var thumbFailures: [String: Int] = [:]
    /// Header reads under way, shared so the scan, the prefetch and on-screen cells never
    /// read the same one twice.
    @ObservationIgnored private let reads = InFlight<String>()
    @ObservationIgnored private var measuredGetThumb = false

    /// How many new photos per scan get their thumbnail read with their info when the filter
    /// doesn't need their ratings: a few screens' worth. After that a big card lists at info
    /// speed (~75 ms a file rather than ~460) and the prefetch fills in the rest.
    static let inlineThumbnails = 30

    /// The slot a cell watches for this item's thumbnail.
    func thumbSlot(for item: CameraItem) -> ThumbSlot { slot(item.object.stableKey) }

    private func slot(_ key: String) -> ThumbSlot {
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

    /// Headers are read only once this connection's handles have been checked against what's
    /// remembered; before that a renumbered card could file another photo's thumbnail here.
    private var listingTrusted: Bool { trustedListing?.generation == connection.connectionGeneration }

    private func startThumbWorker() {
        guard thumbWorker == nil, !wanted.isEmpty, connection.session != nil, listingTrusted else { return }
        thumbWorker = Task { [weak self] in
            await self?.runThumbWorker()
            self?.thumbWorker = nil
            // Something may have been wanted while the last one finished.
            if let self, !self.wanted.isEmpty, self.connection.session != nil { self.startThumbWorker() }
        }
    }

    private func runThumbWorker() async {
        defer { RatingCache.shared.flush() } // ratings read along the way
        while listingTrusted, let item = wanted.popLast() {
            guard connection.session != nil, !Task.isCancelled else {
                wanted.append(item) // try again once reconnected
                return
            }
            guard !hasThumbnail(item.object) else { continue }
            do {
                try await loadVisuals(item.object)
            } catch let e as CameraError where e.isConnectionLost {
                // Out of retries (GetThumb has none): close the dead session so the
                // connection loop reconnects; `connectionChanged` restarts this worker.
                connection.reportConnectionLost(e)
                wanted.append(item)
                return
            } catch is CancellationError, is ConnectionManager.NotConnected {
                wanted.append(item)
                return
            } catch is CameraRefusingError {
                wanted.append(item)
                retryAfterRefusals() // the scan that follows starts this worker again
                return
            } catch {
                Log.shared.verbose("Thumbnail \(item.object.filename) failed: \(error)")
            }
        }
    }

    /// After the listing: thumbnails for photos that show but don't have one yet, newest
    /// first, so scrolling finds them ready. On-screen cells still go first.
    private func prefetchThumbnails() async {
        let todo = matching.filter { !hasThumbnail($0.object) }
        guard !todo.isEmpty else { return }
        let start = Date()
        var fetched = 0
        for item in todo {
            guard !Task.isCancelled, connection.session != nil else { break }
            guard !hasThumbnail(item.object) else { continue }
            await yieldToThumbnails()
            do {
                try await loadVisuals(item.object)
                fetched += 1
            } catch is CameraRefusingError {
                retryAfterRefusals()
                break
            } catch {
                break // lost link, a newer scan, or the card changed: the next scan carries on
            }
        }
        RatingCache.shared.flush()
        Log.shared.info("Prefetched \(fetched) of \(todo.count) thumbnails in \(secs(Date().timeIntervalSince(start))); scan took \(secs(stats.elapsed)) in all")
    }

    /// Lets thumbnails for what's on screen go first; the scan carries on between them.
    private func yieldToThumbnails() async {
        var waited = 0
        while thumbWorker != nil, !wanted.isEmpty, waited < 100 {
            try? await Task.sleep(nanoseconds: 30_000_000)
            waited += 1
        }
    }

    /// The thumbnail is on screen, saved, or given up on.
    private func hasThumbnail(_ obj: CameraObject) -> Bool {
        let key = obj.stableKey
        return slots[key]?.image != nil || thumbFailures[key, default: 0] >= 2 || ThumbDisk.exists(camera: cameraKey, key: key)
    }

    /// Reads a photo's rating and thumbnail unless both are known. The scan, the prefetch and
    /// on-screen cells all come through here, and a read under way is shared, so no header is
    /// read twice. `described`: its info was just fetched, with `start` read along with it.
    private func loadVisuals(_ obj: CameraObject, described: Bool = false, start: Data? = nil) async throws {
        try await reads.run(obj.stableKey) { [self] in
            guard savedRating(obj) == nil || !hasThumbnail(obj) else { return }
            try await fetchVisuals(obj, described: described, start: start)
        }
    }

    /// Everything a cell needs in one camera trip: for JPEG and RAF the header (rating,
    /// orientation and embedded thumbnail), otherwise the camera's own thumbnail. Saves the
    /// rating, and puts the thumbnail in its slot and on disk.
    private func fetchVisuals(_ obj: CameraObject, described: Bool, start: Data?) async throws {
        let key = obj.stableKey
        let wantsImage = !hasThumbnail(obj)
        do {
            var first = start
            if !described {
                // Describe it with the read riding along: newer bodies need the info first
                // anyway, and it proves the handle still names this file.
                let length = HeaderPolicy.headerLength(obj)
                guard let found = try await describe(obj.handle, read: { $0.isSameFile(as: obj) ? length : nil }) else {
                    thumbFailures[key, default: 0] += 1
                    return
                }
                guard found.object.isSameFile(as: obj) else {
                    cardChanged()
                    throw CancellationError()
                }
                first = found.start
            }
            var orientation = 1
            var imageSize: CGSize?
            var image: UIImage?
            if let header = try await readHeader(obj, first: first) {
                setRating(header.result.rating ?? 0, for: obj)
                orientation = header.result.orientation ?? 1
                imageSize = header.result.pixelSize
                if wantsImage, let range = header.result.thumbnail, range.upperBound <= header.data.count {
                    let s = header.data.startIndex
                    image = Self.thumbnail(header.data[(s + range.lowerBound)..<(s + range.upperBound)],
                                           orientation: orientation, imageSize: imageSize)
                }
            } else {
                setRating(0, for: obj) // HEIF/video ratings aren't read yet; they count as unrated.
            }
            guard wantsImage else { return }
            if image == nil, let data = try await camera(retries: 0, { try await $0.thumbnail(handle: obj.handle) }) {
                image = Self.thumbnail(data, orientation: orientation, imageSize: imageSize)
            }
            guard let image else {
                thumbFailures[key, default: 0] += 1
                return
            }
            slot(key).image = image
            ThumbDisk.save(image, camera: cameraKey, key: key)
        } catch let e as CameraError where !e.isConnectionLost && !e.isCancelled {
            Log.shared.verbose("Thumbnail \(obj.filename) failed: \(e)")
            thumbFailures[key, default: 0] += 1
        }
    }

    /// Once per run: how long the camera's own thumbnail (GetThumb) takes next to a header
    /// read, so any switch to it is decided on numbers. Asked straight after the header read,
    /// while the file is still the one described last, so no extra info call is needed.
    private func measureGetThumbOnce(_ obj: CameraObject, header: CameraSession.Described) async {
        guard !measuredGetThumb, obj.kind == .jpeg, let bytes = header.start?.count else { return }
        measuredGetThumb = true
        let start = Date()
        let thumb = try? await camera(retries: 0) { try await $0.thumbnail(handle: obj.handle) }
        let took = Date().timeIntervalSince(start)
        Log.shared.info("GetThumb on \(obj.filename): \(thumb?.count ?? 0) bytes in \(ms(took)); its header read: \(bytes) bytes in \(ms(header.readTime))")
    }

    /// A camera thumbnail ready for the grid: letterbox bands cut off, turned upright.
    static func thumbnail(_ data: Data, orientation: Int, imageSize: CGSize?) -> UIImage? {
        guard let decoded = UIImage(data: data), let cg = decoded.cgImage else { return nil }
        return upright(UIImage(cgImage: trimLetterbox(cg, imageSize: imageSize)), exifOrientation: orientation)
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
        // The listing may have been read again since the lightbox opened, under new handles.
        let object = items.first { $0.object.stableKey == key }?.object ?? item.object
        var tries = 0
        while true {
            tries += 1
            do {
                // You asked for this one: it goes between two files of a transfer. Its handle is
                // checked first: after the card changed it can name another photo, whose picture
                // would be filed here (and in the grid, and on disk) under this one's name.
                try await camera(retries: 1, duringTransfer: true) { session in
                    guard try await session.objectInfo(handle: object.handle).isSameFile(as: object) else { throw CardChangedError() }
                    try await session.download(handle: object.handle, fullSize: false, to: file) { _, _ in }
                }
                break
            } catch let e as CameraError where e.isCancelled && tries < 5 && !Task.isCancelled {
                // A transfer's Stop cancels whatever the camera is doing, this preview too, and
                // the lightbox was left with the blurry thumbnail. Ask again once it's through.
                try? FileManager.default.removeItem(at: file)
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            } catch {
                try? FileManager.default.removeItem(at: file)
                if error is CardChangedError { cardChanged() }
                return nil
            }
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

    /// `object` went across. Found by name and date, not handle: after the card changed under
    /// a transfer the listing still has the old handles until it's read again.
    func markTransferred(_ object: CameraObject, size: TransferSize = .original) {
        let key = object.stableKey
        for i in items.indices where items[i].object.stableKey == key {
            items[i].onIPhone = TransferSize.best(items[i].onIPhone, size)
            items[i].alreadyTransferred = countsAsOnIPhone(items[i])
        }
        selected.remove(key)
    }

    /// Re-reads what's on this iPhone from the ledger, and what counts at the size picked now.
    /// Call it after forgetting the history or changing the transfer size.
    func refreshTransferredFlags() {
        items = items.map { item in
            var item = item
            item.onIPhone = TransferLedger.shared.copy(camera: cameraKey, object: item.object)
            item.alreadyTransferred = countsAsOnIPhone(item)
            return item
        }
    }

    private func countsAsOnIPhone(_ item: CameraItem) -> Bool {
        TransferSize.isOnIPhone(copy: item.onIPhone, kind: item.object.kind,
                                wanted: connection.transferSize, cameraResizes: connection.cameraResizes)
    }

    #if DEBUG
    /// A listing without a camera, for tests.
    func listForTests(_ objects: [CameraObject]) { items = objects.map { makeItem($0) } }
    func rateForTests(_ object: CameraObject, _ rating: Int) { setRating(rating, for: object) }
    #endif
}

/// Thumbnails saved in Caches so reconnecting shows them straight away.
enum ThumbDisk {
    static let directory: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        // v2: letterbox bands trimmed. v3: keys without the size (see `stableKey`). Drop older ones.
        for old in ["thumbs", "thumbs-v2"] {
            let url = caches.appendingPathComponent(old, isDirectory: true)
            DispatchQueue.global(qos: .utility).async { try? FileManager.default.removeItem(at: url) }
        }
        let dir = caches.appendingPathComponent("thumbs-v3", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static func url(camera: String, key: String) -> URL {
        let safe = String("\(camera)_\(key)".map { $0.isLetter || $0.isNumber ? $0 : "_" })
        return directory.appendingPathComponent(safe + ".jpg")
    }

    /// Safe from any thread (the scan asks on the camera queue).
    static func exists(camera: String, key: String) -> Bool {
        FileManager.default.fileExists(atPath: url(camera: camera, key: key).path)
    }

    static func save(_ image: UIImage, camera: String, key: String) {
        let file = url(camera: camera, key: key)
        guard let data = image.jpegData(compressionQuality: 0.8) else { return }
        DispatchQueue.global(qos: .utility).async { try? data.write(to: file, options: .atomic) }
    }
}

/// Which photos get their header read as soon as they're found. Plain values, so it can be
/// asked on the camera queue straight after GetObjectInfo.
struct HeaderPolicy: Sendable {
    var filter: PhotoFilter
    var lastTransfer: Date?
    var camera: String
    /// Read headers for thumbnails too, not only for ratings the filter needs.
    var thumbnails = true

    /// The X-M5 writes a ~64 KB EXIF segment (with the thumbnail), then the XMP with the
    /// rating, ending near 78 KB. Reading 96 KB gets both in one trip instead of two.
    static let jpegHeaderBytes: UInt32 = 98_304

    /// The filter needs this photo's rating to decide, and it isn't known yet.
    func needsRating(_ obj: CameraObject, rating: Int?) -> Bool {
        filter.needsRating && rating == nil && passesKindAndDate(obj)
    }

    /// Worth reading the header now: the filter needs the rating, or the photo will show and
    /// has no thumbnail yet.
    func wantsHeader(_ obj: CameraObject, rating: Int?, thumbnailKnown: Bool) -> Bool {
        if needsRating(obj, rating: rating) { return true }
        return thumbnails && !thumbnailKnown && passesKindAndDate(obj) && filter.matchesRating(rating) != false
    }

    /// What to read along with a new file's info: the start of its header, if it's wanted.
    func firstRead(_ obj: CameraObject) -> UInt32? {
        let rating = RatingCache.shared.rating(camera: camera, object: obj)
        let saved = ThumbDisk.exists(camera: camera, key: obj.stableKey)
        return wantsHeader(obj, rating: rating, thumbnailKnown: saved) ? Self.headerLength(obj) : nil
    }

    /// How much of a file's start holds what we read: a JPEG's header, or the short RAF header
    /// that points at its JPEG preview. nil for kinds whose header isn't read.
    static func headerLength(_ obj: CameraObject) -> UInt32? {
        switch obj.kind {
        case .jpeg: return min(jpegHeaderBytes, obj.size)
        case .raw: return 160
        default: return nil
        }
    }

    private func passesKindAndDate(_ obj: CameraObject) -> Bool {
        filter.matchesKind(obj.kind)
            && filter.matchesDate(obj.captureDate, lastTransfer: lastTransfer,
                                  sent: filter.date != .sinceLastTransfer || TransferLedger.shared.contains(camera: camera, object: obj))
    }
}

/// The camera refused to describe several photos it had just listed (see
/// `CameraLibrary.retryAfterRefusals`).
struct CameraRefusingError: Error {}

/// A handle names another file than the one asked for: the card changed under the app.
struct CardChangedError: LocalizedError {
    var errorDescription: String? { "Changed on the camera" }
}

/// When the scan shows what it found: once `size` new photos are waiting, or `maxWait` after
/// it last did, so the grid fills a few at a time with thumbnails in place rather than cell by
/// cell. A new photo takes the X-M5 about 0.46 s, so 1 s comes to about a row of three.
struct PublishBatcher {
    let size: Int
    let maxWait: TimeInterval
    private(set) var waiting = 0
    private var last: Date

    init(size: Int = 6, maxWait: TimeInterval = 1, now: Date = Date()) {
        self.size = size
        self.maxWait = maxWait
        last = now
    }

    mutating func add() { waiting += 1 }

    func isDue(now: Date = Date()) -> Bool {
        waiting >= size || (waiting > 0 && now.timeIntervalSince(last) >= maxWait)
    }

    mutating func published(now: Date = Date()) {
        waiting = 0
        last = now
    }
}

/// One piece of work per key at a time: a second caller for the same key waits for the one
/// under way instead of starting it again.
@MainActor
final class InFlight<Key: Hashable> {
    private var running: [Key: Task<Void, Error>] = [:]

    func run(_ key: Key, _ work: @escaping @MainActor () async throws -> Void) async throws {
        if let task = running[key] { return try await task.value }
        let task = Task { try await work() }
        running[key] = task
        defer { running[key] = nil }
        try await task.value
    }
}

/// Where a scan's camera time went: a few lines in the log per scan, not one per photo.
struct ScanStats {
    let start = Date()
    private(set) var described = 0
    private(set) var describeTime: TimeInterval = 0
    /// Header reads done together with the file's info.
    private(set) var headers = 0
    private(set) var headerTime: TimeInterval = 0
    /// Reads that couldn't go with the info (RAF previews, longer headers, failed reads).
    private(set) var extraReads = 0
    private(set) var extraTime: TimeInterval = 0
    /// Seconds from the start of the scan until photos first showed.
    var firstShown: TimeInterval?

    var elapsed: TimeInterval { Date().timeIntervalSince(start) }

    mutating func add(_ d: CameraSession.Described) {
        described += 1
        describeTime += d.infoTime
        if d.start != nil {
            headers += 1
            headerTime += d.readTime
        }
    }

    mutating func extraRead(_ seconds: TimeInterval) {
        extraReads += 1
        extraTime += seconds
    }

    func listing(files: Int, of count: Int) -> String {
        var s = "Listed \(files) of \(count) files in \(secs(elapsed)): \(described) described"
        if described > 0 { s += " (avg \(ms(describeTime / Double(described))))" }
        s += ", \(headers) headers read"
        if headers > 0 { s += " (avg \(ms(headerTime / Double(headers))))" }
        if extraReads > 0 { s += ", \(extraReads) extra reads (avg \(ms(extraTime / Double(extraReads))))" }
        s += firstShown.map { "; first photos shown after \(secs($0))" } ?? "; none to show"
        return s
    }
}

/// "385 ms" and "1.4 s", for the log.
private func ms(_ seconds: TimeInterval) -> String { "\(Int((seconds * 1000).rounded())) ms" }
private func secs(_ seconds: TimeInterval) -> String { String(format: "%.1f s", seconds) }
