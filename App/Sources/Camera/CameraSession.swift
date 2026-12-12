import Foundation

/// Errors coming back from the camera library.
struct CameraError: Error, CustomStringConvertible {
    let code: Int32
    let action: String

    /// The link is gone (Wi-Fi dropped, camera slept, socket closed). Worth reconnecting.
    var isConnectionLost: Bool {
        code == Int32(DS_ERR_IO) || code == Int32(DS_ERR_CONNECT) || code == Int32(DS_ERR_NO_SESSION) || code == -10 /* PTP_CLOSED */
    }

    var isCancelled: Bool { code == Int32(DS_ERR_CANCELLED) }

    var description: String {
        switch code {
        case Int32(DS_ERR_CONNECT): return "\(action): couldn't reach the camera"
        case Int32(DS_ERR_IO): return "\(action): connection lost"
        case Int32(DS_ERR_CANCELLED): return "\(action): cancelled"
        case Int32(DS_ERR_CHECK_CODE): return "\(action): camera refused the request"
        default: return "\(action): error \(code)"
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
    static func open(ip: String, port: Int32 = 55740, mode: Mode, clientName: String) async throws -> CameraSession {
        let queue = DispatchQueue(label: "downlink.camera", qos: .userInitiated)
        return try await withCheckedThrowingContinuation { cont in
            queue.async {
                ds_set_cancel(0)
                var rc: Int32 = 0
                let m = mode == .xapp ? Int32(DS_MODE_XAPP) : Int32(DS_MODE_LEGACY_WIFI)
                guard let raw = ds_open(ip, port, m, clientName, &rc) else {
                    cont.resume(throwing: CameraError(code: rc, action: "Connect"))
                    return
                }
                PTPDate.reportsUTC = mode == .xapp
                cont.resume(returning: CameraSession(raw: raw, queue: queue))
            }
        }
    }

    /// Stop whatever the camera queue is doing at its next checkpoint (downloads check often).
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

    /// Streams a file to `destination`. `progress` is called on the camera queue.
    func download(handle: UInt32, fullSize: Bool, to destination: URL, progress: @escaping (Int64, Int64) -> Void) async throws {
        try await run("Download") { raw in
            FileManager.default.createFile(atPath: destination.path, contents: nil)
            let file = try FileHandle(forWritingTo: destination)
            defer { try? file.close() }
            let sink = DownloadSink(file: file, progress: progress)
            let ctx = Unmanaged.passRetained(sink)
            defer { ctx.release() }
            let rc = ds_download(raw, handle, fullSize ? 1 : 0, { ctx, data, length, offset, total in
                guard let ctx, let data else { return 1 }
                let sink = Unmanaged<DownloadSink>.fromOpaque(ctx).takeUnretainedValue()
                sink.file.write(Data(bytes: data, count: Int(length)))
                sink.progress(Int64(offset) + Int64(length), Int64(total))
                return 0
            }, ctx.toOpaque())
            if rc != 0 { throw CameraError(code: rc, action: "Download") }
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
    init(file: FileHandle, progress: @escaping (Int64, Int64) -> Void) {
        self.file = file
        self.progress = progress
    }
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

    private static func formatter(_ zone: TimeZone) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = zone
        f.dateFormat = "yyyyMMdd'T'HHmmss"
        return f
    }
    private static let utcFormatter = formatter(TimeZone(identifier: "UTC")!)
    private static let localFormatter = formatter(.current)

    /// Parses "YYYYMMDDThhmmss" with optional ".s" / timezone suffix.
    static func parse(_ s: String) -> Date? {
        parse(s, utc: reportsUTC)
    }

    static func parse(_ s: String, utc: Bool) -> Date? {
        guard s.count >= 15 else { return nil }
        let text = String(s.prefix(15))
        // DateFormatter is thread-safe for reads, so the two shared ones can be used from anywhere.
        return (utc ? utcFormatter : localFormatter).date(from: text)
    }
}
