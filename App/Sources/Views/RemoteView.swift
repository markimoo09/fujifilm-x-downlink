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

    /// Live view has the camera to itself: the library's scan and thumbnails wait until it
    /// ends, then the card is checked again. A GetObjectInfo slipped in while the camera was
    /// switching modes was refused, and the scan took each refusal for "not a file" (the
    /// owner's 13 December log lost about 250 photos from the grid that way).
    func start(connection: ConnectionManager, library: CameraLibrary) {
        guard loop == nil, let session = connection.session else { return }
        guard session.supportsRemote else {
            message = "This connection doesn't support remote shooting. On some cameras you need to start the connection from the camera's remote shooting menu."
            return
        }
        isStarting = true
        message = nil
        library.pauseCameraWork()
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
            isLive = false
            // Back to the gallery, after a start that failed part way too: it may have left the
            // camera in remote mode, where it refuses to describe its photos.
            try? await session.stopLiveView()
            library.resumeCameraWork()
            library.rescan()
            loop = nil
        }
    }

    func stop() {
        loop?.cancel()
    }

    /// Reconnected: "Connection dropped…" no longer holds.
    func connectionBack() {
        if !isLive, !isStarting { message = nil }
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
    @Environment(CameraLibrary.self) private var library
    @Environment(TransferQueue.self) private var queue
    @Environment(\.scenePhase) private var scenePhase
    @State private var remote = RemoteController()

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("Remote")
                    .font(Theme.model(28))
                    .foregroundStyle(Theme.text)
                Spacer()
                HStack(spacing: 6) {
                    StatusDot(phase: connection.phase)
                    Text(connection.phase.isConnected ? (connection.cameraName.isEmpty ? "Connected" : connection.cameraName) : "Not connected")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Theme.secondary)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)

            Spacer(minLength: 16)

            Viewfinder(remote: remote)

            Text(caption)
                .font(.system(size: 14))
                .foregroundStyle(remote.message == nil ? Theme.tertiary : Theme.alert)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 32)
                .padding(.top, 18)

            Spacer(minLength: 16)

            HStack {
                Button(remote.isLive ? "Stop" : "Live view") {
                    remote.isLive ? remote.stop() : remote.start(connection: connection, library: library)
                }
                .buttonStyle(GlassPillStyle())
                .disabled(!(canStart || remote.isLive))
                .opacity(canStart || remote.isLive ? 1 : 0.4)
                .frame(maxWidth: .infinity, alignment: .leading)

                ShutterButton(enabled: remote.isLive) { remote.shoot(connection: connection) }

                Text(remote.shots > 0 ? "\(remote.shots)" : "")
                    .font(Theme.figure(20))
                    .foregroundStyle(Theme.secondary)
                    .contentTransition(.numericText())
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .accessibilityLabel("\(remote.shots) photos taken")
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 28)
        }
        .background(Backdrop())
        .onDisappear { remote.stop() }
        // Not streaming frames from the background, where iOS may close the session under it.
        .onChange(of: scenePhase) { _, phase in if phase == .background { remote.stop() } }
        .onChange(of: connection.phase.isConnected) { _, connected in if connected { remote.connectionBack() } }
    }

    private var canStart: Bool { connection.phase.isConnected && !remote.isStarting && !queue.isRunning }

    private var caption: String {
        if let message = remote.message { return message }
        if queue.isRunning { return "Live view is available once the transfer finishes." }
        if remote.isLive { return "Photos you take are saved to the camera's card." }
        return "Frame and shoot from your iPhone."
    }
}

/// Live view framed like an optical finder: corner brackets and thirds ticks.
private struct Viewfinder: View {
    let remote: RemoteController

    var body: some View {
        ZStack {
            Rectangle().fill(Color(hex: 0x0A0A0B))
            if let frame = remote.frame, remote.isLive {
                Image(uiImage: frame).resizable().scaledToFit()
            } else if remote.isStarting {
                ProgressView().tint(.white)
            } else {
                Image(systemName: "camera.aperture")
                    .font(.system(size: 34, weight: .ultraLight))
                    .foregroundStyle(Theme.tertiary)
            }
            FrameLines()
                .stroke(Color.white.opacity(remote.isLive ? 0.45 : 0.2), lineWidth: 0.75)
                .padding(14)
            if remote.isLive {
                HStack(spacing: 6) {
                    Circle().fill(Theme.alert).frame(width: 6, height: 6)
                    Text("Live").font(.system(size: 12, weight: .semibold)).foregroundStyle(.white.opacity(0.9))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .glass(in: Capsule())
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .aspectRatio(3 / 2, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        .padding(.horizontal, 8)
    }
}

private struct FrameLines: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let c: CGFloat = 18
        for (x, y, dx, dy) in [(rect.minX, rect.minY, 1.0, 1.0), (rect.maxX, rect.minY, -1.0, 1.0),
                               (rect.minX, rect.maxY, 1.0, -1.0), (rect.maxX, rect.maxY, -1.0, -1.0)] {
            p.move(to: CGPoint(x: x + dx * c, y: y))
            p.addLine(to: CGPoint(x: x, y: y))
            p.addLine(to: CGPoint(x: x, y: y + dy * c))
        }
        for i in 1...2 {
            let x = rect.minX + rect.width * CGFloat(i) / 3
            let y = rect.minY + rect.height * CGFloat(i) / 3
            for j in 1...2 {
                let yy = rect.minY + rect.height * CGFloat(j) / 3
                let xx = rect.minX + rect.width * CGFloat(j) / 3
                p.move(to: CGPoint(x: x, y: yy - 5)); p.addLine(to: CGPoint(x: x, y: yy + 5))
                p.move(to: CGPoint(x: xx - 5, y: y)); p.addLine(to: CGPoint(x: xx + 5, y: y))
            }
        }
        return p
    }
}

private struct ShutterButton: View {
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().strokeBorder(Color.white.opacity(enabled ? 1 : 0.3), lineWidth: 3)
                Circle()
                    .fill(Color.white.opacity(enabled ? 1 : 0.15))
                    .padding(7)
            }
            .frame(width: 78, height: 78)
        }
        .buttonStyle(ShutterPressStyle())
        .disabled(!enabled)
        .sensoryFeedback(.impact(weight: .medium), trigger: enabled)
        .accessibilityLabel("Shutter")
    }
}

private struct ShutterPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .animation(.snappy(duration: 0.15), value: configuration.isPressed)
    }
}
