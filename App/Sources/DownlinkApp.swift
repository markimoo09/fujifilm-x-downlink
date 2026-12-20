import SwiftUI

@main
struct DownlinkApp: App {
    @State private var connection: ConnectionManager
    @State private var library: CameraLibrary
    @State private var queue: TransferQueue
    @Environment(\.scenePhase) private var scenePhase

    init() {
        Log.installBridge()
        if UserDefaults.standard.bool(forKey: "downlink.uitest") {
            // UI tests start from a clean slate.
            TransferLedger.shared.reset()
            UserDefaults.standard.removeObject(forKey: "downlink.filter.v1")
        }
        let connection = ConnectionManager()
        let library = CameraLibrary(connection: connection)
        _connection = State(initialValue: connection)
        _library = State(initialValue: library)
        _queue = State(initialValue: TransferQueue(connection: connection, library: library))
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(connection)
                .environment(library)
                .environment(queue)
                .tint(.white)
                .preferredColorScheme(.dark)
                .onChange(of: connection.connectionGeneration) { _, _ in library.connectionChanged() }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        connection.appDidBecomeActive()
                        // A transfer paused for the background carries on (and waits for the camera).
                        queue.resume()
                    }
                    if phase == .background {
                        connection.appDidEnterBackground(transfer: .init(
                            isRunning: { [queue] in queue.isRunning },
                            pause: { [queue] now in queue.pause(reason: "Downlink was in the background", now: now) }))
                    }
                }
        }
    }
}

struct RootView: View {
    @Environment(ConnectionManager.self) private var connection

    var body: some View {
        TabView {
            TransferView()
                .tabItem { Label("Transfer", systemImage: "square.and.arrow.down.on.square") }
            RemoteView()
                .tabItem { Label("Remote", systemImage: "camera.aperture") }
            SettingsView()
                .tabItem { Label("Settings", systemImage: "gearshape") }
        }
    }
}
