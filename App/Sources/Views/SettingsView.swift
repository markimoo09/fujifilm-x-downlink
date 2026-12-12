import SwiftUI

struct SettingsView: View {
    @Environment(ConnectionManager.self) private var connection
    @Environment(CameraLibrary.self) private var library
    @State private var confirmForget = false
    @State private var confirmReset = false

    var body: some View {
        @Bindable var connection = connection
        NavigationStack {
            Form {
                Section {
                    Picker("Connect using", selection: $connection.method) {
                        ForEach(ConnectionMethod.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } header: {
                    Text("Connection")
                } footer: {
                    Text(connection.method == .bluetooth
                         ? "For the X-M5 and other recent cameras. Pair once; after that Darkslide wakes the camera's Wi-Fi over Bluetooth."
                         : "On the camera, open Playback menu → Wireless communication, then join its Wi-Fi network on the iPhone.")
                }

                if connection.method == .bluetooth {
                    Section("Paired camera") {
                        if let cam = connection.savedCamera {
                            LabeledContent("Camera", value: cam.name)
                            if let ssid = cam.ssid { LabeledContent("Wi-Fi network", value: ssid) }
                            Button("Forget this camera", role: .destructive) { confirmForget = true }
                        } else {
                            Button("Pair a camera") { connection.pair() }
                        }
                    }
                }

                Section {
                    Toggle("Full-size photos", isOn: $connection.fullSizeImages)
                } header: {
                    Text("Transfers")
                } footer: {
                    Text("Off lets the camera shrink JPEGs for phones (faster, smaller). RAW files that Photos can't open are saved to Files → Darkslide → RAW.")
                }

                Section {
                    LabeledContent("Remembered transfers", value: "\(TransferLedger.shared.count)")
                    Button("Forget transfer history", role: .destructive) { confirmReset = true }
                } footer: {
                    Text("Darkslide remembers what it already saved so it never adds duplicates. Forgetting the history doesn't touch your photos.")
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

                Section("About") {
                    Text("Built on libfuji (MIT) and libpict (Apache 2.0) by Daniel Cook, the libraries behind the Fudge app. Not affiliated with Fujifilm.")
                        .font(.footnote).foregroundStyle(Theme.inkSoft)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.paper)
            .navigationTitle("Settings")
            .confirmationDialog("Forget \(connection.savedCamera?.name ?? "camera")?", isPresented: $confirmForget, titleVisibility: .visible) {
                Button("Forget", role: .destructive) { connection.forgetCamera() }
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
                    .font(.caption2).foregroundStyle(Theme.inkSoft)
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
