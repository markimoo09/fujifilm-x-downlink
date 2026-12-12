import SwiftUI

struct TransferView: View {
    @Environment(ConnectionManager.self) private var connection
    @Environment(CameraLibrary.self) private var library
    @Environment(TransferQueue.self) private var queue
    @State private var showingDateRange = false

    private let columns = [GridItem(.adaptive(minimum: 104), spacing: 3)]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ConnectionCard()
                    FilterBar(showingDateRange: $showingDateRange)
                    summary
                    grid
                }
                .padding(.horizontal)
                .padding(.bottom, 110)
            }
            .navigationTitle("Transfer")
            .refreshable { library.rescan() }
            .safeAreaInset(edge: .bottom) { bottomBar }
            .sheet(isPresented: $showingDateRange) { DateRangeSheet() }
        }
    }

    // MARK: Summary line

    @ViewBuilder private var summary: some View {
        let matching = library.matching
        let toSend = library.toTransfer
        let already = matching.count - toSend.count
        VStack(alignment: .leading, spacing: 4) {
            if connection.phase.isConnected || !library.items.isEmpty {
                Text(matchText(matching.count, toSend.count, already))
                    .font(.subheadline.weight(.semibold))
                if library.isScanning {
                    Label(scanText, systemImage: "arrow.triangle.2.circlepath")
                        .font(.footnote).foregroundStyle(.secondary)
                } else if library.checkingRatings > 0 {
                    Label("Checking star ratings… \(library.checkingRatings) left", systemImage: "star")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if library.stoppedEarly && !library.isScanning {
                    Button("Older photos weren't checked. Look further back") { library.scanFurther() }
                        .font(.footnote)
                }
                if already > 0 {
                    Toggle("Skip \(already) already on this iPhone", isOn: Binding(
                        get: { library.skipAlreadyTransferred },
                        set: { library.skipAlreadyTransferred = $0 }))
                        .font(.footnote)
                        .tint(.orange)
                }
                if let error = library.lastError {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
            }
        }
    }

    private var scanText: String {
        let p = library.scanProgress
        return p.total > 0 ? "Reading the card… \(p.done) of \(p.total)" : "Reading the card…"
    }

    private func matchText(_ matching: Int, _ toSend: Int, _ already: Int) -> String {
        if matching == 0 { return library.isScanning ? "Looking for matching photos…" : "No photos match these filters" }
        return matching == 1 ? "1 photo matches" : "\(matching) photos match"
    }

    // MARK: Grid

    private var grid: some View {
        LazyVGrid(columns: columns, spacing: 3) {
            ForEach(library.matching) { item in
                Thumbnail(item: item, state: queue.entries.first(where: { $0.id == item.id })?.state)
                    .onAppear { library.loadThumbnail(for: item) }
            }
        }
    }

    // MARK: Bottom bar

    @ViewBuilder private var bottomBar: some View {
        VStack(spacing: 8) {
            if queue.isRunning {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(queue.statusText).font(.subheadline.weight(.semibold))
                        Spacer()
                        Text("\(Int(queue.overallProgress * 100))%").font(.subheadline.monospacedDigit())
                    }
                    ProgressView(value: queue.overallProgress)
                    if !connection.phase.isConnected {
                        Text("Waiting for the camera to reconnect. The transfer will continue by itself.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Button(role: .destructive) { queue.cancel() } label: {
                    Text("Stop").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            } else {
                if let summary = queue.lastSummary {
                    Text(summary).font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                }
                let count = library.toTransfer.count
                Button { queue.start(library.toTransfer) } label: {
                    Text(count == 0 ? "Nothing to transfer" : "Transfer \(count) to Photos")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(count == 0 || !connection.phase.isConnected)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.bar)
    }
}

// MARK: - Filter bar

struct FilterBar: View {
    @Environment(CameraLibrary.self) private var library
    @Binding var showingDateRange: Bool

    var body: some View {
        @Bindable var library = library
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ratingMenu
                typeMenu
                dateMenu
            }
        }
    }

    private var ratingMenu: some View {
        Menu {
            Section("Quick picks") {
                Button("Any rating") { library.filter.ratings = [] }
                ForEach([5, 4, 3], id: \.self) { n in
                    Button(n == 5 ? "5★ only" : "\(n)★ and up") { library.filter.ratings = Set(n...5) }
                }
            }
            Section("Pick any") {
                ForEach([5, 4, 3, 2, 1, 0], id: \.self) { n in
                    Toggle(n == 0 ? "Unrated" : String(repeating: "★", count: n), isOn: Binding(
                        get: { library.filter.ratings.contains(n) },
                        set: { on in
                            if on { library.filter.ratings.insert(n) } else { library.filter.ratings.remove(n) }
                        }))
                }
            }
        } label: {
            Chip(icon: "star.fill", text: library.filter.ratingSummary, active: !library.filter.ratings.isEmpty)
        }
    }

    private var typeMenu: some View {
        Menu {
            Button("All files") { library.filter.kinds = [] }
            ForEach(FileKind.filterable) { kind in
                Toggle(kind.label, isOn: Binding(
                    get: { library.filter.kinds.contains(kind) },
                    set: { on in
                        if on { library.filter.kinds.insert(kind) } else { library.filter.kinds.remove(kind) }
                    }))
            }
        } label: {
            Chip(icon: "doc", text: library.filter.kindSummary, active: !library.filter.kinds.isEmpty)
        }
    }

    private var dateMenu: some View {
        Menu {
            Button("Any date") { library.filter.date = .any }
            Button("Today") { library.filter.date = .today }
            Button("Last 7 days") { library.filter.date = .last7Days }
            Button("Since last transfer") { library.filter.date = .sinceLastTransfer }
            Button("Pick dates…") { showingDateRange = true }
        } label: {
            Chip(icon: "calendar", text: library.filter.date.label, active: library.filter.date != .any)
        }
    }
}

struct Chip: View {
    let icon: String
    let text: String
    let active: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon).font(.caption)
            Text(text).font(.subheadline.weight(.medium)).lineLimit(1)
            Image(systemName: "chevron.down").font(.caption2)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(active ? Color.orange.opacity(0.18) : Color(.secondarySystemBackground), in: Capsule())
        .foregroundStyle(active ? Color.orange : Color.primary)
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
            .navigationTitle("Pick dates")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        library.filter.date = .range(from: from, to: to)
                        dismiss()
                    }
                }
            }
            .onAppear {
                if case .range(let f, let t) = library.filter.date { from = f; to = t }
            }
        }
        .presentationDetents([.medium])
    }
}

// MARK: - Thumbnail

struct Thumbnail: View {
    @Environment(CameraLibrary.self) private var library
    let item: CameraItem
    let state: TransferQueue.ItemState?

    var body: some View {
        Color(.secondarySystemBackground)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image = library.thumbnail(for: item) {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: item.object.kind == .video ? "video" : "photo")
                        .foregroundStyle(.tertiary)
                }
            }
            .clipped()
            .overlay(alignment: .bottomLeading) {
                if let rating = item.rating, rating > 0 {
                    Text(String(repeating: "★", count: rating))
                        .font(.caption2)
                        .padding(.horizontal, 4).padding(.vertical, 2)
                        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 4))
                        .foregroundStyle(.yellow)
                        .padding(4)
                }
            }
            .overlay(alignment: .topTrailing) { badge.padding(4) }
            .overlay(alignment: .bottom) {
                if case .downloading(let p) = state {
                    ProgressView(value: p).tint(.white).padding(6)
                }
            }
            .opacity(item.alreadyTransferred && state == nil ? 0.55 : 1)
            .accessibilityLabel("\(item.object.filename)\(item.rating.map { ", \($0) stars" } ?? "")")
    }

    @ViewBuilder private var badge: some View {
        switch state {
        case .done:
            Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.multicolor).foregroundStyle(.white, .green)
        case .failed:
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.white, .red)
        case .saving:
            ProgressView().controlSize(.small)
        default:
            if item.alreadyTransferred {
                Image(systemName: "iphone").font(.caption).padding(3)
                    .background(.black.opacity(0.55), in: Circle()).foregroundStyle(.white)
            }
        }
    }
}
