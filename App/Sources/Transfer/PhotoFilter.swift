import Foundation

/// The filter you set on the Transfer screen. Everything is optional and selectable;
/// the app only remembers what you used last time.
struct PhotoFilter: Codable, Equatable, Sendable {
    /// Star ratings to include. 0 means "unrated". Empty = any rating.
    var ratings: Set<Int> = []
    /// File kinds to include. Empty = any kind.
    var kinds: Set<FileKind> = [.jpeg]
    var date: DateFilter = .any

    enum DateFilter: Codable, Equatable, Sendable {
        case any
        case today
        case last7Days
        case sinceLastTransfer
        case range(from: Date, to: Date)

        var label: String {
            switch self {
            case .any: return "Any date"
            case .today: return "Today"
            case .last7Days: return "Last 7 days"
            case .sinceLastTransfer: return "Since last transfer"
            case .range:
                guard let d = days else { return "" }
                let f = DateFormatter()
                f.dateFormat = "MMM d"
                return Calendar.current.isDate(d.from, inSameDayAs: d.to) ? f.string(from: d.from) : "\(f.string(from: d.from)) – \(f.string(from: d.to))"
            }
        }

        /// A chosen range, earlier day first: one saved the wrong way round ("Dec 20 – Dec 19",
        /// which matched nothing) still means the days between.
        var days: (from: Date, to: Date)? {
            guard case .range(let a, let b) = self else { return nil }
            return a <= b ? (a, b) : (b, a)
        }
    }

    var needsRating: Bool { !ratings.isEmpty }

    /// Lower bound on capture date, if the date filter has one. Used to stop scanning
    /// the card once we are clearly past the photos you asked for.
    func earliestDate(lastTransfer: Date?, now: Date = Date(), calendar: Calendar = .current) -> Date? {
        switch date {
        case .any: return nil
        case .today: return calendar.startOfDay(for: now)
        case .last7Days: return calendar.date(byAdding: .day, value: -6, to: calendar.startOfDay(for: now))
        case .sinceLastTransfer: return lastTransfer
        case .range: return days.map { calendar.startOfDay(for: $0.from) }
        }
    }

    private var days: (from: Date, to: Date)? { date.days }

    func matchesKind(_ kind: FileKind) -> Bool { kinds.isEmpty || kinds.contains(kind) }

    /// `sent`: the photo is on this iPhone. Only "Since last transfer" asks, for a photo taken
    /// in the same second as the newest one sent (a burst): it's new unless it went across too.
    func matchesDate(_ captured: Date?, lastTransfer: Date?, sent: Bool = true, now: Date = Date(), calendar: Calendar = .current) -> Bool {
        switch date {
        case .any:
            return true
        case .sinceLastTransfer:
            // Never transferred before: everything counts as new.
            guard let lastTransfer else { return true }
            guard let captured else { return true }
            return captured > lastTransfer || (captured == lastTransfer && !sent)
        default:
            guard let captured else { return false }
            if let lower = earliestDate(lastTransfer: lastTransfer, now: now, calendar: calendar), captured < lower { return false }
            if let to = days?.to {
                let endOfDay = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: to))!
                if captured >= endOfDay { return false }
            }
            return true
        }
    }

    /// nil rating = not known yet.
    func matchesRating(_ rating: Int?) -> Bool? {
        if ratings.isEmpty { return true }
        guard let rating else { return nil }
        return ratings.contains(rating)
    }

    var ratingSummary: String {
        if ratings.isEmpty { return "Any rating" }
        let sorted = ratings.sorted()
        // The pill shows a star icon, so no ★ here. "3 and up" when the selection is a contiguous run up to 5.
        if sorted.last == 5, sorted.count > 1, sorted.first! > 0,
           sorted == Array(sorted.first!...5) {
            return "\(sorted.first!) and up"
        }
        return sorted.map { $0 == 0 ? "Unrated" : "\($0)" }.joined(separator: ", ")
    }

    var kindSummary: String {
        if kinds.isEmpty { return "All files" }
        return FileKind.filterable.filter { kinds.contains($0) }.map(\.label).joined(separator: " + ")
    }
}

/// Remembers the last filter between launches.
enum FilterStore {
    private static let key = "downlink.filter.v1"

    static func load() -> PhotoFilter {
        guard let data = UserDefaults.standard.data(forKey: key),
              let filter = try? JSONDecoder().decode(PhotoFilter.self, from: data) else { return PhotoFilter() }
        return filter
    }

    static func save(_ filter: PhotoFilter) {
        if let data = try? JSONEncoder().encode(filter) { UserDefaults.standard.set(data, forKey: key) }
    }
}
