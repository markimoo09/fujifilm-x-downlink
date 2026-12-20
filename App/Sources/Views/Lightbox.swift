import SwiftUI

/// Full-screen look at the matching photos before you send them. Swipe between them;
/// select one for the transfer from here as well as from the grid.
///
/// `items` are the photos showing when it opened, kept as they were: a transfer saving photos,
/// or the card being read again, can take the open photo out of the grid's list, and the
/// lightbox used to lose it, and with it its Close button (a black screen with no way out).
/// It closes by itself once none of them is on the card any more.
struct Lightbox: View {
    @Environment(CameraLibrary.self) private var library
    @Environment(\.dismiss) private var dismiss
    let items: [CameraItem]
    @State var selection: UInt32
    @State private var chromeHidden = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            TabView(selection: $selection) {
                ForEach(items) { item in
                    LightboxPage(item: item) {
                        withAnimation(.smooth(duration: 0.25)) { chromeHidden.toggle() }
                    }
                    .tag(item.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()

            if !chromeHidden {
                VStack {
                    topBar
                    Spacer()
                    if let current { InfoBar(item: current) }
                }
                .transition(.opacity)
            }
        }
        .statusBarHidden(chromeHidden)
        .onChange(of: allGone) { _, gone in if gone { dismiss() } }
    }

    /// The open photo as the library knows it now (its rating, whether it's on this iPhone).
    private var current: CameraItem? {
        guard let opened = items.first(where: { $0.id == selection }) else { return nil }
        return library.items.first { $0.object.stableKey == opened.object.stableKey } ?? opened
    }

    /// None of the photos is listed any more, and the card isn't being read: they've gone.
    private var allGone: Bool {
        guard !library.isScanning else { return false }
        let listed = Set(library.items.map(\.object.stableKey))
        return !items.contains { listed.contains($0.object.stableKey) }
    }

    private var topBar: some View {
        HStack {
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .glass(in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
            Spacer()
            if let index = items.firstIndex(where: { $0.id == selection }) {
                Text("\(index + 1) of \(items.count)")
                    .font(Theme.figure(13))
                    .foregroundStyle(Theme.secondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .glass(in: Capsule())
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
    }
}

private struct LightboxPage: View {
    @Environment(CameraLibrary.self) private var library
    let item: CameraItem
    let toggleChrome: () -> Void
    @State private var preview: UIImage?
    @State private var loading = false
    @State private var scale: CGFloat = 1

    var body: some View {
        ZStack {
            if let image = preview ?? library.cachedPreview(for: item) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(scale)
                    .gesture(MagnifyGesture()
                        .onChanged { scale = max(1, $0.magnification) }
                        .onEnded { _ in withAnimation(.smooth) { scale = 1 } })
                    .transition(.opacity)
            } else if let thumb = library.thumbnail(for: item) {
                Image(uiImage: thumb)
                    .resizable()
                    .scaledToFit()
                    .blur(radius: loading ? 6 : 0)
                    .overlay { if loading { ProgressView().tint(.white) } }
            } else {
                ProgressView().tint(.white)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture(perform: toggleChrome)
        .animation(.easeOut(duration: 0.3), value: preview != nil)
        .task(id: item.id) {
            guard preview == nil else { return }
            loading = true
            preview = await library.preview(for: item)
            loading = false
        }
    }
}

private struct InfoBar: View {
    @Environment(CameraLibrary.self) private var library
    let item: CameraItem

    var body: some View {
        let isSelected = library.isSelected(item)
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(item.object.filename)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Theme.text)
                    if let r = item.rating, r > 0 { Stars(rating: r, size: 10) }
                }
                Text(details)
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.secondary)
            }
            Spacer(minLength: 8)
            Button {
                library.toggleSelected(item)
            } label: {
                Label(isSelected ? "Selected" : "Select", systemImage: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(isSelected ? Color.black : Theme.secondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background {
                        if isSelected { Capsule().fill(Color.white) } else { Capsule().fill(Color.clear).glass(in: Capsule()) }
                    }
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .sensoryFeedback(.selection, trigger: isSelected)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .glass(in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .animation(.snappy(duration: 0.2), value: isSelected)
    }

    private var details: String {
        var parts: [String] = []
        if let date = item.object.captureDate {
            parts.append(date.formatted(.dateTime.day().month(.abbreviated).hour().minute()))
        }
        parts.append(ByteCountFormatter.string(fromByteCount: Int64(item.object.size), countStyle: .file))
        switch item.onIPhone {
        case .original: parts.append("on iPhone")
        case .smaller: parts.append("smaller copy on iPhone")
        case nil: break
        }
        return parts.joined(separator: ", ")
    }
}
