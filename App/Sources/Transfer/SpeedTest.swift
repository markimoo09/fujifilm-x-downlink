import CoreBluetooth
import CryptoKit
import Foundation
import Observation

/// Settings > Diagnostics > Transfer speed test. Downloads the newest few JPEGs on the card
/// with each way of asking the camera for them, and times it. The files go to a temporary
/// folder and are deleted; nothing reaches Photos or the record of what was sent.
///
/// Each file is read once first, the way transfers did before (1 MiB requests, the resize
/// setting written around every file), so a camera that is slow on a file's first read doesn't
/// count against whichever method happens to come first. Then every method reads every file,
/// in a different order for each file. Last, with the camera's Bluetooth notifications off
/// (the link stays up), a couple of methods again.
@MainActor
@Observable
final class SpeedTest {
    static let shared = SpeedTest()

    struct Method: Sendable {
        let name: String
        let strategy: DownloadStrategy
        /// false: the resize setting written before and after every file, as libfuji does.
        var batch = true
        var quietBluetooth = false
    }

    struct Row: Identifiable, Sendable {
        let name: String
        var files = 0
        var failures = 0
        var bytes: Int64 = 0
        var seconds: TimeInterval = 0
        var firstByte: TimeInterval = 0
        var skipped: String?
        var id: String { name }

        var rate: Double? { seconds > 0 ? Double(bytes) / seconds / 1e6 : nil }
        var secondsPerFile: Double? { files > 0 ? seconds / Double(files) : nil }
        var averageFirstByte: Double? { files > 0 ? firstByte / Double(files) : nil }
    }

    enum State: Equatable { case idle, running, finished, stopped, failed(String) }

    static let firstRead = Method(name: "First read, 1 MiB as before", strategy: .standard, batch: false)
    static let methods: [Method] = [
        Method(name: "1 MiB as before", strategy: .standard, batch: false),
        Method(name: "1 MiB", strategy: .partial(mib: 1)),
        Method(name: "2 MiB", strategy: .partial(mib: 2)),
        Method(name: "4 MiB", strategy: .partial(mib: 4)),
        Method(name: "8 MiB", strategy: .partial(mib: 8)),
        Method(name: "16 MiB", strategy: .partial(mib: 16)),
        Method(name: "Whole file", strategy: .whole),
        Method(name: "Camera's window", strategy: .cameraWindow(fallback: 8)),
        Method(name: "GetObject", strategy: .getObject),
    ]
    static let quietMethods: [Method] = [
        Method(name: "1 MiB, Bluetooth quiet", strategy: .partial(mib: 1), quietBluetooth: true),
        Method(name: "Whole file, Bluetooth quiet", strategy: .whole, quietBluetooth: true),
    ]

    private(set) var state: State = .idle
    private(set) var rows: [Row] = []
    private(set) var status = ""
    private(set) var notes: [String] = []
    private(set) var progress = 0.0

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var probed = false

    var isRunning: Bool { state == .running }

    func start(connection: ConnectionManager, library: CameraLibrary, transfers: TransferQueue) {
        guard !isRunning, !transfers.isRunning, connection.session != nil else { return }
        let files = Array(library.items.filter { $0.object.kind == .jpeg }
            .sorted { ($0.object.captureDate ?? .distantPast, $0.id) > ($1.object.captureDate ?? .distantPast, $1.id) }
            .prefix(3).map(\.object))
        guard !files.isEmpty else {
            state = .failed("No JPEGs on the card to test with.")
            return
        }
        state = .running
        rows = ([Self.firstRead] + Self.methods + Self.quietMethods).map { Row(name: $0.name) }
        notes = []
        progress = 0
        task = Task { await run(files: files, connection: connection, library: library) }
    }

    func stop() {
        task?.cancel()
        CameraSession.requestCancel()
    }

    private func run(files: [CameraObject], connection: ConnectionManager, library: CameraLibrary) async {
        library.pauseCameraWork()
        ScreenAwake.hold()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("speed-test-" + UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: folder)
            library.resumeCameraWork()
            ScreenAwake.release()
            CameraSession.clearCancel()
            status = ""
        }

        let fullSize = connection.transferSize.applied(to: .jpeg, cameraResizes: connection.cameraResizes) == .original
        let camera = connection.cameraName
        Log.shared.info("Speed test: \(files.count) JPEGs (\(files.map(\.filename).joined(separator: ", "))), "
                        + "\(fullSize ? "original size" : "camera-resized"), \(camera)")
        notes.append("\(files.count) newest JPEG\(files.count == 1 ? "" : "s"), \(fullSize ? "original size" : "resized by the camera"). "
                     + "Rates are the whole download, waits included.")

        // What each file looks like when read the old way, to catch a method that brings wrong bytes.
        var reference: [UInt32: SHA256.Digest] = [:]
        let total = Double(files.count * (1 + Self.methods.count + Self.quietMethods.count))
        var done = 0.0

        func measure(_ method: Method, _ file: CameraObject, fileNumber: Int) async {
            guard !Task.isCancelled else { return }
            status = "File \(fileNumber) of \(files.count): \(method.name)"
            let row = rows.firstIndex { $0.name == method.name }!
            let url = folder.appendingPathComponent(UUID().uuidString + ".jpg")
            defer { try? FileManager.default.removeItem(at: url); done += 1; progress = done / total }
            do {
                let stats = try await connection.withSession(retries: 0) { session in
                    try await session.download(handle: file.handle, fullSize: fullSize, strategy: method.strategy,
                                               batch: method.batch, to: url) { _, _ in }
                }
                if stats.cameraWindow > 0, !notes.contains(where: { $0.hasPrefix("Camera's window") }) {
                    notes.append("Camera's window (0xD235): \(stats.cameraWindow) bytes.")
                }
                // A camera-resized JPEG may differ from one read to the next; only originals are compared.
                if fullSize, let data = try? Data(contentsOf: url, options: .mappedIfSafe) {
                    let digest = SHA256.hash(data: data)
                    if let expected = reference[file.handle], expected != digest {
                        throw SpeedTestError.differentBytes
                    }
                    reference[file.handle] = digest
                }
                rows[row].files += 1
                rows[row].bytes += Int64(stats.received)
                rows[row].seconds += stats.total
                rows[row].firstByte += stats.firstByte
                Log.shared.info("Speed test, \(method.name), \(file.filename): \(stats.summary)")
            } catch {
                if Task.isCancelled || (error as? CameraError)?.isCancelled == true { return }
                rows[row].failures += 1
                Log.shared.error("Speed test, \(method.name), \(file.filename): \(error)")
                if let e = error as? CameraError, e.isConnectionLost { connection.reportConnectionLost(e) }
            }
        }

        for (n, file) in files.enumerated() {
            await measure(Self.firstRead, file, fileNumber: n + 1)
        }
        for (n, file) in files.enumerated() {
            // A different order for each file, so no method always goes first or last.
            let shift = n * Self.methods.count / max(files.count, 1)
            for method in Self.methods[shift...] + Self.methods[..<shift] {
                await measure(method, file, fileNumber: n + 1)
            }
        }

        if !Task.isCancelled {
            let quieted = connection.quietBluetooth()
            if quieted.isEmpty {
                for method in Self.quietMethods {
                    let i = rows.firstIndex { $0.name == method.name }!
                    rows[i].skipped = "no Bluetooth link"
                }
                done += Double(files.count * Self.quietMethods.count)
            } else {
                Log.shared.info("Speed test: Bluetooth notifications off on \(quieted.count) characteristics")
                try? await Task.sleep(nanoseconds: 500_000_000)
                for (n, file) in files.enumerated() {
                    for method in Self.quietMethods { await measure(method, file, fileNumber: n + 1) }
                }
                connection.resumeBluetooth(quieted)
                Log.shared.info("Speed test: Bluetooth notifications back on")
            }
        }

        await connection.finishDownloads()
        if !Task.isCancelled { await probeObjectSize(files[0], connection: connection) }

        Log.shared.info(table())
        state = Task.isCancelled ? .stopped : .finished
    }

    /// Once per launch: does the camera answer MTP GetObjectPropValue(ObjectSize)? X App asks
    /// it; a body that lists placeholder sizes might give the real one here.
    private func probeObjectSize(_ file: CameraObject, connection: ConnectionManager) async {
        guard !probed, let session = connection.session else { return }
        probed = true
        status = "Asking the camera for a file size (0x9803)"
        var line: String
        do {
            let info = try await session.objectInfo(handle: file.handle)
            let data = try await session.objectProperty(handle: file.handle, property: 0xDC04)
            let value = data.prefix(8).enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
            line = data.isEmpty ? "answered with no value"
                : "\(value) bytes (\(data.count)-byte answer; GetObjectInfo says \(info.size))"
        } catch {
            line = "\(error)"
        }
        Log.shared.info("Speed test: 0x9803 ObjectSize of \(file.filename): \(line)")
        notes.append("0x9803 ObjectSize: \(line).")
        if !(await session.isUsable()) {
            connection.reportConnectionLost(CameraError(code: Int32(DS_ERR_IO), action: "0x9803 probe"))
        }
    }

    /// The results as a table for the log.
    func table() -> String {
        var lines = ["Speed test results:",
                     "  " + "Method".padding(toLength: 30, withPad: " ", startingAt: 0) + "  MB/s  s/file  first byte  fails"]
        for row in rows {
            let name = row.name.padding(toLength: 30, withPad: " ", startingAt: 0)
            if let skipped = row.skipped { lines.append("  \(name)  skipped: \(skipped)"); continue }
            let rate = row.rate.map { String(format: "%5.2f", $0) } ?? "    -"
            let perFile = row.secondsPerFile.map { String(format: "%6.2f", $0) } ?? "     -"
            let first = row.averageFirstByte.map { String(format: "%7.0f ms", $0 * 1000) } ?? "         -"
            lines.append("  \(name)  \(rate)  \(perFile)  \(first)  \(row.failures)")
        }
        return lines.joined(separator: "\n")
    }
}

enum SpeedTestError: LocalizedError {
    case differentBytes
    var errorDescription: String? { "brought different bytes from the first read" }
}
