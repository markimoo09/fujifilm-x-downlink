import SwiftUI

struct TransferView: View {
    @Environment(ConnectionManager.self) private var connection
    @Environment(CameraLibrary.self) private var library
    @Environment(TransferQueue.self) private var queue
    @AppStorage("downlink.preferredModel") private var preferredModel = "x-m5"
    @State private var showingDateRange = false
    @State private var lightbox: LightboxTarget?
    /// The run whose card was closed (or that ended while disconnected): it stays closed.
    @State private var dismissedRun: Int?
    @Namespace private var zoom

    /// The photos stay up while connected and while there's a listing, so a dropped link or a trip
    /// to the background reconnects quietly underneath them. Disconnecting empties the listing,
    /// which brings back the camera; so does having to pair again.
    private var showsLibrary: Bool {
        guard !connection.phase.needsPairing else { return false }
        // Joining the camera's Wi-Fi needs you; its network and password are on the camera stage.
        if case .joinWiFi = connection.phase { return false }
        return connection.phase.isConnected || !library.items.isEmpty
    }

    var body: some View {
        ZStack {
            if showsLibrary {
                libraryScreen.transition(.opacity)
            } else {
                stage.transition(.opacity)
            }
        }
        .background(Backdrop())
        .animation(.smooth(duration: 0.5), value: showsLibrary)
        .sheet(isPresented: $showingDateRange) { DateRangeSheet() }
        .fullScreenCover(item: $lightbox) { target in
            Lightbox(items: target.items, selection: target.id)
                .zoomTransition(sourceID: target.id, in: zoom)
        }
        .onChange(of: queue.isRunning) { _, running in
            // What made it to Photos leaves the selection; failures stay picked for another go.
            if !running { library.deselect(queue.entries.filter { $0.state == .done }.map(\.item)) }
        }
        .onChange(of: queue.summary) { _, summary in
            // A transfer stopped by Disconnect doesn't greet you with its summary next time.
            if !showsLibrary, let summary { dismissedRun = summary.run }
        }
        .sensoryFeedback(trigger: queue.summary) { _, new in
            guard let new, showsLibrary else { return nil }
            return new.outcome == .finished ? .success : .warning
        }
    }

    /// The camera, centred in the space between the status bar and the tab bar (a little above
    /// centre, where the eye expects it); taller steps like pairing simply scroll.
    private var stage: some View {
        GeometryReader { geo in
            ScrollView {
                CameraHero()
                    .padding(.top, 12)
                    .padding(.bottom, 44)
                    .frame(minHeight: geo.size.height)
            }
            .scrollIndicators(.hidden)
        }
    }

    private var libraryScreen: some View {
        ScrollView {
            LibrarySection(showingDateRange: $showingDateRange, zoom: zoom) { item in
                lightbox = LightboxTarget(id: item.id, items: library.matching)
            }
            .padding(.top, 4)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .refreshable { library.rescan() }
        .safeAreaInset(edge: .top, spacing: 0) {
            LibraryTopBar(title: connection.modelName(preferred: preferredModel), link: link,
                          transferRunning: queue.isRunning,
                          disconnect: disconnect,
                          reconnect: { connection.connect() })
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            TransferDock(dismissedRun: $dismissedRun)
        }
    }

    private var link: LibraryTopBar.Link {
        if connection.phase.isConnected { return .live }
        return connection.isConnecting ? .reconnecting : .offline
    }

    /// Ends the session on purpose: stops a running transfer, keeps the app from reconnecting
    /// until Connect is tapped, and empties the listing so the camera stage shows.
    private func disconnect() {
        queue.cancel()
        queue.forgetResults()
        dismissedRun = queue.runID
        connection.disconnectByUser()
        library.reset()
    }
}

/// The photo opened full screen, and the photos you can swipe through: the ones showing when
/// it opened. Taken then, so the lightbox keeps them (and its Close button) whatever the
/// listing does meanwhile.
struct LightboxTarget: Identifiable {
    let id: UInt32
    let items: [CameraItem]
}

// MARK: - Top bar

/// Back (which disconnects, after asking) and the camera's name. Pinned; the photos scroll up
/// into a soft fade. While the link is being restored a light sweeps under the name.
private struct LibraryTopBar: View {
    enum Link { case live, reconnecting, offline }

    let title: String
    let link: Link
    let transferRunning: Bool
    let disconnect: () -> Void
    let reconnect: () -> Void
    @State private var confirming = false

    var body: some View {
        ZStack {
            Text(title)
                .font(Theme.model(17))
                .foregroundStyle(Theme.text)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .overlay(alignment: .bottom) {
                    if link == .reconnecting {
                        SweepLoader(intensity: 0.9)
                            .offset(y: 9)
                            .accessibilityLabel("Reconnecting")
                            .transition(.opacity)
                    }
                }
                .padding(.horizontal, 110)
            HStack {
                Button { confirming = true } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Theme.text)
                        .frame(width: 40, height: 40)
                        .glass(in: Circle(), interactive: true)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Back")
                .accessibilityHint("Disconnects from the camera")
                .confirmationDialog("Disconnect from \(title)?", isPresented: $confirming, titleVisibility: .visible) {
                    Button("Disconnect", role: .destructive, action: disconnect)
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text(transferRunning
                         ? "The transfer will stop. Photos already saved stay in Photos."
                         : "Downlink won't reconnect until you tap Connect.")
                }
                Spacer()
                if link == .offline {
                    Button("Reconnect", action: reconnect)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.text)
                        .padding(.horizontal, 14)
                        .frame(height: 32)
                        .glass(in: Capsule(), interactive: true)
                        .buttonStyle(.plain)
                        .transition(.opacity)
                }
            }
        }
        .padding(.horizontal, 20)   // the button lines up with the filters below
        .padding(.top, 2)
        .padding(.bottom, 8)
        .animation(.smooth(duration: 0.3), value: link)
        .background(alignment: .top) {
            // The backdrop itself, fading out just below the bar: invisible at rest, and
            // photos scrolling up dissolve into it instead of running under the name.
            BackdropFill()
                .mask(LinearGradient(stops: [.init(color: .black, location: 0),
                                             .init(color: .black, location: 0.74),
                                             .init(color: .clear, location: 1)],
                                     startPoint: .top, endPoint: .bottom))
                .padding(.bottom, -26)
                .ignoresSafeArea(edges: .top)
                .allowsHitTesting(false)
        }
    }
}

// MARK: - Library

private struct LibrarySection: View {
    @Binding var showingDateRange: Bool
    let zoom: Namespace.ID
    let open: (CameraItem) -> Void
    @Environment(CameraLibrary.self) private var library
    @Environment(ConnectionManager.self) private var connection

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            FilterBar(showingDateRange: $showingDateRange)
                .padding(.top, 4)
            VStack(alignment: .leading, spacing: 10) {
                Header()
                if let error {
                    Text(error)
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.alert.opacity(0.85))
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                } else if connection.isConnecting, let ask = Log.shared.cameraAsk {
                    Text(ask)
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.secondary)
                }
            }
            .padding(.horizontal, 20)
            PhotoGrid(zoom: zoom, open: open)
        }
    }

    /// Something real went wrong: reading the card, or the connection gave up (say, Bluetooth
    /// is off) while the photos are still up with Reconnect in the bar.
    private var error: String? {
        if case .failed(let why) = connection.phase, !connection.isConnecting { return why }
        return library.lastError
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
                Text(progress)
                    .lineLimit(1)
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
            return p.total > 0 ? "Reading \(p.done) of \(p.total)" : "Reading card"
        }
        if library.checkingRatings > 0 { return "Checking ratings" }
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
            // To only offers days from From on, but didn't follow From past it: Apply then saved
            // "Dec 20 – Dec 19", which matched nothing.
            .onChange(of: from) { _, from in if to < from { to = from } }
            .navigationTitle("Choose dates")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        library.filter.date = .range(from: min(from, to), to: max(from, to))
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
            let states = queue.cellStates
            LazyVGrid(columns: columns, spacing: 2) {
                ForEach(groups) { group in
                    Section {
                        ForEach(group.items) { item in
                            PhotoCell(item: item, state: states[item.object.stableKey])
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

    /// Asked here and not in the grid, so a tap redraws the cells and not the whole grid.
    private var selected: Bool { library.isSelected(item) }
    private func toggle() { library.toggleSelected(item) }

    var body: some View {
        let slot = library.thumbSlot(for: item)
        let selected = selected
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

    /// On this iPhone (at any size) and not part of the current run.
    private var onIPhone: TransferSize? { state == nil ? item.onIPhone : nil }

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
        if let onIPhone { OnIPhoneBadge(copy: onIPhone) }
    }

    @ViewBuilder private var mark: some View {
        switch state {
        case .done:
            badge("checkmark", fill: Theme.live)
                .transition(.scale.combined(with: .opacity))
        case .failed:
            // Picked for another go until you tap it: then a red ring, so the failure still shows.
            Button(action: toggle) {
                Group {
                    if selected { badge("exclamationmark", fill: Theme.alert) } else { SelectionCircle(selected: false, ring: Theme.alert) }
                }
                .padding(8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(-8)
            .sensoryFeedback(.selection, trigger: selected)
            .accessibilityLabel(selected ? "Failed, deselect" : "Failed, select")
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
        switch item.onIPhone {
        case .original: parts.append("already on this iPhone")
        case .smaller: parts.append("smaller copy already on this iPhone")
        case nil: break
        }
        if selected { parts.append("selected") }
        return parts.joined(separator: ", ")
    }
}

// MARK: - Dock

/// Floats centred just above the tab bar, and only when there's something to do: a compact
/// white "Transfer 3" once photos are picked, a progress capsule of the same size while they go.
struct TransferDock: View {
    @Environment(ConnectionManager.self) private var connection
    @Environment(CameraLibrary.self) private var library
    @Environment(TransferQueue.self) private var queue
    @Environment(\.openURL) private var openURL
    @Binding var dismissedRun: Int?
    @State private var confirmingResend = false

    var body: some View {
        let count = library.toTransfer.count
        let summary = queue.isRunning ? nil : queue.summary.flatMap { $0.run == dismissedRun ? nil : $0 }
        // A run the app was ended in the middle of, last time, from this camera.
        let unfinished = queue.isRunning || summary != nil ? nil : queue.unfinished.flatMap { $0.camera == connection.cameraName ? $0 : nil }
        VStack(spacing: 10) {
            if let summary {
                summaryCard(summary)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if let unfinished {
                CompletionCard(text: TransferQueue.unfinishedText(unfinished),
                               photos: Array(library.items.filter { unfinished.saved.contains($0.object.stableKey) }.prefix(3)),
                               action: "Carry On", perform: { withAnimation(.smooth) { queue.carryOn() } },
                               dismiss: { withAnimation(.smooth) { queue.closeUnfinished() } })
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if queue.isRunning {
                running
                    .transition(.scale(scale: 0.92).combined(with: .opacity))
            } else if count > 0 {
                HStack(spacing: 8) {
                    SizePicker()
                    transferButton(count)
                }
                .transition(.scale(scale: 0.92).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
        .animation(.smooth(duration: 0.35), value: queue.isRunning)
        .animation(.smooth(duration: 0.35), value: count > 0)
        .animation(.smooth(duration: 0.35), value: summary)
        .animation(.smooth(duration: 0.35), value: unfinished)
    }

    private func summaryCard(_ summary: TransferQueue.Summary) -> some View {
        // No access to Photos: the way out is in Settings, not in Photos.
        let settings = summary.outcome == .noPermission
        return CompletionCard(text: summary.text,
                              photos: Array(queue.entries.filter { $0.state == .done }.suffix(3).map(\.item)),
                              action: settings ? "Open Settings" : "Open Photos",
                              perform: {
                                  let target = settings ? UIApplication.openSettingsURLString : "photos-redirect://"
                                  if let url = URL(string: target) { openURL(url) }
                              },
                              dismiss: {
                                  withAnimation(.smooth) { dismissedRun = summary.run }
                                  queue.summaryClosed()
                              })
    }

    private func transferButton(_ count: Int) -> some View {
        Button {
            let picked = library.toTransfer
            if picked.contains(where: \.alreadyTransferred) { confirmingResend = true } else { queue.start(picked) }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "arrow.down")
                    .font(.system(size: 13, weight: .bold))
                Text("Transfer \(count)")
                    .contentTransition(.numericText(value: Double(count)))
            }
        }
        .buttonStyle(PillButtonStyle())
        .disabled(!connection.phase.isConnected)
        .animation(.snappy, value: count)
        .accessibilityLabel("Transfer \(count) to Photos")
        .confirmationDialog(resendTitle, isPresented: $confirmingResend, titleVisibility: .visible) {
            resendChoices
        } message: {
            Text("Sending a photo again adds a second copy to Photos.")
        }
    }

    /// Some of the picked photos are already on this iPhone (picked one by one, or Select all
    /// when every photo already was): say so before making duplicates in Photos.
    private var resendTitle: String {
        let picked = library.toTransfer
        let here = picked.filter(\.alreadyTransferred).count
        if here == picked.count { return here == 1 ? "This photo is already on this iPhone" : "These \(here) photos are already on this iPhone" }
        return "\(here) of these \(picked.count) photos are already on this iPhone"
    }

    @ViewBuilder private var resendChoices: some View {
        let picked = library.toTransfer
        let fresh = picked.filter { !$0.alreadyTransferred }
        if fresh.isEmpty {
            Button("Send Again") { queue.start(picked) }
        } else {
            Button(fresh.count == 1 ? "Send Only the New One" : "Send Only the \(fresh.count) New Ones") {
                // The ones left out leave the selection, so they don't come up again.
                library.deselect(picked.filter(\.alreadyTransferred))
                queue.start(fresh)
            }
            Button("Send All \(picked.count)") { queue.start(picked) }
        }
        Button("Cancel", role: .cancel) {}
    }

    private var running: some View {
        HStack(spacing: 8) {
            ProgressPill(progress: queue.overallProgress, title: runningTitle)
            Button { queue.cancel() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(Theme.text)
                    .frame(width: 44, height: 44)
                    .glass(in: Circle(), interactive: true)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop transfer")
        }
    }

    /// "3 of 12", or what's holding it up.
    private var runningTitle: String {
        if !connection.phase.isConnected { return "Reconnecting" }
        let total = queue.entries.count
        guard total > 0 else { return "Starting" }
        let reached = queue.entries.filter { $0.state != .waiting }.count
        return "\(max(reached, 1)) of \(total)"
    }
}

/// Glass capsule that fills with white as the transfer goes; the label inverts where the fill passes under it.
private struct ProgressPill: View {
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
        .frame(width: 196, height: 44)
        .clipShape(Capsule())
        .shadow(color: .black.opacity(0.45), radius: 16, y: 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Transferring, \(title)")
        .accessibilityValue("\(Int(progress * 100)) percent")
    }

    private var label: some View {
        HStack {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .lineLimit(1)
                .contentTransition(.numericText())
            Spacer(minLength: 8)
            Text("\(Int(progress * 100))%")
                .font(Theme.figure(12, weight: .semibold))
                .contentTransition(.numericText())
        }
        .padding(.horizontal, 18)
    }
}

/// The card above the dock: how a run went, or that the last one didn't finish. A few of the
/// photos saved, fanned out like a small stack of prints, the text, one action and a close button.
private struct CompletionCard: View {
    @Environment(CameraLibrary.self) private var library
    let text: String
    let photos: [CameraItem]
    let action: String
    let perform: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            if !photos.isEmpty {
                ZStack {
                    ForEach(Array(photos.enumerated()), id: \.element.id) { i, item in
                        // Watch the photo's slot, as a grid cell does, and ask for its picture:
                        // after a relaunch, or with the photos scrolled away, it isn't loaded yet
                        // and a plain lookup would leave an empty print here for good.
                        let slot = library.thumbSlot(for: item)
                        Group {
                            if let image = slot.image {
                                Image(uiImage: image).resizable().scaledToFill()
                            } else {
                                Theme.raised
                            }
                        }
                        .onAppear { library.wantThumbnail(for: item) }
                        .frame(width: 32, height: 32)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(.white.opacity(0.9), lineWidth: 1.25))
                        .rotationEffect(.degrees(Double(i - (photos.count - 1)) * 9 + 4), anchor: .bottom)
                        .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                    }
                }
                .frame(width: 42, height: 38)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(text)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.text)
                    .fixedSize(horizontal: false, vertical: true)
                Button(action, action: perform)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.secondary)
                    .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Theme.tertiary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .padding(.vertical, 10)
        .frame(maxWidth: 360)
        .glass(in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .shadow(color: .black.opacity(0.35), radius: 16, y: 6)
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
