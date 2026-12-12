import Foundation
import Observation

/// App-wide log. Everything the camera library says ends up here, so when something
/// goes wrong on a real camera you can open Settings → Connection log and share it.
@Observable
final class Log: @unchecked Sendable {
    static let shared = Log()

    enum Level: Int { case verbose, info, error }

    struct Line: Identifiable {
        let id: Int
        let date: Date
        let level: Level
        let text: String
    }

    /// Latest human-readable status from the camera ("Press OK on the camera").
    private(set) var latestStatus: String = ""
    private(set) var lines: [Line] = []

    @ObservationIgnored private let lock = NSLock()
    @ObservationIgnored private var nextID = 0
    @ObservationIgnored private var pending: [Line] = []
    @ObservationIgnored private var flushScheduled = false
    @ObservationIgnored private let maxLines = 4000
    @ObservationIgnored private let fileURL: URL
    @ObservationIgnored private let fileQueue = DispatchQueue(label: "darkslide.log.file")
    @ObservationIgnored private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        fileURL = docs.appendingPathComponent("darkslide-log.txt")
        // Keep the file from growing forever: start fresh if it is over 2 MB.
        if let size = try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int, size > 2_000_000 {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    var logFileURL: URL { fileURL }

    func verbose(_ text: String) { append(.verbose, text) }
    func info(_ text: String) { append(.info, text) }
    func error(_ text: String) { append(.error, text) }

    func append(_ level: Level, _ text: String) {
        lock.lock()
        nextID += 1
        let line = Line(id: nextID, date: Date(), level: level, text: text)
        pending.append(line)
        let shouldSchedule = !flushScheduled
        flushScheduled = true
        lock.unlock()

        let stamp = formatter.string(from: line.date)
        let tag = level == .error ? "ERR " : level == .info ? "INFO" : "    "
        let fileLine = "\(stamp) \(tag) \(text)\n"
        fileQueue.async { [fileURL] in
            if let data = fileLine.data(using: .utf8) {
                if let handle = try? FileHandle(forWritingTo: fileURL) {
                    handle.seekToEndOfFile()
                    handle.write(data)
                    try? handle.close()
                } else {
                    try? data.write(to: fileURL)
                }
            }
        }
        #if DEBUG
        print(fileLine, terminator: "")
        #endif

        if shouldSchedule {
            // Batch UI updates; the camera library can log hundreds of lines per second.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.flush() }
        }
    }

    private func flush() {
        lock.lock()
        let batch = pending
        pending.removeAll()
        flushScheduled = false
        lock.unlock()
        guard !batch.isEmpty else { return }
        lines.append(contentsOf: batch)
        if lines.count > maxLines { lines.removeFirst(lines.count - maxLines) }
        if let status = batch.last(where: { $0.level != .verbose }) {
            latestStatus = status.text
        }
    }

    func clear() {
        lines.removeAll()
        fileQueue.async { [fileURL] in try? FileManager.default.removeItem(at: fileURL) }
    }

    /// Installs the C log sink once.
    static func installBridge() {
        ds_install_callbacks { level, message in
            guard let message else { return }
            let text = String(cString: message)
            let mapped: Log.Level = level == Int32(DS_LOG_ERROR) ? .error : level == Int32(DS_LOG_INFO) ? .info : .verbose
            Log.shared.append(mapped, text)
        }
    }
}
