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
        let item: CameraItem
        var state: ItemState = .waiting
        var id: UInt32 { item.id }
    }

    private(set) var entries: [Entry] = []
    private(set) var isRunning = false
    private(set) var statusText = ""
    private(set) var lastSummary: String?

    private let connection: ConnectionManager
    private let library: CameraLibrary
    private var task: Task<Void, Never>?

    init(connection: ConnectionManager, library: CameraLibrary) {
        self.connection = connection
        self.library = library
    }

    /// What each photo's cell shows for the transfer, by handle (see `cellStates(_:running:)`).
    var cellStates: [UInt32: ItemState] { Self.cellStates(entries, running: isRunning) }

    /// While a run is going, every photo in it. Once it's over, only how it went for the photos
    /// it reached: sent, or failed. A stopped run's photos it never got to are plain photos
    /// again, with their selection circle; they used to stay "waiting", which shows no circle,
    /// so they could never be picked again.
    nonisolated static func cellStates(_ entries: [Entry], running: Bool) -> [UInt32: ItemState] {
        var states: [UInt32: ItemState] = [:]
        for entry in entries where states[entry.id] == nil {
            switch entry.state {
            case .done, .failed: states[entry.id] = entry.state
            case .waiting, .downloading, .saving: if running { states[entry.id] = entry.state }
            }
        }
        return states
    }

    /// Disconnect: this session's marks don't carry over to the next connection, where what was
    /// sent shows as on this iPhone instead. (They're keyed by handle, which can name another
    /// photo by then.) A run that's still stopping is cleared once it has stopped.
    func forgetResults() {
        if isRunning { forgetWhenStopped = true } else { entries.removeAll() }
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
        lastSummary = nil
        isRunning = true
        task = Task { await run() }
    }

    func cancel() {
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
            statusText = ""
        }
        guard await PhotoSaver.requestAccess() else {
            lastSummary = "Downlink needs permission to add photos. Turn it on in Settings → Downlink → Photos."
            entries.removeAll()
            return
        }

        let camera = connection.cameraName
        for index in entries.indices {
            if Task.isCancelled { break }
            let item = entries[index].item
            statusText = "Transferring \(index + 1) of \(entries.count)"
            var attempts = 0
            while true {
                attempts += 1
                do {
                    try await transfer(index: index, camera: camera)
                    break
                } catch is CancellationError {
                    entries[index].state = .waiting
                    break
                } catch let e as CameraError where e.isCancelled {
                    entries[index].state = .waiting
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
        }
        await drainSaves()

        let done = doneCount, failed = failedCount
        if Task.isCancelled {
            lastSummary = "Stopped. \(done) saved to Photos."
        } else if failed > 0 {
            lastSummary = "\(done) saved to Photos, \(failed) failed. Tap Transfer again to retry them."
        } else {
            lastSummary = "\(done) saved to Photos."
        }
        Log.shared.info(lastSummary ?? "")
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
            partial = (index, FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-" + obj.filename), nil)
        }
        let tmp = partial!.url

        entries[index].state = .downloading(0)
        // Only JPEGs are ever asked for small; everything else is asked for as shot from the
        // start (libfuji would switch back to originals for them, but only after reading their info).
        let size = connection.transferSize.applied(to: obj.kind, cameraResizes: connection.cameraResizes)
        let stats = try await connection.withSession { session in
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
            await self?.save(index: index, from: tmp, camera: camera, size: size, stats: stats, gap: gap)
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

    /// Saves a downloaded file to Photos and records it. Runs on the save queue, in order.
    private func save(index: Int, from tmp: URL, camera: String, size: TransferSize, stats: DownloadStats, gap: TimeInterval) async {
        defer { try? FileManager.default.removeItem(at: tmp) }
        let obj = entries[index].item.object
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
        library.markTransferred(obj.handle, size: size)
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
