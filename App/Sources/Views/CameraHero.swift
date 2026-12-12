import SafariServices
import SwiftUI

/// The camera, photographed and lit, with its name and connection state underneath.
/// Disconnected it sits dim and desaturated; when the connection comes up it develops into colour.
struct CameraHero: View {
    @Environment(ConnectionManager.self) private var connection
    @AppStorage("darkslide.preferredModel") private var preferredModel = "x-m5"
    var compact = false

    var body: some View {
        Group {
            if compact { row } else { stage }
        }
        .animation(.smooth(duration: 0.5), value: connection.phase)
    }

    /// Connected: one compact row, so the photos get the screen.
    private var row: some View {
        HStack(spacing: 16) {
            CameraPortrait(name: title, lit: connection.phase.isConnected, working: isWorking, width: 104, showsReflection: false)
                .frame(width: 112, height: 72)
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(Theme.model(24))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                StatusLine(compact: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
    }

    /// Not connected: the camera on a stage, with what to do next.
    private var stage: some View {
        VStack(spacing: 0) {
            if choosingModel {
                CameraPicker(selection: $preferredModel)
            } else {
                // Smaller while the Wi-Fi steps are showing, so they fit on screen.
                CameraPortrait(name: title, lit: connection.phase.isConnected, working: isWorking, width: isJoiningWiFi ? 200 : 290)
            }
            VStack(spacing: 10) {
                Text(title)
                    .font(Theme.model(34))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .contentTransition(.opacity)
                StatusLine()
            }
            .padding(.top, 2)
            NextStepCard()
                .padding(.top, 24)
        }
        .frame(maxWidth: .infinity)
    }

    /// Before the first pairing we don't know the model yet, so let the user pick it.
    private var choosingModel: Bool {
        connection.savedCamera == nil && connection.cameraName.isEmpty && !connection.phase.isConnected
            && !isJoiningWiFi && CameraCatalogue.all.contains { $0.image != nil }
    }

    private var title: String {
        if connection.phase.isConnected, !connection.cameraName.isEmpty { return connection.cameraName }
        if let saved = connection.savedCamera?.name { return CameraCatalogue.model(for: saved)?.name ?? saved }
        if !connection.cameraName.isEmpty { return connection.cameraName }
        return CameraCatalogue.all.first { $0.id == preferredModel }?.name ?? "Your camera"
    }

    private var isWorking: Bool { connection.phase.isWorking }
    private var isJoiningWiFi: Bool { if case .joinWiFi = connection.phase { return true } else { return false } }
}

extension ConnectionManager.Phase {
    var isWorking: Bool {
        switch self {
        case .pairing, .wakingCamera, .connecting, .reconnecting, .joinWiFi: return true
        default: return false
        }
    }
}

struct Spotlight: View {
    let width: CGFloat
    var lit = true

    var body: some View {
        Circle()
            .fill(Color.white.opacity(lit ? 0.11 : 0.05))
            .frame(width: width * 1.15, height: width * 1.15)
            .blur(radius: width * 0.22)
            .allowsHitTesting(false)
    }
}

/// Swipe through the catalogue to choose your camera before pairing.
struct CameraPicker: View {
    @Binding var selection: String
    private let models = CameraCatalogue.all.filter { $0.image != nil }

    var body: some View {
        VStack(spacing: 4) {
            TabView(selection: $selection) {
                ForEach(models) { model in
                    CameraPortrait(name: model.name, lit: true, width: 270, showsSpotlight: false)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        .tag(model.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .frame(height: 300)
            .background { Spotlight(width: 270).offset(y: -20) }
            .sensoryFeedback(.selection, trigger: selection)
            HStack(spacing: 6) {
                Image(systemName: "chevron.left")
                Text("Swipe to choose your camera")
                Image(systemName: "chevron.right")
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Theme.tertiary)
            .padding(.bottom, 10)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Camera model")
    }
}

/// Product shot on a stage: soft spotlight, contact shadow and a faint floor reflection.
struct CameraPortrait: View {
    let name: String
    var lit: Bool
    var working = false
    var width: CGFloat = 290
    var showsReflection = true
    var showsSpotlight = true

    @State private var breathe = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let image = CameraCatalogue.image(for: name)
        let height = image.map { width * $0.size.height / max($0.size.width, 1) } ?? width * 0.62

        VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                // Contact shadow
                Ellipse()
                    .fill(Color.black.opacity(0.85))
                    .frame(width: width * 0.8, height: 14)
                    .blur(radius: 10)
                    .offset(y: 6)
                shot(image, height: height)
            }
            if showsReflection, image != nil {
                shot(image, height: height)
                    .scaleEffect(x: 1, y: -1)
                    .mask(LinearGradient(colors: [Color.white.opacity(0.16), .clear],
                                         startPoint: .top, endPoint: .init(x: 0.5, y: 0.25)))
                    .frame(height: height * 0.22, alignment: .top)
                    .clipped()
                    .padding(.top, 2)
            }
        }
        .background {
            // Spotlight: a soft pool of light that doesn't take up layout space.
            if showsSpotlight { Spotlight(width: width, lit: lit).offset(y: -height * 0.05) }
        }
        .frame(width: width * 1.2)
        .saturation(lit ? 1 : 0)
        .brightness(lit ? 0 : -0.18)
        .opacity(working && breathe ? 0.6 : 1)
        .animation(.easeInOut(duration: 1.4), value: lit)
        .animation(working && !reduceMotion ? .easeInOut(duration: 1.1).repeatForever() : .easeOut(duration: 0.3), value: breathe)
        .onAppear { breathe = working }
        .onChange(of: working) { _, now in breathe = now }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func shot(_ image: UIImage?, height: CGFloat) -> some View {
        if let image {
            Image(uiImage: image)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: width, height: height)
        } else {
            Image(systemName: "camera.fill")
                .font(.system(size: width * 0.34, weight: .thin))
                .foregroundStyle(Color.white.opacity(0.16))
                .frame(width: width, height: height)
        }
    }
}

/// "● Connected, 11 photos on the card", with the one action that makes sense right now.
struct StatusLine: View {
    @Environment(ConnectionManager.self) private var connection
    @Environment(CameraLibrary.self) private var library
    var compact = false

    var body: some View {
        if compact {
            HStack(spacing: 6) {
                StatusDot(phase: connection.phase)
                    .padding(.leading, -3)
                Text(text)
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.secondary)
                    .lineLimit(1)
                    .contentTransition(.opacity)
            }
        } else {
            full
        }
    }

    private var full: some View {
        VStack(spacing: 14) {
            HStack(spacing: 8) {
                StatusDot(phase: connection.phase)
                Text(text)
                    .font(.system(size: 15))
                    .foregroundStyle(Theme.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .contentTransition(.opacity)
            }
            .padding(.horizontal, 24)
            action
        }
    }

    private var text: String {
        switch connection.phase {
        case .idle: return "Not connected"
        case .needsPairing: return "Not paired yet"
        case .pairing: return connection.pairingStep ?? "Looking for your camera"
        case .wakingCamera: return "Waking the camera's Wi-Fi"
        case .joinWiFi: return "Waiting for the camera's Wi-Fi"
        case .connecting:
            let s = Log.shared.latestStatus
            return s.isEmpty ? "Connecting" : s
        case .connected:
            let n = library.totalOnCard
            return n > 0 ? "Connected, \(n) files on the card" : "Connected"
        case .reconnecting(let attempt, _): return attempt > 1 ? "Reconnecting, attempt \(attempt)" : "Reconnecting"
        case .failed(let why): return why
        }
    }

    @ViewBuilder private var action: some View {
        switch connection.phase {
        case .idle:
            Button("Connect") { connection.connect() }.buttonStyle(GlassPillStyle())
        case .failed:
            Button("Try again") { connection.connect() }.buttonStyle(GlassPillStyle())
        case .wakingCamera, .connecting, .reconnecting, .joinWiFi:
            Button("Stop") { connection.disconnect() }
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Theme.tertiary)
                .buttonStyle(.plain)
        default:
            EmptyView()
        }
    }
}

struct StatusDot: View {
    let phase: ConnectionManager.Phase
    @State private var pulse = false

    var body: some View {
        ZStack {
            if phase.isConnected {
                Circle().fill(color.opacity(0.35)).frame(width: 14, height: 14).blur(radius: 3)
            }
            Circle().fill(color).frame(width: 7, height: 7)
        }
        .frame(width: 14, height: 14)
        .opacity(phase.isWorking && pulse ? 0.3 : 1)
        .animation(phase.isWorking ? .easeInOut(duration: 0.8).repeatForever() : .default, value: pulse)
        .onAppear { pulse = true }
        .accessibilityHidden(true)
    }

    private var color: Color {
        switch phase {
        case .connected: return Theme.live
        case .failed: return Theme.alert
        case .idle, .needsPairing: return Theme.tertiary
        default: return Theme.working
        }
    }
}

/// Shown only when you have to do something: pair, or join the camera's Wi-Fi.
struct NextStepCard: View {
    @Environment(ConnectionManager.self) private var connection
    @State private var copied: String?
    @State private var profileURL: IdentifiedURL?
    @State private var profileServer: LocalFileServer?
    @State private var profileOffered = false
    @State private var profileError: String?

    private func offerProfile(ssid: String, password: String?) {
        let name = connection.savedCamera?.name ?? "Camera"
        let body = WiFiProfile.mobileconfig(ssid: ssid, password: password, cameraName: name)
        Task {
            do {
                profileServer?.stop()
                let server = try LocalFileServer(body: body, contentType: "application/x-apple-aspen-config", path: "camera-wifi.mobileconfig")
                let url = try await server.start()
                profileServer = server
                profileURL = IdentifiedURL(url: url)
                profileOffered = true
                profileError = nil
            } catch {
                profileError = "Couldn't prepare the Wi-Fi settings: \(error.localizedDescription)"
            }
        }
    }

    private func copyButton(_ value: String) -> some View {
        Button(copied == value ? "Copied" : "Copy") {
            UIPasteboard.general.string = value
            withAnimation { copied = value }
        }
        .buttonStyle(GlassPillStyle())
    }

    var body: some View {
        switch connection.phase {
        case .needsPairing, .pairing:
            GlassCard {
                VStack(alignment: .leading, spacing: 18) {
                    Text("Pair with your camera")
                        .font(.system(size: 20, weight: .semibold))
                    if let note = connection.repairNote {
                        Text(note + " First open iPhone Settings → Bluetooth, tap ⓘ next to the camera and choose Forget This Device.")
                            .font(.system(size: 14))
                            .foregroundStyle(Theme.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    StepList(steps: [
                        "Turn the camera on.",
                        "Open Network/USB Setting, then Bluetooth/Smartphone Setting, then Pairing Registration.",
                        "Tap Pair. When a code shows on both, tap Pair on this iPhone and press OK on the camera within 30 seconds.",
                    ])
                    if connection.phase == .pairing {
                        HStack(spacing: 10) {
                            ProgressView().tint(.white)
                            Text(connection.pairingStep ?? "Searching nearby").font(.system(size: 15)).foregroundStyle(Theme.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                    } else {
                        Button("Pair") { connection.pair() }
                            .buttonStyle(PrimaryButtonStyle())
                    }
                }
            }
        case .joinWiFi(let ssid, let password):
            GlassCard {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Join the camera's Wi-Fi")
                        .font(.system(size: 20, weight: .semibold))
                    Button(profileOffered ? "Download Wi-Fi settings again" : "Set up automatically") {
                        offerProfile(ssid: ssid, password: password)
                    }
                    .buttonStyle(PrimaryButtonStyle())
                    if profileOffered {
                        StepList(steps: [
                            "Tap Allow to download the settings, then Close.",
                            "Open the Settings app and tap Profile Downloaded at the top.",
                            "Tap Install. Your iPhone joins the camera's Wi-Fi, then come back here.",
                        ])
                    }
                    if let profileError {
                        Text(profileError).font(.system(size: 13)).foregroundStyle(Theme.alert)
                    }
                    Text("Or join it yourself")
                        .font(.system(size: 15, weight: .semibold))
                        .padding(.top, 6)
                    if password != nil {
                        // With a password the camera hides its network, so it never shows
                        // up in the Wi-Fi list (libfuji treats it the same way).
                        Text("The network is hidden, so it won't appear in the Wi-Fi list.")
                            .font(.system(size: 15))
                            .foregroundStyle(Theme.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        StepList(steps: [
                            "Open Settings → Wi-Fi and tap Other… below the list.",
                            "Enter the network name, set Security to WPA2/WPA3, and paste the password.",
                        ])
                    } else {
                        StepList(steps: ["Open Settings → Wi-Fi and choose this network."])
                    }
                    VStack(spacing: 0) {
                        CredentialRow(label: "Network", value: ssid) { copyButton(ssid) }
                        if let password {
                            Rectangle().fill(Theme.hairline).frame(height: 0.5).padding(.leading, 16)
                            CredentialRow(label: "Password", value: password) { copyButton(password) }
                        }
                    }
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    Text("Your iPhone remembers it after this. Darkslide connects as soon as you come back.")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.tertiary)
                }
            }
            .sheet(item: $profileURL, onDismiss: { profileServer?.stop(); profileServer = nil }) { item in
                SafariView(url: item.url).ignoresSafeArea()
            }
        default:
            EmptyView()
        }
    }
}

struct GlassCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        content
            .foregroundStyle(Theme.text)
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glass(in: RoundedRectangle(cornerRadius: 28, style: .continuous))
            .padding(.horizontal, 16)
            .transition(.opacity.combined(with: .scale(scale: 0.97)))
    }
}

struct StepList: View {
    let steps: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(steps.enumerated()), id: \.offset) { i, step in
                HStack(alignment: .firstTextBaseline, spacing: 14) {
                    Text("\(i + 1)")
                        .font(Theme.figure(13, weight: .semibold))
                        .foregroundStyle(Color.black)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.white.opacity(0.9)))
                        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
                    Text(step)
                        .font(.system(size: 15))
                        .foregroundStyle(Theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

struct CredentialRow<Trailing: View>: View {
    let label: String
    let value: String
    @ViewBuilder var trailing: Trailing

    init(label: String, value: String, @ViewBuilder trailing: () -> Trailing = { EmptyView() }) {
        self.label = label
        self.value = value
        self.trailing = trailing()
    }

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(label).font(.system(size: 12)).foregroundStyle(Theme.tertiary)
                Text(value).font(.system(size: 17, weight: .medium)).foregroundStyle(Theme.text).textSelection(.enabled)
            }
            Spacer()
            trailing
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

struct IdentifiedURL: Identifiable {
    let id = UUID()
    let url: URL
}

/// Safari inside the app, so the little profile server stays alive while it downloads.
struct SafariView: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController { SFSafariViewController(url: url) }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}
