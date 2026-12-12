import SwiftUI

struct TransferView: View {
    @Environment(ConnectionManager.self) private var connection
    @Environment(CameraLibrary.self) private var library
    @Environment(TransferQueue.self) private var queue
    @State private var showingDateRange = false
    @State private var lightbox: LightboxTarget?
    @Namespace private var zoom

    private var showsLibrary: Bool { connection.phase.isConnected || !library.items.isEmpty }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                CameraHero(compact: showsLibrary)
                    .padding(.top, showsLibrary ? 0 : 30)

                if showsLibrary {
                    LibrarySection(showingDateRange: $showingDateRange, zoom: zoom) { item in
                        lightbox = LightboxTarget(id: item.id)
                    }
                    .padding(.top, 28)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .padding(.bottom, 150)
            .animation(.smooth(duration: 0.5), value: showsLibrary)
        }
        .scrollIndicators(.hidden)
        .background(Backdrop())
        .refreshable { library.rescan() }
        .safeAreaInset(edge: .bottom) {
            if showsLibrary || queue.isRunning { TransferDock().transition(.move(edge: .bottom).combined(with: .opacity)) }
        }
        .sheet(isPresented: $showingDateRange) { DateRangeSheet() }
        .fullScreenCover(item: $lightbox) { target in
            Lightbox(items: library.matching, selection: target.id)
                .zoomTransition(sourceID: target.id, in: zoom)
        }
    }
}

struct LightboxTarget: Identifiable { let id: UInt32 }

// MARK: - Library

private struct LibrarySection: View {
    @Binding var showingDateRange: Bool
    let zoom: Namespace.ID
    let open: (CameraItem) -> Void
    @Environment(CameraLibrary.self) private var library

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            FilterBar(showingDateRange: $showingDateRange)
                .padding(.top, 4)
            VStack(alignment: .leading, spacing: 12) {
                Header()
                if Notes.isVisible(library) { Notes() }
            }
            .padding(.horizontal, 20)
            PhotoGrid(zoom: zoom, open: open)
        }
    }
}

private struct Header: View {
    @Environment(CameraLibrary.self) private var library

    var body: some View {
        let matching = library.matching
        let n = matching.count
        let picked = library.toTransfer.count
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(headline(n, picked: picked))
                .foregroundStyle(picked > 0 ? Theme.text : Theme.secondary)
                .contentTransition(.numericText())
                .animation(.snappy, value: picked)
                .animation(.snappy, value: n)
                .lineLimit(1)
            if let progress {
                HStack(spacing: 5) {
                    ProgressView().controlSize(.mini).tint(Theme.tertiary)
                    Text(progress).lineLimit(1)
                }
                .foregroundStyle(Theme.tertiary)
                .transition(.opacity)
            }
            Spacer(minLength: 8)
            if n > 0 {
                let all = library.allSelected(matching)
                Button { library.toggleAll(matching) } label: {
                    Text(all ? "Deselect all" : "Select all")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.text)
                        .padding(.vertical, 8)
                        .padding(.leading, 12)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.vertical, -8)
                .sensoryFeedback(.selection, trigger: all)
            }
        }
        .font(.system(size: 13))
        .animation(.snappy(duration: 0.2), value: progress)
    }

    private func headline(_ n: Int, picked: Int) -> String {
        if n == 0 { return library.isScanning ? "Looking for photos" : "No photos match these filters" }
        if picked > 0 { return "\(picked) of \(n) selected" }
        return n == 1 ? "1 photo" : "\(n) photos"
    }

    private var progress: String? {
        if library.isScanning {
            let p = library.scanProgress
            return p.total > 0 ? "\(p.done) of \(p.total)" : "Reading card"
        }
        if library.checkingRatings > 0 { return "Checking ratings" }
        return nil
    }
}

private struct Notes: View {
    @Environment(CameraLibrary.self) private var library

    static func isVisible(_ library: CameraLibrary) -> Bool {
        (library.stoppedEarly && !library.isScanning)
            || library.lastError != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if library.stoppedEarly && !library.isScanning {
                Button("Older photos weren't checked. Look further back") { library.scanFurther() }
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Theme.text)
                    .buttonStyle(.plain)
            }
            if let error = library.lastError {
                Text(error).font(.system(size: 13)).foregroundStyle(Theme.alert)
            }
        }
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
            .padding(.vertical, 2)
        }
        .scrollIndicators(.hidden)
        .scrollClipDisabled()
    }

    private var ratingMenu: some View {
        Menu {
            Button("Any rating") { library.filter.ratings = [] }
            Section("Pick one or more") {
                ForEach([5, 4, 3, 2, 1, 0], id: \.self) { n in
                    // Stays open so you can tick several ratings in a row.
                    Toggle(n == 0 ? "Unrated" : String(repeating: "★", count: n), isOn: Binding(
                        get: { library.filter.ratings.contains(n) },
                        set: { on in
                            if on { library.filter.ratings.insert(n) } else { library.filter.ratings.remove(n) }
                        }))
                    .accessibilityLabel(n == 0 ? "Unrated" : n == 1 ? "1 star" : "\(n) stars")
                    .menuActionDismissBehavior(.disabled)
                }
            }
        } label: {
            FilterPill(text: library.filter.ratingSummary, active: !library.filter.ratings.isEmpty, icon: "star.fill")
        }
        .accessibilityLabel("Rating, \(library.filter.ratingSummary)")
    }

    private var typeMenu: some View {
        Menu {
            Button("All files") { library.filter.kinds = [] }
            Section("Pick one or more") {
                ForEach(FileKind.filterable) { kind in
                    Toggle(kind.label, isOn: Binding(
                        get: { library.filter.kinds.contains(kind) },
                        set: { on in
                            if on { library.filter.kinds.insert(kind) } else { library.filter.kinds.remove(kind) }
                        }))
                    .menuActionDismissBehavior(.disabled)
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
    var icon: String? = nil

    var body: some View {
        HStack(spacing: 5) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(active ? Color(hex: 0xC79A2E) : Theme.tertiary)
            }
            Text(text)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 7, weight: .bold))
                .opacity(0.45)
        }
        .foregroundStyle(active ? Color.black : Theme.text)
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .background {
            if active { Capsule().fill(Color.white) } else { Capsule().fill(Color.clear).glass(in: Capsule()) }
        }
        .contentShape(Capsule())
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
        .presentationDetents([.medium])
    }
}

// MARK: - Grid

private struct PhotoGrid: View {
    @Environment(CameraLibrary.self) private var library
    @Environment(TransferQueue.self) private var queue
    let zoom: Namespace.ID
    let open: (CameraItem) -> Void

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 3)

    var body: some View {
        let groups = library.matchingByDay
        if groups.isEmpty {
            Text(library.items.isEmpty ? "Photos from the card appear here." : "Try a different rating, type or date.")
                .font(.system(size: 15))
                .foregroundStyle(Theme.tertiary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 50)
        } else {
            let states = Dictionary(queue.entries.map { ($0.id, $0.state) }, uniquingKeysWith: { a, _ in a })
            LazyVGrid(columns: columns, spacing: 2) {
                ForEach(groups) { group in
                    Section {
                        ForEach(group.items) { item in
                            PhotoCell(item: item, state: states[item.id], selected: library.isSelected(item),
                                      toggle: { library.toggleSelected(item) })
                                .matchedSource(id: item.id, in: zoom)
                                .onTapGesture { open(item) }
                        }
                    } header: {
                        DayHeader(group: group)
                    }
                }
            }
        }
    }
}

/// "Saturday 12 December" with a circle that picks the whole day.
private struct DayHeader: View {
    @Environment(CameraLibrary.self) private var library
    let group: DayGroup

    var body: some View {
        let all = library.allSelected(group.items)
        let title = Self.title(for: group.day)
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Theme.text)
                .lineLimit(1)
            Spacer(minLength: 8)
            Button { library.toggleAll(group.items) } label: {
                SelectionCircle(selected: all, ring: Theme.secondary)
                    .padding(8)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(-8)
            .sensoryFeedback(.selection, trigger: all)
            .accessibilityLabel(all ? "Deselect all from \(title)" : "Select all from \(title)")
        }
        .padding(.leading, 20)
        .padding(.trailing, 14)
        .padding(.top, 18)
        .padding(.bottom, 8)
        .animation(.snappy(duration: 0.2), value: all)
    }

    static func title(for day: Date?, now: Date = Date(), calendar: Calendar = .current) -> String {
        guard let day else { return "No date" }
        if calendar.isDate(day, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(day, inSameDayAs: yesterday) { return "Yesterday" }
        var style = Date.FormatStyle.dateTime.weekday(.wide).day().month(.wide)
        if calendar.component(.year, from: day) != calendar.component(.year, from: now) { style = style.year() }
        return day.formatted(style)
    }
}

/// White disc with a black tick when picked, an empty ring when not.
struct SelectionCircle: View {
    let selected: Bool
    var ring: Color = .white

    var body: some View {
        ZStack {
            Circle().fill(selected ? Color.white : Color.black.opacity(0.25))
            Circle().strokeBorder(selected ? Color.white : ring, lineWidth: 1.5)
            if selected {
                Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.black)
            }
        }
        .frame(width: 22, height: 22)
    }
}

struct PhotoCell: View {
    @Environment(CameraLibrary.self) private var library
    let item: CameraItem
    let state: TransferQueue.ItemState?
    let selected: Bool
    let toggle: () -> Void

    var body: some View {
        let slot = library.thumbSlot(for: item)
        Theme.raised
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image = slot.image {
                    Image(uiImage: image).resizable().scaledToFill().transition(.opacity)
                } else {
                    Image(systemName: item.object.kind == .video ? "video" : "photo")
                        .font(.system(size: 15, weight: .light))
                        .foregroundStyle(Theme.tertiary)
                }
            }
            .clipped()
            .overlay(alignment: .bottom) {
                LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .top, endPoint: .bottom)
                    .frame(height: 36)
                    .allowsHitTesting(false)
            }
            .overlay(alignment: .bottomLeading) { meta.padding(7) }
            .overlay(alignment: .bottomTrailing) { iPhoneBadge.padding(7) }
            .overlay(alignment: .bottom) { progressBar }
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityText)
            .accessibilityAddTraits(.isButton)
            .overlay(alignment: .topTrailing) { mark.padding(6) }
            .animation(.easeOut(duration: 0.25), value: slot.image != nil)
            .animation(.easeOut(duration: 0.2), value: item.rating)
            .animation(.snappy(duration: 0.2), value: selected)
            .onAppear { library.wantThumbnail(for: item) }
            .onDisappear { library.dropThumbnail(for: item) }
    }

    /// Already transferred and not part of the current run.
    private var onIPhone: Bool { item.alreadyTransferred && state == nil }

    private var meta: some View {
        HStack(spacing: 5) {
            if let r = item.rating, r > 0 {
                Stars(rating: r, size: 8.5).transition(.opacity)
            }
            if item.object.kind != .jpeg {
                Text(kindTag)
                    .font(.system(size: 9, weight: .bold).width(.expanded))
                    .foregroundStyle(.white.opacity(0.9))
            }
        }
        .shadow(color: .black.opacity(0.7), radius: 1.5, y: 0.5)
        .allowsHitTesting(false)
    }

    @ViewBuilder private var iPhoneBadge: some View {
        if onIPhone {
            Image(systemName: "iphone")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
                .shadow(color: .black.opacity(0.7), radius: 1.5, y: 0.5)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder private var mark: some View {
        switch state {
        case .done:
            badge("checkmark", fill: Theme.live)
                .transition(.scale.combined(with: .opacity))
        case .failed:
            badge("exclamationmark", fill: Theme.alert)
        case .saving, .downloading:
            ProgressView().controlSize(.mini).tint(.white)
                .frame(width: 22, height: 22)
                .background(Circle().fill(.black.opacity(0.4)))
        case .waiting:
            EmptyView()
        case nil:
            Button(action: toggle) {
                SelectionCircle(selected: selected)
                    .shadow(color: .black.opacity(0.3), radius: 2)
                    .padding(8)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(-8)
            .sensoryFeedback(.selection, trigger: selected)
            .accessibilityLabel(selected ? "Deselect" : "Select")
        }
    }

    private func badge(_ symbol: String, fill: Color) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(.black)
            .frame(width: 22, height: 22)
            .background(Circle().fill(fill))
    }

    @ViewBuilder private var progressBar: some View {
        if case .downloading(let p) = state {
            GeometryReader { geo in
                Rectangle().fill(.white)
                    .frame(width: geo.size.width * p, height: 2.5)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .animation(.linear(duration: 0.2), value: p)
            }
        }
    }

    private var kindTag: String {
        switch item.object.kind {
        case .raw: return "RAF"
        case .heif: return "HEIF"
        case .video: return "MOV"
        default: return (item.object.filename as NSString).pathExtension.uppercased()
        }
    }

    private var accessibilityText: String {
        var parts = [item.object.filename]
        if let r = item.rating, r > 0 { parts.append("\(r) stars") }
        if item.alreadyTransferred { parts.append("already on this iPhone") }
        if selected { parts.append("selected") }
        return parts.joined(separator: ", ")
    }
}

// MARK: - Dock

/// The one big action, floating over the photos. While a transfer runs the button itself fills up.
struct TransferDock: View {
    @Environment(ConnectionManager.self) private var connection
    @Environment(CameraLibrary.self) private var library
    @Environment(TransferQueue.self) private var queue
    @State private var dismissedSummary: String?

    var body: some View {
        VStack(spacing: 12) {
            if queue.isRunning && !connection.phase.isConnected {
                Text("The camera dropped out. Reconnecting, then carrying on.")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.secondary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .glass(in: Capsule())
                    .transition(.opacity)
            }
            if !queue.isRunning, let summary = queue.lastSummary, summary != dismissedSummary {
                CompletionCard(summary: summary) { withAnimation(.smooth) { dismissedSummary = summary } }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if queue.isRunning { running } else { idle }
        }
        .padding(.horizontal, 16)
        .padding(.top, 20)
        .padding(.bottom, 6)
        .background {
            LinearGradient(stops: [.init(color: .black.opacity(0), location: 0),
                                   .init(color: .black.opacity(0.85), location: 0.45),
                                   .init(color: .black, location: 1)], startPoint: .top, endPoint: .bottom)
                .padding(.top, -30)
                .ignoresSafeArea()
                .allowsHitTesting(false)
        }
        .animation(.smooth(duration: 0.35), value: queue.isRunning)
        .animation(.smooth(duration: 0.35), value: queue.lastSummary)
        .onChange(of: queue.isRunning) { _, running in
            // What made it to Photos leaves the selection; failures stay picked for another go.
            if !running { library.deselect(queue.entries.filter { $0.state == .done }.map(\.item)) }
        }
        .sensoryFeedback(.success, trigger: queue.lastSummary) { _, new in new != nil }
    }

    private var idle: some View {
        let count = library.toTransfer.count
        return Button { queue.start(library.toTransfer) } label: {
            Text(count == 0 ? "Select photos to transfer" : "Transfer \(count) to Photos")
                .contentTransition(.numericText(value: Double(count)))
        }
        .buttonStyle(PrimaryButtonStyle())
        .disabled(count == 0 || !connection.phase.isConnected)
        .animation(.snappy, value: count)
    }

    private var running: some View {
        HStack(spacing: 10) {
            ProgressCapsule(progress: queue.overallProgress,
                            title: queue.statusText.isEmpty ? "Starting" : queue.statusText)
            Button { queue.cancel() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.text)
                    .frame(width: 56, height: 56)
                    .glass(in: Circle(), interactive: true)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop transfer")
        }
    }
}

/// Glass capsule that fills with white as the transfer progresses; the label inverts where the fill passes under it.
private struct ProgressCapsule: View {
    let progress: Double
    let title: String

    var body: some View {
        ZStack {
            Capsule().fill(Color.clear).glass(in: Capsule())
            label.foregroundStyle(Theme.text)
            ZStack {
                Capsule().fill(Color.white)
                label.foregroundStyle(Color.black)
            }
            .mask(alignment: .leading) {
                GeometryReader { geo in
                    Rectangle().frame(width: max(0, geo.size.width * progress))
                }
            }
            .animation(.easeOut(duration: 0.35), value: progress)
        }
        .frame(height: 56)
        .clipShape(Capsule())
    }

    private var label: some View {
        HStack {
            Text(title).lineLimit(1)
            Spacer(minLength: 12)
            Text("\(Int(progress * 100))%").font(Theme.figure(15))
        }
        .font(.system(size: 16, weight: .semibold))
        .padding(.horizontal, 22)
    }
}

/// "5 saved to Photos." with the photos fanned out like a small stack of prints.
private struct CompletionCard: View {
    @Environment(CameraLibrary.self) private var library
    @Environment(TransferQueue.self) private var queue
    @Environment(\.openURL) private var openURL
    let summary: String
    let dismiss: () -> Void

    var body: some View {
        let done = Array(queue.entries.filter { $0.state == .done }.suffix(3).map(\.item))
        HStack(spacing: 16) {
            if !done.isEmpty {
                ZStack {
                    ForEach(Array(done.enumerated()), id: \.element.id) { i, item in
                        Group {
                            if let image = library.thumbnail(for: item) {
                                Image(uiImage: image).resizable().scaledToFill()
                            } else {
                                Theme.raised
                            }
                        }
                        .frame(width: 40, height: 40)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(.white.opacity(0.9), lineWidth: 1.5))
                        .rotationEffect(.degrees(Double(i - (done.count - 1)) * 9 + 4), anchor: .bottom)
                        .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                    }
                }
                .frame(width: 52, height: 48)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(summary)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.text)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Open Photos") {
                    if let url = URL(string: "photos-redirect://") { openURL(url) }
                }
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Theme.secondary)
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(Theme.tertiary)
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .glass(in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}

// MARK: - iOS 18 zoom transition, when available

extension View {
    @ViewBuilder func matchedSource(id: some Hashable, in ns: Namespace.ID) -> some View {
        if #available(iOS 18.0, *) { self.matchedTransitionSource(id: id, in: ns) } else { self }
    }

    @ViewBuilder func zoomTransition(sourceID: some Hashable, in ns: Namespace.ID) -> some View {
        if #available(iOS 18.0, *) { self.navigationTransition(.zoom(sourceID: sourceID, in: ns)) } else { self }
    }
}
