import SwiftUI

/// Full-screen look at the matching photos before you send them. Swipe between them;
/// leave one out of the transfer from here as well as from the grid.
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

            if !chromeHidden, let current {
                VStack {
                    topBar
                    Spacer()
                    InfoBar(item: current)
                }
                .transition(.opacity)
            }
        }
        .statusBarHidden(chromeHidden)
    }

    private var current: CameraItem? { items.first { $0.id == selection } }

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
        let excluded = library.isExcluded(item)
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
            if item.alreadyTransferred {
                Label("On iPhone", systemImage: "checkmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.secondary)
            } else {
                Button {
                    library.toggleExcluded(item)
                } label: {
                    Label(excluded ? "Left out" : "Included", systemImage: excluded ? "circle" : "checkmark.circle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(excluded ? Theme.secondary : Color.black)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background {
                            if excluded { Capsule().fill(Color.clear).glass(in: Capsule()) } else { Capsule().fill(Color.white) }
                        }
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.plain)
                .sensoryFeedback(.selection, trigger: excluded)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .glass(in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .animation(.snappy(duration: 0.2), value: excluded)
    }

    private var details: String {
        var parts: [String] = []
        if let date = item.object.captureDate {
            parts.append(date.formatted(.dateTime.day().month(.abbreviated).hour().minute()))
        }
        parts.append(ByteCountFormatter.string(fromByteCount: Int64(item.object.size), countStyle: .file))
        return parts.joined(separator: ", ")
    }
}
