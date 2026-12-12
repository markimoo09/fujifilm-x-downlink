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
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Remote")
                    .font(Theme.display(40))
                    .foregroundStyle(Theme.ink)
                StatusLine()
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)

            Viewfinder(remote: remote)
                .padding(.top, 24)

            Text(caption)
                .font(.footnote)
                .foregroundStyle(remote.message == nil ? Theme.inkSoft : Theme.alert)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 20)
                .padding(.top, 14)

            Spacer(minLength: 20)

            HStack {
                Button(remote.isLive ? "Stop live view" : "Start live view") {
                    remote.isLive ? remote.stop() : remote.start(connection: connection)
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(canStart || remote.isLive ? Theme.ink : Theme.inkSoft)
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
                .background(Theme.sheet, in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.5))
                .disabled(!(canStart || remote.isLive))
                .frame(maxWidth: .infinity, alignment: .leading)

                ShutterButton(enabled: remote.isLive) { remote.shoot(connection: connection) }

                Text(remote.shots > 0 ? "\(remote.shots) taken" : "")
                    .font(Theme.edge(16))
                    .foregroundStyle(Theme.inkSoft)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 28)
        }
        .background(Theme.paper.ignoresSafeArea())
        .onDisappear { remote.stop() }
    }

    private var canStart: Bool { connection.phase.isConnected && !remote.isStarting && !queue.isRunning }

    private var caption: String {
        if let message = remote.message { return message }
        if queue.isRunning { return "Live view is available once the transfer finishes." }
        if remote.isLive { return "Tap the shutter to take a photo. It is saved to the camera's card." }
        return "Frame and shoot from the iPhone. Photos are saved to the camera's card."
    }
}

/// Live view framed like an optical finder: thin frame lines and a rule-of-thirds grid.
private struct Viewfinder: View {
    let remote: RemoteController

    var body: some View {
        ZStack {
            Rectangle().fill(Color.black)
            if let frame = remote.frame, remote.isLive {
                Image(uiImage: frame).resizable().scaledToFit()
            } else if remote.isStarting {
                ProgressView().tint(.white)
            } else {
                Text("Live view is off")
                    .font(Theme.display(20))
                    .foregroundStyle(.white.opacity(0.45))
            }
            FrameLines()
                .stroke(Color.white.opacity(remote.isLive ? 0.35 : 0.18), lineWidth: 0.75)
                .padding(14)
            if remote.isLive {
                HStack(spacing: 6) {
                    Circle().fill(Theme.alert).frame(width: 6, height: 6)
                    Text("Live").font(Theme.edge(13)).foregroundStyle(.white.opacity(0.85))
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .aspectRatio(3 / 2, contentMode: .fit)
        .clipped()
    }
}

private struct FrameLines: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let c: CGFloat = 18
        // Corner brackets.
        for (x, y, dx, dy) in [(rect.minX, rect.minY, 1.0, 1.0), (rect.maxX, rect.minY, -1.0, 1.0),
                               (rect.minX, rect.maxY, 1.0, -1.0), (rect.maxX, rect.maxY, -1.0, -1.0)] {
            p.move(to: CGPoint(x: x + dx * c, y: y))
            p.addLine(to: CGPoint(x: x, y: y))
            p.addLine(to: CGPoint(x: x, y: y + dy * c))
        }
        // Thirds, as short ticks so the image stays clear.
        for i in 1...2 {
            let x = rect.minX + rect.width * CGFloat(i) / 3
            let y = rect.minY + rect.height * CGFloat(i) / 3
            p.move(to: CGPoint(x: x, y: rect.minY + rect.height / 3 - 6)); p.addLine(to: CGPoint(x: x, y: rect.minY + rect.height / 3 + 6))
            p.move(to: CGPoint(x: x, y: rect.minY + 2 * rect.height / 3 - 6)); p.addLine(to: CGPoint(x: x, y: rect.minY + 2 * rect.height / 3 + 6))
            p.move(to: CGPoint(x: rect.minX + rect.width / 3 - 6, y: y)); p.addLine(to: CGPoint(x: rect.minX + rect.width / 3 + 6, y: y))
            p.move(to: CGPoint(x: rect.minX + 2 * rect.width / 3 - 6, y: y)); p.addLine(to: CGPoint(x: rect.minX + 2 * rect.width / 3 + 6, y: y))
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
                Circle().strokeBorder(Theme.ink, lineWidth: 2)
                Circle()
                    .fill(enabled ? Theme.ink : Theme.hairline)
                    .padding(6)
            }
            .frame(width: 78, height: 78)
        }
        .buttonStyle(ShutterPressStyle())
        .disabled(!enabled)
        .accessibilityLabel("Shutter")
    }
}

private struct ShutterPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .animation(.snappy(duration: 0.15), value: configuration.isPressed)
    }
}
