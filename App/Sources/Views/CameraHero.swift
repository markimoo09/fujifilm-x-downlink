import SafariServices
import SwiftUI

/// The camera on a stage, with its name and the one thing to do next. Shown while there are no
/// photos on screen: before connecting, while connecting, and when something needs you.
/// Disconnected it sits dim and desaturated; while it connects it pulses with light.
struct CameraHero: View {
    @Environment(ConnectionManager.self) private var connection
    @AppStorage("downlink.preferredModel") private var preferredModel = "x-m5"

    var body: some View {
        VStack(spacing: 0) {
            if choosingModel {
                CameraPicker(selection: $preferredModel)
            } else {
                // Smaller while the Wi-Fi steps are showing, so they fit on screen.
                CameraPortrait(name: title, lit: connection.phase.isConnected, working: connecting,
                               width: isJoiningWiFi ? 200 : 290)
            }
            Text(title)
                .font(Theme.model(34))
                .foregroundStyle(Theme.text)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .contentTransition(.opacity)
                .padding(.top, 2)
            if showsControls {
                ConnectControls(connecting: connecting)
                    .frame(minHeight: 60, alignment: .top)   // Connect and the loader take the same room
                    .padding(.top, 20)
            }
            NextStepCard()
                .padding(.top, 24)
        }
        .frame(maxWidth: .infinity)
        .animation(.smooth(duration: 0.5), value: connection.phase)
        .animation(.smooth(duration: 0.4), value: connecting)
    }

    private var connecting: Bool { connection.isConnecting }

    /// Pairing has its own card; everything else gets Connect, the loader, or the error.
    private var showsControls: Bool { connecting || !connection.phase.needsPairing }

    /// Before the first pairing we don't know the model yet, so let the user pick it.
    private var choosingModel: Bool {
        connection.savedCamera == nil && connection.cameraName.isEmpty && !connection.phase.isConnected
            && !connecting && CameraCatalogue.all.contains { $0.image != nil }
    }

    private var title: String { connection.modelName(preferred: preferredModel) }
    private var isJoiningWiFi: Bool { if case .joinWiFi = connection.phase { return true } else { return false } }
}

extension ConnectionManager {
    /// The model to show: the connected camera, else the paired one, else the one picked before pairing.
    func modelName(preferred: String) -> String {
        func tidy(_ name: String) -> String { CameraCatalogue.model(for: name)?.name ?? name }
        if phase.isConnected, !cameraName.isEmpty { return tidy(cameraName) }
        if let saved = savedCamera?.name { return tidy(saved) }
        if !cameraName.isEmpty { return tidy(cameraName) }
        return CameraCatalogue.all.first { $0.id == preferred }?.name ?? "Your camera"
    }
}

extension Log {
    /// Set while the camera holds the connection until someone presses OK on it; nil otherwise.
    var cameraAsk: String? {
        latestStatus.hasPrefix("Press OK") ? "Press OK on the camera to allow access" : nil
    }
}

extension ConnectionManager.Phase {
    var isWorking: Bool {
        switch self {
        case .pairing, .wakingCamera, .connecting, .reconnecting, .joinWiFi: return true
        default: return false
        }
    }

    /// Pairing, or pairing again: the camera stage has to show, whatever is on the card.
    var needsPairing: Bool { self == .needsPairing || self == .pairing }
}

/// Under the camera's name: Connect, the loader while it connects, or what went wrong.
private struct ConnectControls: View {
    @Environment(ConnectionManager.self) private var connection
    let connecting: Bool

    var body: some View {
        Group {
            if connecting {
                let ask = Log.shared.cameraAsk
                VStack(spacing: 16) {
                    SweepLoader()
                        .frame(width: 128)
                        .accessibilityLabel(status)
                    // The camera waiting on you comes first. Otherwise one quiet line on what it's
                    // doing, and after a failed try, why, fainter beneath it.
                    if let ask {
                        Text(ask)
                            .font(.system(size: 14))
                            .foregroundStyle(Theme.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 40)
                            .transition(.opacity)
                    } else if showsProgress, let line = connection.status {
                        VStack(spacing: 5) {
                            Text(line)
                                .font(.system(size: 14))
                                .foregroundStyle(Theme.secondary)
                            if let why = connection.lastTry {
                                Text(why)
                                    .font(.system(size: 13))
                                    .foregroundStyle(Theme.tertiary)
                                    .transition(.opacity)
                            }
                        }
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 40)
                        .contentTransition(.opacity)
                        .transition(.opacity)
                    }
                    Button("Cancel") { connection.cancelConnecting() }
                        .buttonStyle(QuietButtonStyle())
                }
                .animation(.smooth(duration: 0.4), value: ask)
                .animation(.smooth(duration: 0.3), value: connection.status)
                .animation(.smooth(duration: 0.3), value: connection.lastTry)
                .transition(.opacity)
            } else {
                switch connection.phase {
                case .idle:
                    Button("Connect") { connection.connect() }
                        .buttonStyle(GlassPillStyle())
                        .transition(.opacity)
                case .failed(let why):
                    VStack(spacing: 16) {
                        Text(why)
                            .font(.system(size: 14))
                            .foregroundStyle(Theme.secondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(4)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 40)
                        Button("Try again") { connection.connect() }
                            .buttonStyle(GlassPillStyle())
                        // Not found over Bluetooth: it may have been paired with another phone since.
                        if connection.offersPairing {
                            Button("Pair again") { connection.pairAgain() }
                                .buttonStyle(QuietButtonStyle())
                        }
                    }
                    .transition(.opacity)
                default:
                    EmptyView()
                }
            }
        }
    }

    /// The Wi-Fi card says what's going on while it's up; the line would only repeat it.
    private var showsProgress: Bool {
        if case .joinWiFi = connection.phase { return false }
        return true
    }

    /// What the loader says to VoiceOver.
    private var status: String {
        if let line = connection.status { return line }
        switch connection.phase {
        case .wakingCamera: return "Waking the camera's Wi-Fi"
        case .joinWiFi: return "Waiting for the camera's Wi-Fi"
        case .reconnecting: return "Reconnecting"
        default: return "Connecting"
        }
    }
}

// MARK: - Loader

/// The connecting loader: a hairline track with a fine point of light sweeping along it.
/// The light stretches as it speeds up through the middle and fades at both ends, then rests a beat.
/// With Reduce Motion it stays put and slowly brightens and dims instead.
struct SweepLoader: View {
    /// Brightness of the hairline and the light, for smaller placements.
    var intensity: Double = 1
    @State private var start = Date()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let period = 1.4

    var body: some View {
        TimelineView(.animation) { context in
            let t = context.date.timeIntervalSince(start)
            Canvas { ctx, size in draw(in: &ctx, size: size, t: t) }
        }
        .frame(height: 10)
        // Both ends dissolve, so the light arrives out of nothing and leaves into nothing.
        .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.24),
                                     .init(color: .black, location: 0.76), .init(color: .clear, location: 1)],
                             startPoint: .leading, endPoint: .trailing))
        .onAppear { start = Date() }
        .accessibilityElement()
        .accessibilityAddTraits(.updatesFrequently)
    }

    private func draw(in ctx: inout GraphicsContext, size: CGSize, t: Double) {
        let w = size.width, mid = size.height / 2, line: CGFloat = 1.5

        // Track: a faint hairline (the mask fades its ends).
        let track = Path(roundedRect: CGRect(x: 0, y: mid - line / 2, width: w, height: line), cornerRadius: line / 2)
        ctx.fill(track, with: .color(.white.opacity(0.14 * intensity)))

        let head: CGFloat, length: CGFloat, alpha: Double
        if reduceMotion {
            head = w * 0.7
            length = w * 0.4
            alpha = 0.3 + 0.7 * (0.5 - 0.5 * cos(2 * .pi * t / 2.4))
        } else {
            let u = (t / Self.period).truncatingRemainder(dividingBy: 1)
            let active = 0.8
            guard u < active else { return }   // the rest between sweeps
            let x = u / active
            let eased = 0.5 - 0.5 * cos(.pi * x)        // ease in, ease out
            let speed = sin(.pi * x)                     // fastest in the middle
            length = w * (0.14 + 0.30 * speed)
            head = eased * (w + length * 0.5)
            alpha = 1
        }

        // The light: a tail that brightens to a white head, over a soft glow.
        let rect = CGRect(x: head - length, y: mid - line / 2, width: length, height: line)
        var glow = ctx
        glow.addFilter(.blur(radius: 3.5))
        glow.opacity = alpha * 0.9 * intensity
        glow.fill(Path(ellipseIn: CGRect(x: head - length * 0.55, y: mid - 2.5, width: length * 0.6, height: 5)),
                  with: .color(.white))
        ctx.opacity = alpha * intensity
        ctx.fill(Path(roundedRect: rect, cornerRadius: line / 2), with: .linearGradient(
            Gradient(colors: [.white.opacity(0), .white.opacity(0.75), .white]),
            startPoint: CGPoint(x: rect.minX, y: mid), endPoint: CGPoint(x: rect.maxX, y: mid)))
    }
}

/// The camera's pulse while it connects: a quick swell of light, a slow settle, then rest.
enum CameraPulse {
    static let period = SweepLoader.period * 2

    /// 0…1 at `t` seconds since connecting started.
    static func swell(_ t: Double, reduceMotion: Bool) -> Double {
        if reduceMotion { return 0.5 - 0.5 * cos(2 * .pi * max(t, 0) / period) }
        let t = t - 0.35            // let the loader show first
        guard t > 0 else { return 0 }
        let u = (t / period).truncatingRemainder(dividingBy: 1)
        if u < 0.2 { let x = u / 0.2; return 1 - pow(1 - x, 3) }
        if u < 0.78 { let x = (u - 0.2) / 0.58; return 0.5 + 0.5 * cos(.pi * x) }
        return 0
    }

    /// 0…1 while the ring of light spreads across the floor, nil between pulses.
    static func ripple(_ t: Double, reduceMotion: Bool) -> Double? {
        let t = t - 0.35
        guard !reduceMotion, t > 0 else { return nil }
        let u = (t / period).truncatingRemainder(dividingBy: 1)
        return u < 0.7 ? u / 0.7 : nil
    }
}

struct Spotlight: View {
    let width: CGFloat
    var lit = true
    /// Extra light during a pulse, 0…1.
    var boost: Double = 0

    var body: some View {
        Circle()
            .fill(Color.white.opacity((lit ? 0.11 : 0.05) + 0.05 * boost))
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
/// While `working`, it pulses every few seconds: light swells from behind the body, a ring
/// spreads across the floor, and the camera lifts and warms for a moment before settling.
struct CameraPortrait: View {
    let name: String
    var lit: Bool
    var working = false
    var width: CGFloat = 290
    var showsReflection = true
    var showsSpotlight = true

    @State private var since = Date()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let image = CameraCatalogue.image(for: name)
        let height = image.map { width * $0.size.height / max($0.size.width, 1) } ?? width * 0.62

        TimelineView(.animation(paused: !working)) { context in
            let t = context.date.timeIntervalSince(since)
            let swell = working ? CameraPulse.swell(t, reduceMotion: reduceMotion) : 0
            let ripple = working ? CameraPulse.ripple(t, reduceMotion: reduceMotion) : nil
            portrait(image, height: height, swell: swell, ripple: ripple)
        }
        .frame(width: width * 1.2)
        .animation(.easeInOut(duration: 1.4), value: lit)
        .animation(.easeOut(duration: 0.6), value: working)
        .onAppear { since = Date() }
        .onChange(of: working) { _, now in if now { since = Date() } }
        .accessibilityHidden(true)
    }

    private func portrait(_ image: UIImage?, height: CGFloat, swell: Double, ripple: Double?) -> some View {
        VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                if working { PulseLight(width: width, height: height, swell: swell, ripple: ripple) }
                // Contact shadow
                Ellipse()
                    .fill(Color.black.opacity(0.85))
                    .frame(width: width * 0.8, height: 14)
                    .blur(radius: 10)
                    .offset(y: 6)
                shot(image, height: height)
                    .scaleEffect(reduceMotion ? 1 : 1 + 0.02 * swell, anchor: .bottom)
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
            if showsSpotlight { Spotlight(width: width, lit: lit, boost: swell).offset(y: -height * 0.05) }
        }
        .saturation(lit ? 1 : 0.3 * swell)
        .brightness(lit ? 0 : -0.18 + 0.1 * swell)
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

/// The light of one pulse: a bloom behind the camera and a ring spreading across the floor,
/// passing behind the body so the camera stands in it.
private struct PulseLight: View {
    let width: CGFloat
    let height: CGFloat
    let swell: Double
    let ripple: Double?

    var body: some View {
        ZStack(alignment: .bottom) {
            Ellipse()
                .fill(RadialGradient(colors: [.white.opacity(0.55), .white.opacity(0)],
                                     center: .center, startRadius: 0, endRadius: width * 0.5))
                .frame(width: width * 1.05, height: height * 1.15)
                .scaleEffect(0.86 + 0.18 * swell)
                .blur(radius: 18)
                .opacity(0.5 * swell)
                .offset(y: -height * 0.12)
            if let r = ripple {
                let eased = 1 - pow(1 - r, 2.2)
                let ringWidth = width * (0.62 + 0.5 * eased)
                // Fades in as it leaves the body and out as it spreads, softening as it goes.
                Ellipse()
                    .strokeBorder(Color.white.opacity(0.36 * min(1, r / 0.18) * pow(1 - r, 1.5)), lineWidth: 1)
                    .frame(width: ringWidth, height: ringWidth * 0.15)
                    .blur(radius: 1 + 1.6 * r)
                    .offset(y: ringWidth * 0.075 - 4)
            }
        }
        .frame(width: width, height: height, alignment: .bottom)
        .allowsHitTesting(false)
    }
}

/// A small dot for the connection state, used where there's room for nothing more.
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
                        VStack(spacing: 12) {
                            SweepLoader()
                                .frame(width: 112)
                                .accessibilityLabel("Pairing")
                            Text(connection.pairingStep ?? "Searching nearby")
                                .font(.system(size: 15))
                                .foregroundStyle(Theme.secondary)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                            Button("Cancel") { connection.cancelPairing() }
                                .buttonStyle(QuietButtonStyle())
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 12)
                    } else {
                        VStack(spacing: 6) {
                            Button("Pair") { connection.pair() }
                                .buttonStyle(PrimaryButtonStyle())
                            // Came here from "Pair again": the paired camera is still there to go back to.
                            if connection.savedCamera != nil {
                                Button("Cancel") { connection.cancelPairing() }
                                    .buttonStyle(QuietButtonStyle())
                            }
                        }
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
                    Text("Your iPhone remembers it after this. Downlink connects as soon as you come back.")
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
