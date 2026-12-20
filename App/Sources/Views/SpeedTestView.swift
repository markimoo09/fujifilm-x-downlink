import SwiftUI

/// Settings > Diagnostics > Transfer speed test (see SpeedTest).
struct SpeedTestView: View {
    @Environment(ConnectionManager.self) private var connection
    @Environment(CameraLibrary.self) private var library
    @Environment(TransferQueue.self) private var transfers
    @AppStorage(DownloadStrategy.settingKey) private var transferMethod = ""
    private let test = SpeedTest.shared

    private var canStart: Bool { connection.session != nil && !transfers.isRunning && !test.isRunning }

    var body: some View {
        Form {
            Section {
                if test.isRunning {
                    VStack(alignment: .leading, spacing: 8) {
                        ProgressView(value: test.progress)
                        Text(test.status).font(.footnote).foregroundStyle(.secondary)
                    }
                    Button("Stop", role: .destructive) { test.stop() }
                } else {
                    Button("Run speed test") { test.start(connection: connection, library: library, transfers: transfers) }
                        .disabled(!canStart)
                }
            } footer: {
                Text(footer)
            }

            if !test.rows.isEmpty {
                Section("Results") {
                    Grid(alignment: .trailing, horizontalSpacing: 10, verticalSpacing: 6) {
                        GridRow {
                            Text("Method").gridColumnAlignment(.leading)
                            Text("MB/s")
                            Text("s/file")
                            Text("1st byte")
                            Text("Fails")
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        ForEach(test.rows) { row in
                            GridRow {
                                Text(row.name).gridColumnAlignment(.leading)
                                if let skipped = row.skipped {
                                    Text(skipped).foregroundStyle(.secondary).gridCellColumns(4)
                                } else {
                                    Text(row.rate.map { String(format: "%.2f", $0) } ?? "–")
                                    Text(row.secondsPerFile.map { String(format: "%.2f", $0) } ?? "–")
                                    Text(row.averageFirstByte.map { "\(Int(($0 * 1000).rounded())) ms" } ?? "–")
                                    Text("\(row.failures)").foregroundStyle(row.failures > 0 ? .red : .primary)
                                }
                            }
                            .font(.caption.monospacedDigit())
                        }
                    }
                    ForEach(test.notes, id: \.self) { note in
                        Text(note).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }

            Section {
                Picker("Transfers use", selection: $transferMethod) {
                    Text("Standard (\(DownloadStrategy.transferDefault.description))").tag("")
                    ForEach(Self.choices, id: \.setting) { Text($0.description).tag($0.setting) }
                }
            } footer: {
                Text("For trying a faster method on real transfers. If a bigger request loses the connection, transfers go back to 1 MiB until Downlink restarts.")
            }
        }
        .scrollContentBackground(.hidden)
        .background(Backdrop())
        .navigationTitle("Transfer speed test")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var footer: String {
        switch test.state {
        case .failed(let why): return why
        case .stopped: return "Stopped. The results so far are below."
        default:
            if connection.session == nil { return "Connect to the camera first." }
            if transfers.isRunning { return "Wait for the transfer to finish." }
            return "Downloads the newest JPEGs on the card with each method and times them. Takes a few minutes. Nothing is saved to Photos, and the files are deleted afterwards."
        }
    }

    private static let choices: [DownloadStrategy] = [
        .partial(mib: 2), .partial(mib: 4), .partial(mib: 8), .partial(mib: 16), .whole, .cameraWindow(fallback: 8), .getObject,
    ]
}
