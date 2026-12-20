import Foundation
import Observation
import Photos

/// Downloads files from the camera and saves them to Photos, one at a time, in order. Each
/// save overlaps the next download (see `SaveQueue`), and the library leaves the camera alone
/// for the whole run.
/// Survives disconnects: if the link drops mid-file, it waits for the reconnect and
/// carries on from where that file stopped. Finished files are recorded so nothing is saved twice.
@MainActor
@Observable
final class TransferQueue {
    enum ItemState: Equatable {
        case waiting
        case downloading(Double)
        case saving
        case done
        case failed(String)
    }

    struct Entry: Identifiable {
        /// Its object (and handle) can change mid-run if the card changed (see `relocate`).
        var item: CameraItem
        var state: ItemState = .waiting
        /// By name and date, not handle: a handle can name another photo after the card changed.
        var id: String { item.object.stableKey }
    }

    /// How a run ended, for the card under the photos.
    struct Summary: Equatable {
        enum Outcome { case finished, finishedWithFailures, stopped, noPermission }
        /// Which run (see `runID`): two runs that end alike still get a card each.
        let run: Int
        let outcome: Outcome
        let text: String
    }

    private(set) var entries: [Entry] = []
    private(set) var isRunning = false
    private(set) var statusText = ""
    private(set) var summary: Summary?
    /// Counts runs started, so a card can be dismissed for one run and not the next.
    private(set) var runID = 0
    var lastSummary: String? { summary?.text }

    /// A run the app didn't see to the end last time (it was ended mid-run), for the "didn't
    /// finish" card. nil once you carry on, close the card, or start another run.
    private(set) var unfinished: UnfinishedRun?
    /// Why the run is paused (see `pause(reason:now:)`), or nil.
    private(set) var pausedReason: String?
    /// Paused, with the rest waiting for `resume()`.
    var isPaused: Bool { pausedReason != nil && !isRunning }

    private let connection: ConnectionManager
    private let library: CameraLibrary
    private let runStore: UnfinishedRunStore
    private var task: Task<Void, Never>?
    /// This run as it's kept on disk, updated as photos are saved.
    @ObservationIgnored private var record: UnfinishedRun?
    /// Asks for permission to add to Photos (tests answer for it).
    @ObservationIgnored var photosAccess: () async -> Bool = { await PhotoSaver.requestAccess() }

    init(connection: ConnectionManager, library: CameraLibrary, runStore: UnfinishedRunStore = .shared) {
        self.connection = connection
        self.library = library
        self.runStore = runStore
        Self.removeLeftoverDownloads()
        if let run = runStore.load() {
            unfinished = run
            record = run
            Log.shared.info("The last transfer didn't finish: \(run.saved.count) of \(run.keys.count) saved\(run.paused.map { " (paused: \($0))" } ?? "")")
            // A photo that failed before newer ones were saved stays in "Since last transfer"
            // (the run never got to its end, which sees to that).
            if let oldest = run.unsent.first?.split(separator: "|").last {
                TransferLedger.shared.keepListed(camera: run.camera, dateString: String(oldest))
            }
        }
    }

    /// "Last transfer didn't finish: 7 of 120 saved."
    nonisolated static func unfinishedText(_ run: UnfinishedRun) -> String {
        "Last transfer didn't finish: \(run.saved.count) of \(run.keys.count) saved."
    }

    /// Picks the photos the unfinished run hadn't saved, so Transfer sends them. One that
    /// isn't listed yet is picked once it is. The record stays on disk until a run starts.
    func carryOn() {
        guard let run = unfinished else { return }
        Log.shared.info("Carrying on the last transfer: \(run.unsent.count) photos picked")
        library.select(keys: run.unsent)
        unfinished = nil
    }

    /// The "didn't finish" card was closed: forget that run.
    func closeUnfinished() {
        guard unfinished != nil else { return }
        unfinished = nil
        forgetRecord()
    }

    /// A run's card was closed. A stopped run was kept on disk in case the app was ended
    /// before you saw how far it got; now you have.
    func summaryClosed() {
        guard !isRunning, !isPaused else { return }
        forgetRecord()
    }

    private func forgetRecord() {
        record = nil
        runStore.remove()
    }

    /// What each photo's cell shows for the transfer, by `stableKey` (see `cellStates(_:running:)`).
    var cellStates: [String: ItemState] { Self.cellStates(entries, running: isRunning) }

    /// While a run is going, every photo in it. Once it's over, only how it went for the photos
    /// it reached: sent, or failed. A stopped run's photos it never got to are plain photos
    /// again, with their selection circle; they used to stay "waiting", which shows no circle,
    /// so they could never be picked again. Keyed by name and date: by handle, a run's ticks
    /// landed on other photos once the card changed and the camera numbered it afresh.
    nonisolated static func cellStates(_ entries: [Entry], running: Bool) -> [String: ItemState] {
        var states: [String: ItemState] = [:]
        for entry in entries where states[entry.id] == nil {
            switch entry.state {
            case .done, .failed: states[entry.id] = entry.state
            case .waiting, .downloading, .saving: if running { states[entry.id] = entry.state }
            }
        }
        return states
    }

    /// Disconnect: this session's marks don't carry over to the next connection, where what was
    /// sent shows as on this iPhone instead. A run that's still stopping is cleared once it has
    /// stopped.
    func forgetResults() {
        if isRunning {
            forgetWhenStopped = true
        } else {
            entries.removeAll()
            pausedReason = nil // a paused run ends here (it stays on disk as unfinished)
        }
    }

    @ObservationIgnored private var forgetWhenStopped = false

    var doneCount: Int { entries.filter { $0.state == .done }.count }
    var failedCount: Int { entries.filter { if case .failed = $0.state { return true } else { return false } }.count }

    /// 0...1 across the whole batch, weighting each file by size.
    var overallProgress: Double {
        let total = entries.reduce(0.0) { $0 + Double($1.item.object.size) }
        guard total > 0 else { return 0 }
        let done = entries.reduce(0.0) { acc, e in
            switch e.state {
            case .done, .saving, .failed: return acc + Double(e.item.object.size)
            case .downloading(let p): return acc + Double(e.item.object.size) * p
            case .waiting: return acc
            }
        }
        return done / total
    }

    func start(_ items: [CameraItem]) {
        Log.shared.info("Transfer requested: \(items.count) photos\(isRunning ? " (already running)" : "")")
        guard !isRunning, !items.isEmpty else { return }
        guard !SpeedTest.shared.isRunning else {
            Log.shared.info("Transfer not started: the speed test is using the camera")
            return
        }
        // Oldest first, so Photos shows them in shooting order.
        entries = items.sorted { ($0.object.captureDate ?? .distantPast, $0.id) < ($1.object.captureDate ?? .distantPast, $1.id) }
            .map { Entry(item: $0) }
        summary = nil
        runID += 1
        pausedReason = nil
        resumeWhenPaused = false
        unfinished = nil
        record = UnfinishedRun(camera: connection.cameraName, keys: entries.map(\.id), started: Date())
        runStore.save(record!)
        begin()
    }

    /// Starts (or carries on) the run over `entries`.
    private func begin() {
        isRunning = true
        // The camera's stop flag is global. One left set by anything earlier would stop every
        // download of this run before its first byte.
        CameraSession.clearCancel()
        library.holdSinceLastTransfer()
        pauseCut = false
        task = Task {
            await run()
            // You came back while it was pausing: it paused, and now carries on.
            if resumeWhenPaused {
                resumeWhenPaused = false
                resume()
            }
        }
    }

    /// The photo under way was stopped for a pause (`pause(now: true)`).
    @ObservationIgnored private var pauseCut = false
    /// `resume()` came while the run was still on its way to pausing.
    @ObservationIgnored private var resumeWhenPaused = false

    /// Pauses the run, keeping the rest as this same run (on disk too). It stops once the photo
    /// under way is saved, or with `now` at once, giving that photo back to be sent again.
    /// `resume()` carries on with the photos it hadn't sent; if the app is ended meanwhile, the
    /// next launch offers to carry on instead (see `unfinished`). Meant for the app going to the
    /// background: pause before the session is closed for suspension, resume once it's back.
    /// Asked again with `now` while it waits for the photo under way, it stops that photo too
    /// (the app is about to be suspended).
    func pause(reason: String, now: Bool = false) {
        guard isRunning else { return }
        if pausedReason == nil {
            Log.shared.info("Pausing the transfer: \(reason)")
            pausedReason = reason
        }
        if now, !pauseCut {
            pauseCut = true
            Log.shared.info("Stopping the photo under way for the pause")
            CameraSession.requestCancel()
        }
    }

    /// Carries on a paused run with the photos it hadn't sent, as the same run and card. Called
    /// while the run is still on its way to pausing, it carries on once it has paused (the
    /// photo under way may have been stopped, so it can't simply be told to keep going).
    func resume() {
        if isRunning {
            if pausedReason != nil { resumeWhenPaused = true }
            return
        }
        guard isPaused else { return }
        Log.shared.info("Resuming the transfer")
        pausedReason = nil
        record?.paused = nil
        if let record { runStore.save(record) }
        begin()
    }

    /// Stop. Only while a run is going: a second tap on Stop used to land after the run had
    /// ended (the button fades out), leave the camera's stop flag set with no run to clear it,
    /// and make the next run skip every photo.
    func cancel() {
        resumeWhenPaused = false
        if isPaused {
            pausedReason = nil
            finish(camera: connection.cameraName, stopped: true)
            return
        }
        guard isRunning else { return }
        task?.cancel()
        CameraSession.requestCancel()
    }

    private func run() async {
        defer {
            if forgetWhenStopped {
                forgetWhenStopped = false
                entries.removeAll()
            }
            isRunning = false
            CameraSession.clearCancel()
            library.releaseSinceLastTransfer()
            statusText = ""
        }
        guard await photosAccess() else {
            summary = Summary(run: runID, outcome: .noPermission,
                              text: "Downlink needs permission to add photos. Turn it on in Settings → Downlink → Photos.")
            entries.removeAll()
            pausedReason = nil
            forgetRecord() // nothing was sent
            return
        }

        let camera = connection.cameraName
        // Something other than Stop ended the camera's work under the run: the session was
        // closed (a disconnect, a change of connection in Settings, the goodbye before iOS
        // suspends the app). The run ends as stopped. It used to put the photo back and move
        // on, so every photo after it was skipped too and the card read "0 saved to Photos."
        var interrupted = false
        // Nothing is connecting any more: the app gave up, the camera has to be paired, or a
        // change in Settings stopped it. Each photo used to be tried three times and failed,
        // and the card read "0 saved to Photos, 117 failed."
        var notConnected = false
        for index in entries.indices {
            if Task.isCancelled || interrupted || pausedReason != nil { break }
            switch entries[index].state {
            case .done, .failed: continue // sent before a pause, or no longer on the camera (see `relocate`)
            case .waiting, .downloading, .saving: break
            }
            statusText = "Transferring \(index + 1) of \(entries.count)"
            var attempts = 0
            var relocated = false
            while true {
                attempts += 1
                let item = entries[index].item
                do {
                    do {
                        try await transfer(index: index, camera: camera)
                    } catch is CardChangedError where !relocated {
                        try await relocate(from: index)
                        relocated = true
                        attempts -= 1 // finding the photos again wasn't a failed try
                        if case .failed = entries[index].state { break }
                        continue
                    }
                    break
                } catch is CancellationError {
                    entries[index].state = .waiting
                    interrupted = !Task.isCancelled
                    break
                } catch let e as CameraError where e.isCancelled {
                    entries[index].state = .waiting
                    interrupted = !Task.isCancelled
                    break
                } catch let e as ConnectionManager.NotConnected {
                    Log.shared.info("No camera to carry on with (\(e.reason)); stopping the transfer")
                    entries[index].state = .waiting
                    interrupted = true
                    notConnected = true
                    break
                } catch {
                    if attempts < 3 {
                        Log.shared.error("\(item.object.filename): \(error) — retrying")
                        statusText = "Reconnecting… (\(item.object.filename))"
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                        continue
                    }
                    entries[index].state = .failed((error as? LocalizedError)?.errorDescription ?? "\(error)")
                    break
                }
            }
            if interrupted, !notConnected { Log.shared.info("The camera session closed under the transfer; stopping") }
        }
        await drainSaves()
        if let reason = pausedReason, !Task.isCancelled, entries.contains(where: { $0.state == .waiting }) {
            // Paused at a photo boundary: the rest wait for `resume()`, here or after a relaunch.
            record?.paused = reason
            if let record { runStore.save(record) }
            Log.shared.info("Transfer paused: \(doneCount) of \(entries.count) saved")
            return
        }
        pausedReason = nil
        finish(camera: camera, stopped: Task.isCancelled || interrupted,
               why: notConnected && !Task.isCancelled ? "the camera isn't connected" : nil)
    }

    /// The run is over: the card, and what's kept on disk. A finished run is forgotten; a
    /// stopped one stays until its card is closed (see `summaryClosed`).
    private func finish(camera: String, stopped: Bool, why: String? = nil) {
        keepFailuresListed(camera: camera)
        let gone = entries.filter { $0.state == .failed(Self.goneFromCamera) }.count
        let notSent = entries.filter { $0.state == .waiting }.count
        let text = Self.summaryText(done: doneCount, failed: failedCount - gone, gone: gone, notSent: notSent, stopped: stopped, why: why)
        let outcome: Summary.Outcome = stopped ? .stopped : failedCount - gone > 0 ? .finishedWithFailures : .finished
        summary = Summary(run: runID, outcome: outcome, text: text)
        if !stopped { forgetRecord() }
        Log.shared.info(text)
    }

    /// "Stopped. 5 saved to Photos, 1 failed, 20 not sent." and the like; with `why`, "Stopped:
    /// the camera isn't connected. 5 saved to Photos, 20 not sent."
    nonisolated static func summaryText(done: Int, failed: Int, gone: Int = 0, notSent: Int, stopped: Bool, why: String? = nil) -> String {
        var parts = ["\(done) saved to Photos"]
        if failed > 0 { parts.append("\(failed) failed") }
        if gone > 0 { parts.append("\(gone) no longer on the camera") }
        if stopped && notSent > 0 { parts.append("\(notSent) not sent") }
        let opening = stopped ? (why.map { "Stopped: \($0). " } ?? "Stopped. ") : ""
        var text = opening + parts.joined(separator: ", ") + "."
        if !stopped && failed > 0 { text += " Tap Transfer again to retry them." }
        return text
    }

    /// Runs go oldest first, so "Since last transfer" (the newest photo sent) normally leaves
    /// everything the run didn't send listed. A photo that failed before later ones went across
    /// would drop out of it, so the bound goes back to just before the oldest one that failed.
    private func keepFailuresListed(camera: String) {
        let failed = entries.first { entry in
            guard case .failed(let why) = entry.state else { return false }
            return why != Self.goneFromCamera
        }
        if let failed { TransferLedger.shared.keepListed(camera: camera, object: failed.item.object) }
    }

    static let goneFromCamera = "No longer on the camera"

    // MARK: The card changing under a run

    /// A handle named another photo: the card changed while the camera was off (photos shot or
    /// deleted, and the camera numbered its list afresh). Finds the photos still to send by name
    /// and date in the camera's list as it is now, so the run carries on with the right files.
    /// One that isn't there any more fails as "No longer on the camera". The library reads the
    /// card again once the run is over.
    private func relocate(from start: Int) async throws {
        entries[start].state = .waiting
        let pending = (start..<entries.count).filter { entries[$0].state == .waiting }
        statusText = "Finding the photos again"
        Log.shared.info("The card changed under the transfer; finding the \(pending.count) photos still to send")
        library.cardChangedUnderTransfer()
        let keys = Set(pending.map { entries[$0].item.object.stableKey })
        let oldest = pending.compactMap { entries[$0].item.object.captureDate }.min()
        let started = Date()
        let found = try await connection.withSession { session in
            let handles = try await session.handles(count: try await session.objectCount()).compactMap { $0 }
            return try await Self.locate(keys, notOlderThan: oldest, handles: handles) { handle in
                do {
                    return try await session.objectInfo(handle: handle)
                } catch let e as CameraError where !e.isConnectionLost && !e.isCancelled {
                    return nil // not a file the camera will describe
                }
            }
        }
        for i in pending {
            if let fresh = found[entries[i].item.object.stableKey] {
                entries[i].item.object = fresh
            } else {
                entries[i].state = .failed(Self.goneFromCamera)
            }
        }
        Log.shared.info("Found \(found.count) of \(pending.count) again in \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
    }

    /// Walks the camera's list from its newest photo, describing each, until every one of `keys`
    /// is found or 100 photos in a row are older than `oldest`: the camera lists in shooting
    /// order, so the rest are older still. A wide margin (the scan stops after 20): finding a
    /// photo that's there matters more than the seconds, and a camera whose clock was changed
    /// mid-card lists a little out of order. Which end is newest comes from the nearest photos
    /// at each end the camera will describe (see `CameraLibrary.listsNewestFirst`); if that
    /// can't be told, the whole list is walked.
    static func locate(_ keys: Set<String>, notOlderThan oldest: Date?, handles: [UInt32],
                       describe: (UInt32) async throws -> CameraObject?) async throws -> [String: CameraObject] {
        guard !keys.isEmpty, !handles.isEmpty else { return [:] }
        var described: [UInt32: CameraObject?] = [:]
        func info(_ handle: UInt32) async throws -> CameraObject? {
            if let known = described[handle] { return known }
            let object = try await describe(handle)
            described[handle] = object
            return object
        }
        let newestFirst = try await CameraLibrary.listsNewestFirst(handles: handles, object: info)
        var found: [String: CameraObject] = [:]
        var olderInARow = 0
        for handle in newestFirst == false ? Array(handles.reversed()) : handles {
            try Task.checkCancellation()
            guard let object = try await info(handle) else { continue }
            if keys.contains(object.stableKey) {
                found[object.stableKey] = object
                if found.count == keys.count { break }
            }
            if newestFirst != nil, let oldest, let date = object.captureDate {
                olderInARow = date < oldest ? olderInARow + 1 : 0
                if olderInARow >= 100 { break }
            }
        }
        return found
    }

    // MARK: Pipeline: the next download starts while the last one is saved

    /// Saves waiting or running; nil outside a run.
    @ObservationIgnored private var saves: SaveQueue?
    @ObservationIgnored private var meter = TransferMeter()
    /// The file being downloaded, kept across attempts so a dropped connection carries on
    /// where it stopped instead of starting over.
    @ObservationIgnored private var partial: (index: Int, url: URL, resume: DownloadResume?)?

    /// Downloads one file, then queues its save and returns, so the next download can start.
    private func transfer(index: Int, camera: String) async throws {
        let obj = entries[index].item.object
        let saves = startPipeline()
        // One photo saving while this one downloads, no more: two temporary files at most.
        let waitStart = Date()
        await saves.wait(untilAtMost: 1)
        meter.waitedForSaves(Date().timeIntervalSince(waitStart))
        try Task.checkCancellation()

        if partial?.index != index {
            discardPartial()
            partial = (index, Self.downloadFile(for: obj.filename), nil)
        }
        let tmp = partial!.url

        entries[index].state = .downloading(0)
        // Only JPEGs are ever asked for small; everything else is asked for as shot from the
        // start (libfuji would switch back to originals for them, but only after reading their info).
        let size = connection.transferSize.applied(to: obj.kind, cameraResizes: connection.cameraResizes)
        let stats = try await connection.withSession { session in
            // The handle still names this photo? After the card changed under the run it can name
            // another, whose bytes would be saved (and recorded as sent) under this one's name,
            // or nothing at all.
            let now: CameraObject
            do {
                now = try await session.objectInfo(handle: obj.handle)
            } catch let e as CameraError where !e.isConnectionLost && !e.isCancelled {
                throw CardChangedError()
            }
            guard now.isSameFile(as: obj) else { throw CardChangedError() }
            let strategy = DownloadStrategy.forTransfers
            do {
                return try await session.download(handle: obj.handle, fullSize: size == .original, strategy: strategy,
                                                  batch: true, resume: partial?.resume, to: tmp) { got, total in
                    let p = total > 0 ? Double(got) / Double(total) : 0
                    Task { @MainActor [weak self] in
                        guard let self, index < self.entries.count, case .downloading = self.entries[index].state else { return }
                        self.entries[index].state = .downloading(p)
                    }
                }
            } catch {
                if let stats = (error as? CameraError)?.stats { _ = meter.downloaded(stats) }
                if let e = error as? CameraError, e.isConnectionLost {
                    if strategy.noteConnectionLost() {
                        Log.shared.info("\(strategy) lost the connection mid-file; transfers use 1 MiB requests until Downlink restarts")
                    }
                    if let resume = Self.resumePoint(after: e.stats, of: obj, fullSize: size == .original) {
                        partial?.resume = resume
                    }
                }
                throw error
            }
        }
        let gap = meter.downloaded(stats)
        partial = nil // the save queue has it now
        entries[index].state = .saving
        saves.enqueue { [weak self] in
            await self?.save(index: index, object: obj, from: tmp, camera: camera, size: size, stats: stats, gap: gap)
        }
    }

    /// Where to carry on after a download that broke off, or nil to start over. A smaller JPEG
    /// is made afresh by the camera each time, so only originals are pieced together.
    nonisolated static func resumePoint(after stats: DownloadStats?, of object: CameraObject, fullSize: Bool) -> DownloadResume? {
        guard let stats, fullSize || object.kind != .jpeg else { return nil }
        let have = UInt64(stats.startOffset) + UInt64(stats.received)
        guard have > 0, have < UInt64(stats.size) else { return nil }
        return DownloadResume(offset: UInt32(have), size: stats.size)
    }

    /// First file of a run: sets up the save queue, keeps the camera to ourselves (the library's
    /// scan and thumbnails wait) and the screen on. `drainSaves` undoes it.
    private func startPipeline() -> SaveQueue {
        if let saves { return saves }
        let queue = SaveQueue()
        saves = queue
        meter = TransferMeter()
        library.pauseCameraWork()
        ScreenAwake.hold()
        return queue
    }

    /// After the last file: waits for the saves still queued (a stop keeps what already came
    /// across), puts the camera's resize setting back, and logs the run's speed.
    private func drainSaves() async {
        guard let queue = saves else { return }
        await queue.finish()
        saves = nil
        discardPartial()
        await connection.finishDownloads()
        Log.shared.info(meter.runLine())
        library.resumeCameraWork()
        ScreenAwake.release()
    }

    private func discardPartial() {
        if let partial { try? FileManager.default.removeItem(at: partial.url) }
        partial = nil
    }

    /// Where a photo downloads to before it's saved: "<UUID>-DSCF1234.JPG" in the temporary folder.
    static func downloadFile(for filename: String, in folder: URL = FileManager.default.temporaryDirectory) -> URL {
        folder.appendingPathComponent(UUID().uuidString + "-" + filename)
    }

    /// Removes part-downloaded photos an earlier launch left behind. A run removes its own once
    /// they're saved or it stops, but an app ended mid-file never gets the chance, and nothing
    /// would open them again: each one stayed, up to a photo's size, for good. Called at launch,
    /// before any run.
    static func removeLeftoverDownloads(in folder: URL = FileManager.default.temporaryDirectory) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return }
        var removed = 0
        for name in names where name.count > 37 && UUID(uuidString: String(name.prefix(36))) != nil
            && name[name.index(name.startIndex, offsetBy: 36)] == "-" {
            if (try? fm.removeItem(at: folder.appendingPathComponent(name))) != nil { removed += 1 }
        }
        if removed > 0 { Log.shared.info("Removed \(removed) part-downloaded photo(s) left from before") }
    }

    /// Saves a downloaded file to Photos and records it. Runs on the save queue, in order.
    /// `obj` is the file that was downloaded (its handle checked just before), and only it is
    /// recorded as sent.
    private func save(index: Int, object obj: CameraObject, from tmp: URL, camera: String, size: TransferSize, stats: DownloadStats, gap: TimeInterval) async {
        defer { try? FileManager.default.removeItem(at: tmp) }
        let start = Date()
        var attempts = 0
        while true {
            attempts += 1
            do {
                try await PhotoSaver.save(fileAt: tmp, filename: obj.filename, kind: obj.kind, captureDate: obj.captureDate)
                break
            } catch {
                if attempts < 3 {
                    Log.shared.error("\(obj.filename): \(error) — retrying")
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    continue
                }
                entries[index].state = .failed((error as? LocalizedError)?.errorDescription ?? "\(error)")
                return
            }
        }
        TransferLedger.shared.record(camera: camera, object: obj, size: size)
        if record != nil {
            record?.saved.insert(obj.stableKey)
            runStore.save(record!)
        }
        library.markTransferred(obj, size: size)
        entries[index].state = .done
        meter.fileSaved(bytes: Int64(stats.size))
        Log.shared.info(TransferMeter.fileLine(obj.filename, stats, save: Date().timeIntervalSince(start), gap: gap))
    }
}

enum PhotoSaver {
    static func requestAccess() async -> Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        switch status {
        case .authorized, .limited: return true
        case .notDetermined:
            let s = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            return s == .authorized || s == .limited
        default: return false
        }
    }

    struct SaveError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Saves to the Photos library. RAW files that Photos won't take go to Files → Downlink → RAW.
    static func save(fileAt url: URL, filename: String, kind: FileKind, captureDate: Date?) async throws {
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = filename
                let type: PHAssetResourceType = kind == .video ? .video : .photo
                request.addResource(with: type, fileURL: url, options: options)
                // Photos and RAW files carry their own capture time and time zone in EXIF, and
                // Photos reads it exactly as it does for Fujifilm's app. Overriding it threw the
                // zone away (a 9:33 AM +08:00 shot showed as 1:33 AM). Videos get the camera's date.
                if kind == .video, let captureDate { request.creationDate = captureDate }
            }
        } catch {
            guard kind == .raw else { throw SaveError(message: "Photos couldn't save \(filename): \(error.localizedDescription)") }
            let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("RAW", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let dest = dir.appendingPathComponent(filename)
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.copyItem(at: url, to: dest)
            Log.shared.info("Photos didn't accept \(filename); saved it to Files → Downlink → RAW instead")
        }
    }
}
