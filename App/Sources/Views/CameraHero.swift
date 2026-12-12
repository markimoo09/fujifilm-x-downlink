import SwiftUI

/// Top of the Transfer screen: the camera's name, set large, with one line of status
/// underneath and, only when needed, a panel telling you the one thing to do next.
struct CameraHeader: View {
    @Environment(ConnectionManager.self) private var connection
    @Environment(CameraLibrary.self) private var library

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(Theme.display(42))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                StatusLine()
            }
            NextStepPanel()
        }
        .animation(.snappy, value: connection.phase)
    }

    private var title: String {
        if connection.phase.isConnected { return connection.cameraName }
        return connection.savedCamera?.name ?? (connection.cameraName.isEmpty ? "Your camera" : connection.cameraName)
    }
}

/// "● Connected" style status with an inline action.
struct StatusLine: View {
    @Environment(ConnectionManager.self) private var connection
    @Environment(CameraLibrary.self) private var library

    var body: some View {
        HStack(spacing: 8) {
            StatusDot(phase: connection.phase)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(Theme.inkSoft)
                .lineLimit(2)
            Spacer(minLength: 8)
            action
        }
    }

    private var text: String {
        switch connection.phase {
        case .idle: return "Not connected"
        case .needsPairing: return "Not paired yet"
        case .pairing: return "Pairing over Bluetooth"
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
            InlineAction("Connect") { connection.connect() }
        case .failed:
            InlineAction("Try again") { connection.connect() }
        case .connected, .needsPairing, .pairing:
            EmptyView()
        default:
            InlineAction("Stop", tint: Theme.inkSoft) { connection.disconnect() }
        }
    }
}

struct InlineAction: View {
    let title: String
    var tint: Color = Theme.emulsion
    let action: () -> Void

    init(_ title: String, tint: Color = Theme.emulsion, action: @escaping () -> Void) {
        self.title = title
        self.tint = tint
        self.action = action
    }

    var body: some View {
        Button(title, action: action)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(tint)
            .buttonStyle(.plain)
            .contentShape(Rectangle())
    }
}

struct StatusDot: View {
    let phase: ConnectionManager.Phase
    @State private var pulse = false

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .opacity(isWorking && pulse ? 0.25 : 1)
            .animation(isWorking ? .easeInOut(duration: 0.8).repeatForever() : .default, value: pulse)
            .onAppear { pulse = true }
            .accessibilityHidden(true)
    }

    private var isWorking: Bool {
        switch phase {
        case .pairing, .wakingCamera, .connecting, .reconnecting, .joinWiFi: return true
        default: return false
        }
    }

    private var color: Color {
        switch phase {
        case .connected: return Theme.emulsion
        case .failed: return Theme.alert
        case .idle, .needsPairing: return Theme.hairline
        default: return Theme.edgePrint
        }
    }
}

/// Shown only when you have to do something: pair, or join the camera's Wi-Fi.
struct NextStepPanel: View {
    @Environment(ConnectionManager.self) private var connection
    @State private var copied = false

    var body: some View {
        switch connection.phase {
        case .needsPairing, .pairing:
            Panel {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Pair once over Bluetooth")
                        .font(.headline)
                    // A real sequence, so it's numbered.
                    StepList(steps: [
                        "Turn on the camera.",
                        "Open Network/USB Setting → Bluetooth/Smartphone Setting → Pairing Registration.",
                        "Tap Pair below, then accept the prompt on this iPhone.",
                    ])
                    if connection.phase == .pairing {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Looking for the camera").font(.subheadline).foregroundStyle(Theme.inkSoft)
                        }
                    } else {
                        Button { connection.pair() } label: {
                            Text("Pair").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(FilledButtonStyle())
                    }
                }
            }
        case .joinWiFi(let ssid, let password):
            Panel {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Join the camera's Wi-Fi")
                        .font(.headline)
                    Text("In Settings → Wi-Fi, choose this network. Your iPhone remembers it, so this only happens once.")
                        .font(.subheadline)
                        .foregroundStyle(Theme.inkSoft)
                        .fixedSize(horizontal: false, vertical: true)
                    VStack(spacing: 0) {
                        CredentialRow(label: "Network", value: ssid)
                        if let password {
                            Divider().overlay(Theme.hairline)
                            CredentialRow(label: "Password", value: password) {
                                Button(copied ? "Copied" : "Copy") {
                                    UIPasteboard.general.string = password
                                    copied = true
                                }
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Theme.emulsion)
                            }
                        }
                    }
                    .background(Theme.paper, in: RoundedRectangle(cornerRadius: 12))
                    Text("Darkslide connects as soon as you're back.")
                        .font(.footnote)
                        .foregroundStyle(Theme.inkSoft)
                }
            }
        default:
            EmptyView()
        }
    }
}

struct Panel<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        content
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.sheet, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 0.5))
            .transition(.opacity.combined(with: .move(edge: .top)))
    }
}

struct StepList: View {
    let steps: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(steps.enumerated()), id: \.offset) { i, step in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("\(i + 1)")
                        .font(Theme.display(17))
                        .foregroundStyle(Theme.emulsion)
                        .frame(width: 14, alignment: .leading)
                    Text(step)
                        .font(.subheadline)
                        .foregroundStyle(Theme.ink)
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
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.caption).foregroundStyle(Theme.inkSoft)
                Text(value).font(.body.weight(.medium)).foregroundStyle(Theme.ink).textSelection(.enabled)
            }
            Spacer()
            trailing
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

/// Deep green, full-width, continuous corners.
struct FilledButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(isEnabled ? Color.white : Theme.inkSoft)
            .padding(.vertical, 16)
            .padding(.horizontal, 20)
            .background(isEnabled ? Theme.emulsion : Theme.hairline, in: Capsule())
            .opacity(configuration.isPressed ? 0.85 : 1)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.snappy(duration: 0.15), value: configuration.isPressed)
    }
}
