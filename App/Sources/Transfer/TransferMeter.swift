import Foundation

/// Where a transfer's time goes, for the log: one line per file and one for the run.
/// The camera's idle time between files is the gap from one download's end to the next one's
/// start, as the camera queue saw them; saving overlaps the next download, so it only shows up
/// there when saves fall behind.
struct TransferMeter {
    private let start: Date
    private var lastDownloadEnd: Date?

    private(set) var files = 0
    private(set) var bytes: Int64 = 0
    private(set) var downloading: TimeInterval = 0
    private(set) var idle: TimeInterval = 0
    private(set) var waitingForSaves: TimeInterval = 0

    init(now: Date = Date()) { start = now }

    /// A download came back, whole or not. Returns how long the camera sat idle before it.
    mutating func downloaded(_ stats: DownloadStats) -> TimeInterval {
        let gap = lastDownloadEnd.map { max(0, stats.started.timeIntervalSince($0)) } ?? 0
        idle += gap
        downloading += max(0, stats.ended.timeIntervalSince(stats.started))
        lastDownloadEnd = stats.ended
        return gap
    }

    mutating func waitedForSaves(_ seconds: TimeInterval) { waitingForSaves += seconds }

    /// A file saved: counts towards the run's speed.
    mutating func fileSaved(bytes size: Int64) {
        files += 1
        bytes += size
    }

    /// "DSCF0801.JPG: 8.0 MB, info 55 ms, first chunk 357 ms (first byte 82 ms), steady 3.6 MB/s, ..."
    static func fileLine(_ name: String, _ stats: DownloadStats, save: TimeInterval, gap: TimeInterval) -> String {
        "Sent \(name): \(stats.summary), save \(String(format: "%.2f", save)) s, camera idle \(ms(gap)) before it"
    }

    /// "Transfer: 14 files, 98.0 MB in 38.2 s: 2.57 MB/s, 22.0 photos/min ..."
    func runLine(now: Date = Date()) -> String {
        let elapsed = max(now.timeIntervalSince(start), 0.001)
        let mb = Double(bytes) / 1e6
        return "Transfer: \(files) file\(files == 1 ? "" : "s"), \(String(format: "%.1f", mb)) MB in \(String(format: "%.1f", elapsed)) s: "
            + "\(String(format: "%.2f", mb / elapsed)) MB/s, \(String(format: "%.1f", Double(files) / elapsed * 60)) photos/min "
            + "(downloading \(String(format: "%.1f", downloading)) s, camera idle between files \(String(format: "%.1f", idle)) s, "
            + "waited for saves \(String(format: "%.1f", waitingForSaves)) s)"
    }

    private static func ms(_ t: TimeInterval) -> String { "\(Int((t * 1000).rounded())) ms" }
}
