import SwiftUI

/// Remote shooting with live view, following how Fudge/libfuji does it:
/// switch the camera into remote mode, read JPEG frames from the video socket,
/// trigger the shutter with InitiateCapture, and switch back to the gallery when done.
@MainActor
@Observable
final class RemoteController {
    private(set) var frame: UIImage?
    private(set) var isLive = false
    private(set) var isStarting = false
    private(set) var message: String?
    private(set) var shots = 0

    private var loop: Task<Void, Never>?

    func start(connection: ConnectionManager) {
        guard loop == nil, let session = connection.session else { return }
        guard session.supportsRemote else {
            message = "This connection doesn't support remote shooting. On some cameras you need to start the connection from the camera's remote shooting menu."
            return
        }
        isStarting = true
        message = nil
        loop = Task {
            do {
                try await session.startLiveView()
                isLive = true
                isStarting = false
                var empty = 0
                while !Task.isCancelled {
                    if let data = try await session.nextLiveViewFrame(), let image = UIImage(data: data) {
                        frame = image
                        empty = 0
                    } else {
                        empty += 1
                        // The video socket is non-blocking; don't spin when no frame is ready.
                        try await Task.sleep(nanoseconds: empty > 50 ? 50_000_000 : 10_000_000)
                    }
                }
            } catch is CancellationError {
            } catch let e as CameraError where e.isConnectionLost {
                connection.reportConnectionLost(e)
                message = "Connection dropped. Live view will be available again once it reconnects."
            } catch {
                message = "\(error)"
            }
            isStarting = false
            if isLive {
                isLive = false
                try? await session.stopLiveView()
            }
            loop = nil
        }
    }

    func stop() {
        loop?.cancel()
    }

    func shoot(connection: ConnectionManager) {
        guard let session = connection.session else { return }
        Task {
            do {
                try await session.capture()
                shots += 1
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            } catch {
                message = "Shutter: \(error)"
            }
        }
    }
}

struct RemoteView: View {
    @Environment(ConnectionManager.self) private var connection
    @Environment(TransferQueue.self) private var queue
    @State private var remote = RemoteController()

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                ConnectionCard().padding(.horizontal)

                ZStack {
                    RoundedRectangle(cornerRadius: 12).fill(.black)
                    if let frame = remote.frame, remote.isLive {
                        Image(uiImage: frame).resizable().scaledToFit()
                    } else if remote.isStarting {
                        ProgressView().tint(.white)
                    } else {
                        VStack(spacing: 8) {
                            Image(systemName: "camera.viewfinder").font(.largeTitle)
                            Text("Live view is off").font(.subheadline)
                        }
                        .foregroundStyle(.white.opacity(0.7))
                    }
                }
                .aspectRatio(3 / 2, contentMode: .fit)
                .padding(.horizontal)

                if let message = remote.message {
                    Text(message).font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
                }

                Spacer()

                HStack(spacing: 40) {
                    Button(remote.isLive ? "Stop" : "Start live view") {
                        remote.isLive ? remote.stop() : remote.start(connection: connection)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!connection.phase.isConnected || remote.isStarting || queue.isRunning)

                    Button {
                        remote.shoot(connection: connection)
                    } label: {
                        Circle()
                            .strokeBorder(.primary, lineWidth: 4)
                            .background(Circle().fill(remote.isLive ? Color.orange : Color.gray.opacity(0.4)).padding(7))
                            .frame(width: 76, height: 76)
                    }
                    .accessibilityLabel("Shutter")
                    .disabled(!remote.isLive)
                }
                .padding(.bottom, 24)

                if queue.isRunning {
                    Text("Finish or stop the transfer first.").font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Remote")
            .onDisappear { remote.stop() }
        }
    }
}
