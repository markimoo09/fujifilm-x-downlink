import Foundation

/// Errors coming back from the camera library.
///
/// `description` is for the log ("Download: connection lost"); `errorDescription` is a sentence
/// for the screen, which may add advice after it.
struct CameraError: LocalizedError, CustomStringConvertible {
    let code: Int32
    let action: String
    /// For a failed download: how far it got.
    var stats: DownloadStats? = nil

    /// The link is gone (Wi-Fi dropped, camera slept, socket closed, or the camera stopped
    /// answering, which leaves the conversation out of step). Worth reconnecting.
    var isConnectionLost: Bool {
        [DS_ERR_IO, DS_ERR_CONNECT, DS_ERR_NO_SESSION, DS_ERR_IGNORED, DS_ERR_CLOSED].contains { code == Int32($0) }
    }

    var isCancelled: Bool { code == Int32(DS_ERR_CANCELLED) }

    var description: String {
        switch code {
        case Int32(DS_ERR_CONNECT): return "\(action): couldn't reach the camera"
        case Int32(DS_ERR_IO): return "\(action): connection lost"
        case Int32(DS_ERR_IGNORED): return "\(action): no answer from the camera"
        case Int32(DS_ERR_CLOSED): return "\(action): closed by the camera"
        case Int32(DS_ERR_CANCELLED): return "\(action): cancelled"
        case Int32(DS_ERR_CHECK_CODE): return "\(action): camera refused the request"
        default: return "\(action): error \(code)"
        }
    }

    var errorDescription: String? {
        switch code {
        case Int32(DS_ERR_CONNECT): return "Couldn't reach the camera."
        case Int32(DS_ERR_IO), Int32(DS_ERR_NO_SESSION): return "Lost the connection to the camera."
        case Int32(DS_ERR_IGNORED): return "The camera stopped answering."
        case Int32(DS_ERR_CLOSED): return "The camera closed the connection."
        case Int32(DS_ERR_CANCELLED): return "Stopped."
        case Int32(DS_ERR_CHECK_CODE): return "The camera refused the request."
        default: return "The camera reported an error (\(code))."
        }
    }
}

/// One file on the camera's card, as reported by the camera.
struct CameraObject: Hashable, Sendable, Codable {
    let handle: UInt32
    let format: UInt16
    let size: UInt32
    let filename: String
    /// Raw PTP date string, e.g. "20261212T153000".
    let dateString: String

    var kind: FileKind { FileKind(filename: filename, format: format) }
    var captureDate: Date? { PTPDate.parse(dateString) }

    /// Identity that survives reconnects (handles can be renumbered between sessions).
    /// Not the size: the X-M5 lists JPEGs at a placeholder size until a photo is downloaded,
    /// then at their real size, so the same photo would get two keys.
    var stableKey: String { "\(filename)|\(dateString)" }

    /// The same file at the same handle, whatever size the camera reports for it right now.
    func isSameFile(as other: CameraObject) -> Bool {
        handle == other.handle && format == other.format && filename == other.filename && dateString == other.dateString
    }

    /// A stored "camera|name|size|date" key from before the size left `stableKey`, without it.
    static func keyWithoutSize(_ key: String) -> String {
        var parts = key.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count >= 4, let size = parts.dropLast().last, !size.isEmpty, size.allSatisfy(\.isNumber) else { return key }
        parts.remove(at: parts.count - 2)
        return parts.joined(separator: "|")
    }
}

/// A live connection to the camera.
///
/// libfuji is blocking and not thread-safe, so every call goes through one serial queue.
/// Swift callers just `await`.
final class CameraSession: @unchecked Sendable {
    let cameraName: String
    let supportsRemote: Bool

    private let queue: DispatchQueue
    private var raw: OpaquePointer?
    private let busyLock = NSLock()
    private var inFlight = 0

    /// True while any camera operation is queued or running.
    var isBusy: Bool { busyLock.lock(); defer { busyLock.unlock() }; return inFlight > 0 }

    private init(raw: OpaquePointer, queue: DispatchQueue) {
        self.raw = raw
        self.queue = queue
        self.cameraName = String(cString: ds_camera_name(raw))
        self.supportsRemote = ds_supports_remote(raw) != 0
    }

    enum Mode { case xapp, legacyWiFi }

    /// Connects and runs the full camera handshake. Blocks until the camera accepts
    /// (newer bodies may ask you to press OK on the camera the first time).
    ///
    /// Cancelling the calling task stops it, even while the camera waits for OK, and then it
    /// throws `CancellationError`: a cancelled open never hands back a session (one that got in
    /// just as it was cancelled is closed properly first). It has its own cancel, so the stop
    /// for a live session's work (`requestCancel`) neither ends it nor, cleared, undoes its cancel.
    static func open(ip: String, port: Int32 = 55740, mode: Mode, clientName: String) async throws -> CameraSession {
        try Task.checkCancellation()
        let queue = DispatchQueue(label: "downlink.camera", qos: .userInitiated)
        let cancel = OpenCancel()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                queue.async {
                    var rc: Int32 = 0
                    let m = mode == .xapp ? Int32(DS_MODE_XAPP) : Int32(DS_MODE_LEGACY_WIFI)
                    guard let raw = ds_open_cancellable(ip, port, m, clientName, cancel.pointer, &rc) else {
                        cont.resume(throwing: cancel.isRequested ? CancellationError() : CameraError(code: rc, action: "Connect"))
                        return
                    }
                    if cancel.isRequested {
                        // In just as it was cancelled: say goodbye, so the camera isn't left holding it.
                        Log.shared.info("Connected just as connecting was cancelled; closing that connection")
                        ds_close(raw, 1)
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    PTPDate.reportsUTC = mode == .xapp
                    cont.resume(returning: CameraSession(raw: raw, queue: queue))
                }
            }
        } onCancel: {
            cancel.request()
        }
    }

    /// One open's own cancel (ds_open_cancel), kept alive by the open that uses it.
    private final class OpenCancel: @unchecked Sendable {
        let pointer = ds_open_cancel_new()
        deinit { ds_open_cancel_free(pointer) }
        func request() { ds_open_cancel_request(pointer) }
        var isRequested: Bool { ds_open_cancel_requested(pointer) != 0 }
    }

    /// Stop whatever the camera queue is doing at its next checkpoint (downloads check often).
    /// Opens don't listen to this; they stop when their task is cancelled.
    static func requestCancel() { ds_set_cancel(1) }
    static func clearCancel() { ds_set_cancel(0) }

    private func run<T>(_ action: String, _ body: @escaping (OpaquePointer) throws -> T) async throws -> T {
        busyLock.lock(); inFlight += 1; busyLock.unlock()
        defer { busyLock.lock(); inFlight -= 1; busyLock.unlock() }
        return try await withCheckedThrowingContinuation { cont in
            queue.async { [self] in
                guard let raw else {
                    cont.resume(throwing: CameraError(code: Int32(DS_ERR_NO_SESSION), action: action))
                    return
                }
                do { cont.resume(returning: try body(raw)) } catch { cont.resume(throwing: error) }
            }
        }
    }

    func close(graceful: Bool = true) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                if let raw {
                    ds_close(raw, graceful ? 1 : 0)
                    self.raw = nil
                }
                cont.resume()
            }
        }
    }

    func objectCount() async throws -> Int {
        try await run("Count photos") { raw in
            let n = ds_object_count(raw)
            if n < 0 { throw CameraError(code: n, action: "Count photos") }
            return Int(n)
        }
    }

    func handle(at index: Int) async throws -> UInt32? {
        try await run("Look up photo") { raw in
            let h = ds_handle_at(raw, Int32(index))
            return h <= 0 ? nil : UInt32(h)
        }
    }

    /// Every handle on the card, in the camera's order, in one trip through the queue
    /// (the list is already held locally, so this does no network I/O).
    func handles(count: Int) async throws -> [UInt32?] {
        try await run("Look up photos") { raw in
            (0..<count).map { i in
                let h = ds_handle_at(raw, Int32(i))
                return h <= 0 ? nil : UInt32(h)
            }
        }
    }

    func objectInfo(handle: UInt32) async throws -> CameraObject {
        try await run("Read photo info") { raw in try Self.describe(raw, handle) }
    }

    /// A file's info and, if `read` asks for some, the first bytes of the file.
    struct Described: Sendable {
        let object: CameraObject
        /// nil if nothing was asked for, or the read failed (a lost link throws instead).
        let start: Data?
        /// Time each half took on the camera, for the log.
        let infoTime: TimeInterval
        let readTime: TimeInterval
    }

    /// GetObjectInfo, then the first `read(object)` bytes of the same file, in one trip through
    /// the queue. Newer bodies only answer a read for the file described last, so nothing may
    /// run in between; done together it's one round trip less than a separate read, which has
    /// to describe the file again.
    func objectInfo(handle: UInt32, thenRead read: @escaping @Sendable (CameraObject) -> UInt32?) async throws -> Described {
        try await run("Read photo info") { raw in
            let t0 = DispatchTime.now().uptimeNanoseconds
            let object = try Self.describe(raw, handle)
            let t1 = DispatchTime.now().uptimeNanoseconds
            let infoTime = Double(t1 - t0) / 1e9
            guard let length = read(object), length > 0 else {
                return Described(object: object, start: nil, infoTime: infoTime, readTime: 0)
            }
            var start: Data?
            do {
                start = try Self.read(raw, handle, offset: 0, length: length)
            } catch let e as CameraError where !e.isConnectionLost && !e.isCancelled {
                start = nil // the caller tries a plain read
            }
            let readTime = Double(DispatchTime.now().uptimeNanoseconds - t1) / 1e9
            return Described(object: object, start: start, infoTime: infoTime, readTime: readTime)
        }
    }

    func readBytes(handle: UInt32, offset: UInt32, length: UInt32) async throws -> Data {
        try await run("Read photo header") { raw in try Self.read(raw, handle, offset: offset, length: length) }
    }

    private static func describe(_ raw: OpaquePointer, _ handle: UInt32) throws -> CameraObject {
        var info = ds_object_info()
        let rc = ds_get_object_info(raw, handle, &info)
        if rc != 0 { throw CameraError(code: rc, action: "Read photo info") }
        return CameraObject(
            handle: info.handle,
            format: info.format,
            size: info.size,
            filename: withUnsafeBytes(of: info.filename) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) },
            dateString: withUnsafeBytes(of: info.date_created) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        )
    }

    private static func read(_ raw: OpaquePointer, _ handle: UInt32, offset: UInt32, length: UInt32) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: Int(length))
        var got: UInt32 = 0
        let rc = buffer.withUnsafeMutableBufferPointer { ptr in
            ds_read_partial(raw, handle, offset, length, ptr.baseAddress, length, &got)
        }
        if rc != 0 { throw CameraError(code: rc, action: "Read photo header") }
        return Data(buffer.prefix(Int(got)))
    }

    func thumbnail(handle: UInt32) async throws -> Data? {
        try await run("Load thumbnail") { raw in
            var out: UnsafeMutablePointer<UInt8>?
            var len: UInt32 = 0
            let rc = ds_get_thumbnail(raw, handle, &out, &len)
            if rc == Int32(DS_ERR_UNSUPPORTED) { return nil }
            if rc != 0 { throw CameraError(code: rc, action: "Load thumbnail") }
            guard let out else { return nil }
            defer { ds_free(out) }
            return Data(bytes: out, count: Int(len))
        }
    }

    /// Streams a file to `destination`. `progress` is called on the camera queue as bytes arrive.
    /// With `resume`, keeps the first `resume.offset` bytes already in `destination` and asks the
    /// camera only for the rest, if the file still has `resume.size` bytes (otherwise starts over).
    /// `batch`: one of several downloads in a row. The camera's resize setting (0xD226) is then
    /// written only when it changes instead of around every file; call `endDownloads()` after.
    @discardableResult
    func download(handle: UInt32, fullSize: Bool, strategy: DownloadStrategy = .standard, batch: Bool = false,
                  resume: DownloadResume? = nil, to destination: URL,
                  progress: @escaping (Int64, Int64) -> Void) async throws -> DownloadStats {
        try await run("Download") { raw in
            let started = Date()
            if resume == nil || !FileManager.default.fileExists(atPath: destination.path) {
                FileManager.default.createFile(atPath: destination.path, contents: nil)
            }
            let file = try FileHandle(forWritingTo: destination)
            defer { try? file.close() }
            let sink = DownloadSink(file: file, progress: progress)
            let ctx = Unmanaged.passRetained(sink)
            defer { ctx.release() }
            var opts = ds_download_opts(strategy: strategy.method.rawValue, chunk_size: strategy.chunk,
                                        start_offset: resume?.offset ?? 0, expected_size: resume?.size ?? 0,
                                        compress_per_file: batch ? 0 : 1)
            var stats = ds_download_stats()
            let rc = ds_download_ex(raw, handle, fullSize ? 1 : 0, &opts, { ctx, data, length, offset, _ in
                guard let ctx, let data else { return 1 }
                return Unmanaged<DownloadSink>.fromOpaque(ctx).takeUnretainedValue().write(data, length, at: offset)
            }, { ctx, done, total in
                guard let ctx else { return }
                Unmanaged<DownloadSink>.fromOpaque(ctx).takeUnretainedValue().progress(Int64(done), Int64(total))
            }, ctx.toOpaque(), &stats)
            var result = DownloadStats(stats)
            result.started = started
            result.ended = Date()
            if let error = sink.writeError { throw error }
            if rc != 0 { throw CameraError(code: rc, action: "Download", stats: result) }
            // A resumed file that started over may have been longer.
            try file.truncate(atOffset: UInt64(stats.size))
            return result
        }
    }

    /// After a batch of downloads: the camera's resize setting back to how setup left it.
    func endDownloads() async throws {
        try await run("Finish downloads") { raw in
            let rc = ds_end_downloads(raw)
            if rc != 0 { throw CameraError(code: rc, action: "Finish downloads") }
        }
    }

    /// False once the connection can't be used any more (it broke, or a stop cut a big download
    /// request short), so the next step is a reconnect.
    func isUsable() async -> Bool {
        (try? await run("Check connection") { raw in ds_is_usable(raw) != 0 }) ?? false
    }

    /// Diagnostics: MTP GetObjectPropValue (0x9803), waiting one read at most (about 5 s).
    /// Empty when the answer carried no data. A camera that ignores it leaves the session
    /// unusable (`isUsable`).
    func objectProperty(handle: UInt32, property: UInt32) async throws -> Data {
        try await run("Object property") { raw in
            var buffer = [UInt8](repeating: 0, count: 64)
            var got: UInt32 = 0
            let rc = buffer.withUnsafeMutableBufferPointer { ptr in
                ds_get_object_prop(raw, handle, property, ptr.baseAddress, UInt32(ptr.count), &got)
            }
            if rc != 0 { throw CameraError(code: rc, action: "Object property") }
            return Data(buffer.prefix(Int(got)))
        }
    }

    /// Keep-alive + event poll.
    func poll() async throws {
        try await run("Check camera") { raw in
            let rc = ds_poll(raw)
            if rc != 0 { throw CameraError(code: rc, action: "Check camera") }
        }
    }

    // MARK: Remote shooting

    func startLiveView() async throws {
        try await run("Start live view") { raw in
            let rc = ds_liveview_start(raw)
            if rc != 0 { throw CameraError(code: rc, action: "Start live view") }
        }
    }

    /// Returns the next JPEG frame, or nil if none was ready yet.
    func nextLiveViewFrame() async throws -> Data? {
        try await run("Live view") { raw in
            var ptr: UnsafePointer<UInt8>?
            var len: UInt32 = 0
            let rc = ds_liveview_frame(raw, &ptr, &len)
            if rc != 0 { throw CameraError(code: rc, action: "Live view") }
            guard let ptr, len > 0 else { return nil }
            return Data(bytes: ptr, count: Int(len))
        }
    }

    func stopLiveView() async throws {
        try await run("Stop live view") { raw in
            let rc = ds_liveview_stop(raw)
            if rc != 0 { throw CameraError(code: rc, action: "Stop live view") }
        }
    }

    func capture() async throws {
        try await run("Take photo") { raw in
            let rc = ds_capture(raw)
            if rc != 0 { throw CameraError(code: rc, action: "Take photo") }
        }
    }
}

private final class DownloadSink {
    let file: FileHandle
    let progress: (Int64, Int64) -> Void
    /// Writing failed (disk full, say): the download stops and this is what went wrong.
    private(set) var writeError: Error?
    private var position: UInt64 = 0

    init(file: FileHandle, progress: @escaping (Int64, Int64) -> Void) {
        self.file = file
        self.progress = progress
    }

    /// 0 to carry on, 1 to stop the download.
    func write(_ data: UnsafePointer<UInt8>, _ length: UInt32, at offset: UInt32) -> Int32 {
        do {
            if position != UInt64(offset) { try file.seek(toOffset: UInt64(offset)) }
            try file.write(contentsOf: UnsafeBufferPointer(start: data, count: Int(length)))
            position = UInt64(offset) + UInt64(length)
            return 0
        } catch {
            writeError = error
            return 1
        }
    }
}

/// Where an interrupted download left off: the bytes already saved and the file's size then.
struct DownloadResume: Sendable, Equatable {
    let offset: UInt32
    let size: UInt32
}

/// How a file comes across: which request, and how much per request (DS_DL_* in ds_bridge.h).
struct DownloadStrategy: Hashable, Sendable, CustomStringConvertible {
    enum Method: Int32, Sendable {
        case partial = 0, whole = 1, getObject = 2, cameraWindow = 3
    }

    let method: Method
    /// Bytes per request for `.partial`; for `.cameraWindow`, what to use when the camera's 0xD235
    /// gives nothing usable.
    let chunk: UInt32

    static func partial(mib: UInt32) -> DownloadStrategy { DownloadStrategy(method: .partial, chunk: mib << 20) }
    /// The whole file in one GetPartialObject, as X App does.
    static let whole = DownloadStrategy(method: .whole, chunk: UInt32(DS_DL_MAX_CHUNK))
    static let getObject = DownloadStrategy(method: .getObject, chunk: UInt32(DS_DL_MAX_CHUNK))
    /// Requests the size the camera's 0xD235 suggests, read once per connection; `fallback` MiB
    /// when it gives nothing usable.
    static func cameraWindow(fallback mib: UInt32 = 8) -> DownloadStrategy {
        DownloadStrategy(method: .cameraWindow, chunk: mib << 20)
    }
    /// libfuji's way: GetPartialObject, 1 MiB at a time.
    static let standard = partial(mib: 1)

    /// What transfers use unless the setting below says otherwise. One line to change once the
    /// speed test on a real camera shows a winner (e.g. `.whole` or `.cameraWindow()`).
    static let transferDefault = standard

    /// More than 1 MiB per request: a stop or a dropped connection in the middle of one costs more.
    var isBigWindow: Bool { method != .partial || chunk > DS_DL_DEFAULT_CHUNK }

    private var mib: String {
        let m = Double(chunk) / 1_048_576
        return m == m.rounded() ? String(Int(m)) : String(format: "%.2f", m)
    }

    var description: String {
        switch method {
        case .partial: return "GetPartialObject \(mib) MiB"
        case .whole: return "GetPartialObject whole file"
        case .getObject: return "GetObject"
        case .cameraWindow: return "camera's window (else \(mib) MiB)"
        }
    }

    /// Short form for the setting below: "partial:4", "whole", "getobject", "camera:8".
    var setting: String {
        switch method {
        case .partial: return "partial:\(mib)"
        case .whole: return "whole"
        case .getObject: return "getobject"
        case .cameraWindow: return "camera:\(mib)"
        }
    }

    init(method: Method, chunk: UInt32) {
        self.method = method
        self.chunk = chunk
    }

    init?(setting: String) {
        let parts = setting.lowercased().split(separator: ":")
        guard let name = parts.first else { return nil }
        let mib = parts.count > 1 ? Double(parts[1]) : nil
        func chunk() -> UInt32? {
            guard let mib, mib >= 0.0625, mib <= 60 else { return nil }
            return UInt32(mib * 1_048_576)
        }
        switch name {
        case "partial": guard let c = chunk() else { return nil }; self.init(method: .partial, chunk: c)
        case "whole": self = .whole
        case "getobject": self = .getObject
        case "camera": self.init(method: .cameraWindow, chunk: chunk() ?? 8 << 20)
        default: return nil
        }
    }

    static let settingKey = "downlink.download.strategy"

    /// What transfers use: `transferDefault`, unless the `downlink.download.strategy` setting
    /// (Settings > Diagnostics, or a launch argument) names another, and unless big requests have
    /// already failed once since the app started.
    static var forTransfers: DownloadStrategy {
        let chosen = UserDefaults.standard.string(forKey: settingKey).flatMap(DownloadStrategy.init(setting:))
            ?? transferDefault
        return chosen.isBigWindow && BigWindows.gaveUp ? .standard : chosen
    }

    /// A download with this strategy lost the connection. With big requests, transfers go back to
    /// 1 MiB until the app restarts: a camera that drops mid-request shouldn't keep being asked.
    /// Returns true the first time that happens.
    @discardableResult
    func noteConnectionLost() -> Bool {
        isBigWindow && BigWindows.giveUp()
    }

    private enum BigWindows {
        private static let lock = NSLock()
        private static var failed = false
        static var gaveUp: Bool { lock.lock(); defer { lock.unlock() }; return failed }
        static func giveUp() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if failed { return false }
            failed = true
            return true
        }
    }
}

/// Where one download's time went (ds_download_stats), for the log.
struct DownloadStats: Sendable {
    /// The file's size, as the camera described it.
    let size: UInt32
    /// Where this download started: 0 unless it carried on from an earlier attempt.
    let startOffset: UInt32
    let received: UInt32
    let requests: UInt32
    /// What was actually used, after any fallback, with the size actually asked for per request.
    let strategy: DownloadStrategy
    /// The camera's 0xD235 window, when it gave a usable one (0 otherwise or not asked).
    let cameraWindow: UInt32
    /// Property changes before GetObjectInfo.
    let setup: TimeInterval
    /// GetObjectInfo.
    let info: TimeInterval
    /// The first data request: sent until its first bytes came back.
    let firstByte: TimeInterval
    /// The first data request, sent until all its data was in.
    let firstRequest: TimeInterval
    let firstBytes: UInt32
    /// The other requests' time to first byte, added up.
    let laterFirstBytes: TimeInterval
    /// The first data request sent until the last data was in.
    let data: TimeInterval
    /// The whole call on the camera queue.
    let total: TimeInterval
    /// When the camera queue started and finished this download, so the time between two can be told.
    var started = Date.distantPast
    var ended = Date.distantPast

    init(_ s: ds_download_stats) {
        size = s.size
        startOffset = s.start_offset
        received = s.received
        requests = s.requests
        let method = DownloadStrategy.Method(rawValue: s.strategy) ?? .partial
        strategy = DownloadStrategy(method: method, chunk: s.window)
        cameraWindow = s.camera_window
        setup = Double(s.setup_us) / 1e6
        info = Double(s.info_us) / 1e6
        firstByte = Double(s.first_ttfb_us) / 1e6
        firstRequest = Double(s.first_us) / 1e6
        firstBytes = s.first_bytes
        laterFirstBytes = Double(s.ttfb_rest_us) / 1e6
        data = Double(s.data_us) / 1e6
        total = Double(s.total_us) / 1e6
    }

    /// MB/s once the first byte was in: the stream's own speed, without the camera's wait.
    var rate: Double? {
        let streaming = data - firstByte - laterFirstBytes
        guard received > 0, streaming > 0.001 else { return nil }
        return Double(received) / streaming / 1e6
    }

    /// MB/s for the whole download, waits included.
    var overallRate: Double? {
        guard received > 0, total > 0.001 else { return nil }
        return Double(received) / total / 1e6
    }

    /// For the log: "8.0 MB, info 55 ms, first chunk 357 ms (first byte 82 ms), steady 3.60 MB/s,
    /// 8 x 1 MiB (later waits 220 ms), download 2.92 s". Steady is the speed while bytes were
    /// coming, without the waits for each request's first byte.
    var summary: String {
        var parts = [String(format: "%.1f MB", Double(size) / 1e6)]
        if startOffset > 0 { parts.append(String(format: "resumed at %.1f MB", Double(startOffset) / 1e6)) }
        parts.append("info \(Self.ms(info))")
        if setup >= 0.001 { parts.append("settings \(Self.ms(setup))") }
        parts.append("first chunk \(Self.ms(firstRequest)) (first byte \(Self.ms(firstByte)))")
        if let rate { parts.append(String(format: "steady %.2f MB/s", rate)) }
        let each = strategy.chunk >= 1 << 20 && strategy.chunk % (1 << 20) == 0 ? "\(strategy.chunk >> 20) MiB" : "\(strategy.chunk) B"
        parts.append("\(requests) x \(each)" + (requests > 1 ? " (later waits \(Self.ms(laterFirstBytes)))" : ""))
        if cameraWindow > 0 { parts.append("camera window \(cameraWindow) B") }
        parts.append(String(format: "download %.2f s", total))
        return parts.joined(separator: ", ")
    }

    private static func ms(_ t: TimeInterval) -> String { "\(Int((t * 1000).rounded())) ms" }
}

enum PTPDate {
    /// Which clock the camera's file dates are in. Over the X App-style connection the X-M5
    /// reports them in UTC: DSCF0715's EXIF says 09:33:00 at +08:00, and the camera listed it
    /// as 20261212T013300. Older bodies on their own Wi-Fi menu are taken to report local
    /// wall-clock time. Set when a session opens; read from any thread.
    static var reportsUTC: Bool {
        get { lock.lock(); defer { lock.unlock() }; return utc }
        set { lock.lock(); utc = newValue; lock.unlock() }
    }

    private static let lock = NSLock()
    private static var utc = true

    /// Parses "YYYYMMDDThhmmss" with optional ".s" / timezone suffix.
    static func parse(_ s: String) -> Date? {
        parse(s, utc: reportsUTC)
    }

    /// Done by hand rather than with a DateFormatter: every photo's date is read each time the
    /// grid's list is worked out, and with 1,000 photos on the card the formatter alone kept the
    /// main thread busy (97% for a minute and a half in the owner's 25 December CPU report).
    static func parse(_ s: String, utc: Bool) -> Date? {
        var n = (0, 0, 0, 0, 0, 0) // year, month, day, hour, minute, second
        var i = 0
        for c in s.utf8 {
            if i == 15 { break }
            if i == 8 {
                guard c == UInt8(ascii: "T") else { return nil }
            } else {
                guard c >= 48, c <= 57 else { return nil }
                let digit = Int(c) - 48
                switch i {
                case 0..<4: n.0 = n.0 * 10 + digit
                case 4..<6: n.1 = n.1 * 10 + digit
                case 6..<8: n.2 = n.2 * 10 + digit
                case 9..<11: n.3 = n.3 * 10 + digit
                case 11..<13: n.4 = n.4 * 10 + digit
                default: n.5 = n.5 * 10 + digit
                }
            }
            i += 1
        }
        let (year, month, day, hour, minute, second) = n
        guard i == 15, year > 0, (1...12).contains(month), day >= 1, day <= daysIn(month, year),
              hour < 24, minute < 60, second < 60 else { return nil }
        // Days since 1970 in the Gregorian calendar, counting years from March so that a leap
        // day comes last.
        let y = month > 2 ? year : year - 1
        let era = y / 400, yearOfEra = y % 400
        let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        let days = era * 146_097 + yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear - 719_468
        let wall = Date(timeIntervalSince1970: TimeInterval(days * 86_400 + hour * 3600 + minute * 60 + second))
        guard !utc else { return wall }
        // Local clock time: take off the zone's offset, looked up again at the result in case
        // the clocks change in between.
        let zone = TimeZone.current
        let near = wall.addingTimeInterval(-TimeInterval(zone.secondsFromGMT(for: wall)))
        return wall.addingTimeInterval(-TimeInterval(zone.secondsFromGMT(for: near)))
    }

    private static func daysIn(_ month: Int, _ year: Int) -> Int {
        switch month {
        case 2: return year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) ? 29 : 28
        case 4, 6, 9, 11: return 30
        default: return 31
        }
    }
}
