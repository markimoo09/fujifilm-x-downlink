import SwiftUI

/// The strip at the top of the Transfer and Remote screens: where the connection stands
/// and the one thing you might need to do about it.
struct ConnectionCard: View {
    @Environment(ConnectionManager.self) private var connection
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                indicator
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    if let detail { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
                }
                Spacer()
                action
            }
            extra
        }
        .padding(14)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .animation(.default, value: connection.phase)
    }

    @ViewBuilder private var indicator: some View {
        switch connection.phase {
        case .connected:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.title2)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.title2)
        case .idle, .needsPairing:
            Image(systemName: "camera").foregroundStyle(.secondary).font(.title2)
        case .joinWiFi:
            Image(systemName: "wifi").foregroundStyle(.orange).font(.title2)
        default:
            ProgressView()
        }
    }

    private var title: String {
        switch connection.phase {
        case .idle: return "Not connected"
        case .needsPairing: return "Pair your camera"
        case .pairing: return "Pairing…"
        case .wakingCamera: return "Waking the camera…"
        case .joinWiFi: return "Join the camera's Wi-Fi"
        case .connecting: return "Connecting…"
        case .connected: return connection.cameraName
        case .reconnecting: return "Reconnecting…"
        case .failed: return "Couldn't connect"
        }
    }

    private var detail: String? {
        let status = Log.shared.latestStatus
        switch connection.phase {
        case .idle: return "Turn on the camera, then tap Connect."
        case .needsPairing: return "One-time setup over Bluetooth."
        case .pairing: return "On the camera: Network/USB Setting → Bluetooth/Smartphone Setting → Pairing Registration. Accept the prompt on the iPhone when it appears."
        case .wakingCamera: return status.isEmpty ? "Turning on the camera's Wi-Fi over Bluetooth." : status
        case .joinWiFi: return nil
        case .connecting: return status.isEmpty ? nil : status
        case .connected: return "Connected"
        case .reconnecting(let attempt, let reason): return attempt > 1 ? "Attempt \(attempt): \(reason)" : reason
        case .failed(let why): return why
        }
    }

    @ViewBuilder private var action: some View {
        switch connection.phase {
        case .idle, .failed:
            Button("Connect") { connection.connect() }.buttonStyle(.borderedProminent)
        case .needsPairing:
            Button("Pair") { connection.pair() }.buttonStyle(.borderedProminent)
        case .connected:
            EmptyView()
        default:
            Button("Stop") { connection.disconnect() }.buttonStyle(.bordered)
        }
    }

    @ViewBuilder private var extra: some View {
        if case .joinWiFi(let ssid, let password) = connection.phase {
            VStack(alignment: .leading, spacing: 8) {
                Text("Open **Settings → Wi-Fi** and join this network. Your iPhone remembers it, so next time this step happens on its own.")
                    .font(.subheadline)
                LabeledContent("Network", value: ssid).font(.subheadline.monospaced())
                if let password {
                    HStack {
                        LabeledContent("Password", value: password).font(.subheadline.monospaced())
                        Button(copied ? "Copied" : "Copy") {
                            UIPasteboard.general.string = password
                            copied = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                Text("Come back here afterwards. Darkslide connects as soon as the iPhone is on the camera's network.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}
