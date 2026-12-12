import SwiftUI

struct TransferView: View {
    @Environment(ConnectionManager.self) private var connection
    @Environment(CameraLibrary.self) private var library
    @Environment(TransferQueue.self) private var queue
    @State private var showingDateRange = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                CameraHeader()
                    .padding(.horizontal, 20)
                    .padding(.top, 12)

                VStack(alignment: .leading, spacing: 16) {
                    FilterBar(showingDateRange: $showingDateRange)
                    SheetSummary()
                        .padding(.horizontal, 20)
                }

                ContactSheet()
            }
            .padding(.bottom, 140)
        }
        .scrollIndicators(.hidden)
        .background(Theme.paper.ignoresSafeArea())
        .refreshable { library.rescan() }
        .safeAreaInset(edge: .bottom) { TransferBar() }
        .sheet(isPresented: $showingDateRange) { DateRangeSheet() }
    }
}

// MARK: - Summary above the contact sheet

private struct SheetSummary: View {
    @Environment(ConnectionManager.self) private var connection
    @Environment(CameraLibrary.self) private var library

    var body: some View {
        let matching = library.matching.count
        let already = matching - library.toTransfer.count
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(headline(matching))
                    .font(Theme.display(24))
                    .foregroundStyle(Theme.ink)
                    .contentTransition(.numericText())
                    .animation(.snappy, value: matching)
                Spacer()
                if let progress = progressText {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(progress)
                    }
                    .font(.footnote)
                    .foregroundStyle(Theme.inkSoft)
                }
            }

            if already > 0 {
                Toggle(isOn: Binding(get: { library.skipAlreadyTransferred }, set: { library.skipAlreadyTransferred = $0 })) {
                    Text(already == 1 ? "Skip the 1 already on this iPhone" : "Skip the \(already) already on this iPhone")
                        .font(.subheadline)
                        .foregroundStyle(Theme.inkSoft)
                }
                .tint(Theme.emulsion)
            }

            if library.stoppedEarly && !library.isScanning {
                InlineAction("Older photos weren't checked. Look further back") { library.scanFurther() }
            }

            if let error = library.lastError {
                Text(error).font(.footnote).foregroundStyle(Theme.alert)
            }
        }
    }

    private func headline(_ n: Int) -> String {
        if n == 0 {
            if !connection.phase.isConnected && library.items.isEmpty { return "Nothing loaded yet" }
            return library.isScanning ? "Looking for matches" : "No photos match"
        }
        return n == 1 ? "1 photo matches" : "\(n) photos match"
    }

    private var progressText: String? {
        if library.isScanning {
            let p = library.scanProgress
            return p.total > 0 ? "Reading \(p.done) of \(p.total)" : "Reading the card"
        }
        if library.checkingRatings > 0 { return "Checking ratings, \(library.checkingRatings) left" }
        return nil
    }
}

// MARK: - Filters

struct FilterBar: View {
    @Environment(CameraLibrary.self) private var library
    @Binding var showingDateRange: Bool

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ratingMenu
                typeMenu
                dateMenu
            }
            .padding(.horizontal, 20)
        }
        .scrollIndicators(.hidden)
    }

    private var ratingMenu: some View {
        Menu {
            Section {
                Button("Any rating") { library.filter.ratings = [] }
                Button("5★ only") { library.filter.ratings = [5] }
                Button("4★ and up") { library.filter.ratings = Set(4...5) }
                Button("3★ and up") { library.filter.ratings = Set(3...5) }
            }
            Section("Choose ratings") {
                ForEach([5, 4, 3, 2, 1, 0], id: \.self) { n in
                    Toggle(n == 0 ? "Unrated" : String(repeating: "★", count: n), isOn: Binding(
                        get: { library.filter.ratings.contains(n) },
                        set: { on in
                            if on { library.filter.ratings.insert(n) } else { library.filter.ratings.remove(n) }
                        }))
                }
            }
        } label: {
            FilterPill(text: library.filter.ratingSummary, active: !library.filter.ratings.isEmpty, star: true)
        }
    }

    private var typeMenu: some View {
        Menu {
            Button("All files") { library.filter.kinds = [] }
            Section("Choose types") {
                ForEach(FileKind.filterable) { kind in
                    Toggle(kind.label, isOn: Binding(
                        get: { library.filter.kinds.contains(kind) },
                        set: { on in
                            if on { library.filter.kinds.insert(kind) } else { library.filter.kinds.remove(kind) }
                        }))
                }
            }
        } label: {
            FilterPill(text: library.filter.kindSummary, active: !library.filter.kinds.isEmpty)
        }
    }

    private var dateMenu: some View {
        Menu {
            Button("Any date") { library.filter.date = .any }
            Button("Today") { library.filter.date = .today }
            Button("Last 7 days") { library.filter.date = .last7Days }
            Button("Since last transfer") { library.filter.date = .sinceLastTransfer }
            Button("Choose dates…") { showingDateRange = true }
        } label: {
            FilterPill(text: library.filter.date.label, active: library.filter.date != .any)
        }
    }
}

struct FilterPill: View {
    let text: String
    let active: Bool
    var star = false

    var body: some View {
        HStack(spacing: 6) {
            if star {
                Image(systemName: "star.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(active ? Theme.edgePrint : Theme.inkSoft)
            }
            Text(text)
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .bold))
                .opacity(0.6)
        }
        .foregroundStyle(active ? Theme.paper : Theme.ink)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(active ? Theme.ink : Theme.sheet, in: Capsule())
        .overlay(Capsule().strokeBorder(active ? Color.clear : Theme.hairline, lineWidth: 0.5))
        .animation(.snappy(duration: 0.2), value: active)
    }
}

struct DateRangeSheet: View {
    @Environment(CameraLibrary.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var from = Calendar.current.startOfDay(for: Date())
    @State private var to = Date()

    var body: some View {
        NavigationStack {
            Form {
                DatePicker("From", selection: $from, displayedComponents: .date)
                DatePicker("To", selection: $to, in: from..., displayedComponents: .date)
            }
            .scrollContentBackground(.hidden)
            .background(Theme.paper)
            .navigationTitle("Choose dates")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        library.filter.date = .range(from: from, to: to)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear {
                if case .range(let f, let t) = library.filter.date { from = f; to = t }
            }
        }
        .tint(Theme.emulsion)
        .presentationDetents([.medium])
    }
}

// MARK: - Contact sheet

/// The matching photos laid out like a darkroom contact sheet: strips of three frames
/// on film base, with frame numbers and stars printed along the edge.
struct ContactSheet: View {
    @Environment(CameraLibrary.self) private var library
    @Environment(TransferQueue.self) private var queue

    private let perStrip = 3

    var body: some View {
        let items = library.matching
        LazyVStack(spacing: 10) {
            if items.isEmpty {
                FilmStrip(frames: [], perStrip: perStrip, states: [:])
                    .opacity(0.9)
                Text(emptyText)
                    .font(.subheadline)
                    .foregroundStyle(Theme.inkSoft)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.top, 4)
            } else {
                let strips = stride(from: 0, to: items.count, by: perStrip).map { Array(items[$0..<min($0 + perStrip, items.count)]) }
                ForEach(Array(strips.enumerated()), id: \.offset) { _, strip in
                    FilmStrip(frames: strip, perStrip: perStrip, states: states(for: strip))
                }
            }
        }
    }

    private var emptyText: String {
        library.items.isEmpty ? "Photos on the card appear here once the camera is connected." : "Try a different rating, type or date."
    }

    private func states(for strip: [CameraItem]) -> [UInt32: TransferQueue.ItemState] {
        var out: [UInt32: TransferQueue.ItemState] = [:]
        for entry in queue.entries where strip.contains(where: { $0.id == entry.id }) { out[entry.id] = entry.state }
        return out
    }
}

struct FilmStrip: View {
    let frames: [CameraItem]
    let perStrip: Int
    let states: [UInt32: TransferQueue.ItemState]

    var body: some View {
        VStack(spacing: 0) {
            Sprockets()
            HStack(spacing: 6) {
                ForEach(0..<perStrip, id: \.self) { i in
                    if i < frames.count {
                        Frame(item: frames[i], state: states[frames[i].id])
                    } else {
                        UnexposedFrame()
                    }
                }
            }
            .padding(.horizontal, 10)
            Sprockets()
        }
        .background(Theme.filmBase)
    }
}

/// A row of punched sprocket holes; the holes show the paper behind the film.
struct Sprockets: View {
    var body: some View {
        Canvas { ctx, size in
            let hole = CGSize(width: 7, height: 9)
            let pitch: CGFloat = 15
            let count = Int(size.width / pitch)
            let start = (size.width - CGFloat(count) * pitch) / 2 + (pitch - hole.width) / 2
            for i in 0..<count {
                let rect = CGRect(x: start + CGFloat(i) * pitch, y: (size.height - hole.height) / 2, width: hole.width, height: hole.height)
                ctx.fill(Path(roundedRect: rect, cornerRadius: 1.8), with: .color(Theme.paper))
            }
        }
        .frame(height: 22)
        .accessibilityHidden(true)
    }
}

struct Frame: View {
    @Environment(CameraLibrary.self) private var library
    let item: CameraItem
    let state: TransferQueue.ItemState?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Color.black
                .aspectRatio(3 / 2, contentMode: .fit)
                .overlay {
                    if let image = library.thumbnail(for: item) {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .transition(.opacity)
                    } else {
                        Image(systemName: item.object.kind == .video ? "video" : "photo")
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.25))
                    }
                }
                .clipped()
                .overlay(alignment: .topTrailing) { badge.padding(5) }
                .overlay(alignment: .bottom) { progress }
                .saturation(dimmed ? 0.2 : 1)
                .opacity(dimmed ? 0.55 : 1)
                .animation(.easeOut(duration: 0.25), value: library.thumbnail(for: item) != nil)
                .onAppear { library.loadThumbnail(for: item) }

            EdgePrint(item: item)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var dimmed: Bool { item.alreadyTransferred && state == nil }

    @ViewBuilder private var badge: some View {
        switch state {
        case .done:
            Image(systemName: "checkmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(Theme.emulsion, in: Circle())
                .transition(.scale.combined(with: .opacity))
        case .failed:
            Image(systemName: "exclamationmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(Theme.alert, in: Circle())
        case .saving:
            ProgressView().controlSize(.mini).tint(.white)
        default:
            EmptyView()
        }
    }

    @ViewBuilder private var progress: some View {
        if case .downloading(let p) = state {
            GeometryReader { geo in
                Rectangle()
                    .fill(Theme.edgePrint)
                    .frame(width: geo.size.width * p, height: 3)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .animation(.linear(duration: 0.2), value: p)
            }
        }
    }

    private var accessibilityText: String {
        var parts = [item.object.filename]
        if let r = item.rating, r > 0 { parts.append("\(r) stars") }
        if item.alreadyTransferred { parts.append("already on this iPhone") }
        return parts.joined(separator: ", ")
    }
}

/// Frame number, file type (when it isn't a JPEG) and stars, printed like film edge marks.
struct EdgePrint: View {
    let item: CameraItem

    var body: some View {
        HStack(spacing: 5) {
            Text(frameNumber)
                .font(Theme.edge(13))
                .foregroundStyle(Theme.edgePrint.opacity(0.85))
            if item.object.kind != .jpeg {
                Text(kindTag)
                    .font(Theme.edge(11))
                    .foregroundStyle(Theme.filmBase)
                    .padding(.horizontal, 3)
                    .background(Theme.edgePrint.opacity(0.8), in: RoundedRectangle(cornerRadius: 2))
            }
            Spacer(minLength: 0)
            if let rating = item.rating, rating > 0 {
                EdgeStars(rating: rating, size: 7.5)
            }
            if item.alreadyTransferred {
                Image(systemName: "iphone")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(Theme.edgePrint.opacity(0.7))
            }
        }
        .lineLimit(1)
        .frame(height: 12)
    }

    private var frameNumber: String {
        let n = CameraLibrary.fileNumber(item.object.filename)
        return n > 0 ? String(n) : item.object.filename
    }

    private var kindTag: String {
        switch item.object.kind {
        case .raw: return "RAF"
        case .heif: return "HIF"
        case .video: return "MOV"
        default: return (item.object.filename as NSString).pathExtension.uppercased()
        }
    }
}

struct UnexposedFrame: View {
    var body: some View {
        VStack(spacing: 5) {
            Rectangle()
                .fill(Color.white.opacity(0.03))
                .aspectRatio(3 / 2, contentMode: .fit)
            Color.clear.frame(height: 12)
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Transfer bar

/// The one big action. While a transfer runs, the button itself fills up as progress.
struct TransferBar: View {
    @Environment(ConnectionManager.self) private var connection
    @Environment(CameraLibrary.self) private var library
    @Environment(TransferQueue.self) private var queue

    var body: some View {
        VStack(spacing: 10) {
            if let note {
                Text(note)
                    .font(.footnote)
                    .foregroundStyle(Theme.inkSoft)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 6)
                    .transition(.opacity)
            }
            if queue.isRunning {
                running
            } else {
                idle
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 8)
        .background {
            LinearGradient(colors: [Theme.paper.opacity(0), Theme.paper.opacity(0.92), Theme.paper],
                           startPoint: .top, endPoint: .init(x: 0.5, y: 0.35))
                .ignoresSafeArea()
        }
        .animation(.snappy, value: queue.isRunning)
    }

    private var note: String? {
        if queue.isRunning && !connection.phase.isConnected {
            return "The camera dropped out. Darkslide is reconnecting and will carry on."
        }
        if !queue.isRunning { return queue.lastSummary }
        return nil
    }

    private var idle: some View {
        let count = library.toTransfer.count
        return Button { queue.start(library.toTransfer) } label: {
            Text(count == 0 ? "Nothing to transfer" : "Transfer \(count) to Photos")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(FilledButtonStyle())
        .disabled(count == 0 || !connection.phase.isConnected)
    }

    private var running: some View {
        HStack(spacing: 10) {
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.emulsion.opacity(0.18))
                GeometryReader { geo in
                    Capsule()
                        .fill(Theme.emulsion)
                        .frame(width: max(geo.size.height, geo.size.width * queue.overallProgress))
                        .animation(.easeOut(duration: 0.3), value: queue.overallProgress)
                }
                HStack {
                    Text(queue.statusText.isEmpty ? "Starting" : queue.statusText)
                    Spacer()
                    Text("\(Int(queue.overallProgress * 100))%").monospacedDigit()
                }
                .font(.headline)
                .foregroundStyle(.white)
                .padding(.horizontal, 20)
                .shadow(color: .black.opacity(0.15), radius: 1, y: 0.5)
            }
            .frame(height: 54)
            .clipShape(Capsule())

            Button { queue.cancel() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(Theme.ink)
                    .frame(width: 54, height: 54)
                    .background(Theme.sheet, in: Circle())
                    .overlay(Circle().strokeBorder(Theme.hairline, lineWidth: 0.5))
            }
            .accessibilityLabel("Stop transfer")
        }
    }
}
