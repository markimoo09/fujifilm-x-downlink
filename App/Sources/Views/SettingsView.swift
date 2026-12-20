import SwiftUI

struct SettingsView: View {
    @Environment(ConnectionManager.self) private var connection
    @Environment(CameraLibrary.self) private var library
    @Environment(TransferQueue.self) private var queue
    @State private var confirmForget = false
    @State private var confirmReset = false

    private var cameraTitle: String {
        if !connection.cameraName.isEmpty { return connection.cameraName }
        if let saved = connection.savedCamera?.name { return CameraCatalogue.model(for: saved)?.name ?? saved }
        return "No camera yet"
    }

    var body: some View {
        @Bindable var connection = connection
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 6) {
                        CameraPortrait(name: cameraTitle, lit: connection.phase.isConnected, width: 170, showsReflection: false, showsSpotlight: false)
                        Text(cameraTitle)
                            .font(Theme.model(20))
                        if let model = CameraCatalogue.model(for: cameraTitle) {
                            Text([model.sensor, model.year.map(String.init)].compactMap { $0 }.joined(separator: ", "))
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .listRowBackground(Color.clear)
                }
                Section {
                    Picker("Connect using", selection: $connection.method) {
                        ForEach(ConnectionMethod.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                    // Changing it disconnects, which would leave the transfer waiting for a
                    // camera that isn't coming back the same way.
                    .disabled(queue.isRunning)
                } header: {
                    Text("Connection")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        if queue.isRunning {
                            Text("Stop the transfer to change how Downlink connects.")
                        }
                        Text(connection.method == .bluetooth
                             ? "For the X-M5 and other recent cameras. Pair once; after that Downlink wakes the camera's Wi-Fi over Bluetooth."
                             : "On the camera, open Playback menu → Wireless communication, then join its Wi-Fi network on the iPhone.")
                    }
                }

                if connection.method == .bluetooth {
                    Section {
                        if let cam = connection.savedCamera {
                            LabeledContent("Camera", value: cam.name)
                            if let ssid = cam.ssid { LabeledContent("Wi-Fi network", value: ssid) }
                            Button("Forget this camera", role: .destructive) { confirmForget = true }
                                .disabled(queue.isRunning)
                        } else {
                            Button("Pair a camera") { connection.pair() }
                        }
                    } header: {
                        Text("Paired camera")
                    } footer: {
                        if queue.isRunning, connection.savedCamera != nil {
                            Text("Stop the transfer to forget this camera.")
                        }
                    }
                }

                SizeSettingsSection()

                Section {
                    LabeledContent("Remembered transfers", value: "\(TransferLedger.shared.count)")
                    Button("Forget transfer history", role: .destructive) { confirmReset = true }
                } footer: {
                    Text("Downlink remembers what it already saved so it never adds duplicates. Forgetting the history doesn't touch your photos.")
                }

                Section("Troubleshooting") {
                    NavigationLink("Connection log") { LogView() }
                    LabeledContent("Camera address") {
                        TextField(ConnectionManager.defaultCameraIP, text: $connection.cameraIP)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numbersAndPunctuation)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                }

                Section("Diagnostics") {
                    NavigationLink("Transfer speed test") { SpeedTestView() }
                }

                Section("About") {
                    Text("Built on libfuji (MIT) and libpict (Apache 2.0) by Daniel Cook, the libraries behind the Fudge app. Not affiliated with Fujifilm.")
                        .font(.footnote).foregroundStyle(.secondary)
                    NavigationLink("Camera photo credits") { CreditsView() }
                }
            }
            .toggleStyle(SwitchToggleStyle(tint: Theme.live))
            .scrollContentBackground(.hidden)
            .background(Backdrop())
            .navigationTitle("Settings")
            .confirmationDialog("Forget \(connection.savedCamera?.name ?? "camera")?", isPresented: $confirmForget, titleVisibility: .visible) {
                Button("Forget", role: .destructive) {
                    // Greyed out during a transfer, but should one be running, stop it first:
                    // otherwise it waits for a camera that now has to be paired again.
                    if queue.isRunning { queue.cancel() }
                    connection.forgetCamera()
                }
            } message: {
                Text("You'll need to pair again. Also remove it from the camera's pairing list and from Settings → Bluetooth on the iPhone.")
            }
            .confirmationDialog("Forget transfer history?", isPresented: $confirmReset, titleVisibility: .visible) {
                Button("Forget history", role: .destructive) {
                    TransferLedger.shared.reset()
                    library.refreshTransferredFlags()
                }
            }
        }
    }
}

struct LogView: View {
    @State private var showVerbose = false

    var body: some View {
        let lines = Log.shared.lines.filter { showVerbose || $0.level != .verbose }
        List(lines.suffix(800).reversed()) { line in
            VStack(alignment: .leading, spacing: 2) {
                Text(line.date, format: .dateTime.hour().minute().second())
                    .font(.caption2).foregroundStyle(.secondary)
                Text(line.text)
                    .font(.caption.monospaced())
                    .foregroundStyle(line.level == .error ? .red : .primary)
            }
        }
        .listStyle(.plain)
        .navigationTitle("Connection log")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Toggle("Details", isOn: $showVerbose).toggleStyle(.button)
            }
            ToolbarItem(placement: .topBarTrailing) {
                ShareLink(item: Log.shared.logFileURL) { Image(systemName: "square.and.arrow.up") }
            }
        }
    }
}

/// Attribution for the camera photos (Wikimedia Commons, CC BY / CC BY-SA / CC0).
struct CreditsView: View {
    private var text: AttributedString {
        guard let url = Bundle.main.url(forResource: "CREDITS", withExtension: "md"),
              let raw = try? String(contentsOf: url, encoding: .utf8) else { return AttributedString("Credits unavailable.") }
        return (try? AttributedString(markdown: raw, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(raw)
    }

    var body: some View {
        ScrollView {
            Text(text)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
        }
        .background(Backdrop())
        .navigationTitle("Camera photo credits")
        .navigationBarTitleDisplayMode(.inline)
    }
}
