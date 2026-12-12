import Foundation
import Network

/// Lets the iPhone join the camera's (hidden) Wi-Fi without typing anything.
///
/// Free signing can't join networks from code, but iOS installs Wi-Fi settings from a
/// configuration profile. The app serves one from a tiny web server that only listens
/// on this iPhone (127.0.0.1); Safari downloads it and Settings offers to install it.
enum WiFiProfile {
    static func mobileconfig(ssid: String, password: String?, cameraName: String) -> Data {
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\"", with: "&quot;")
                .replacingOccurrences(of: "'", with: "&apos;")
        }
        // Stable identifiers: installing again replaces the old profile instead of piling up.
        let id = "app.darkslide.camera-wifi"
        let security: String
        if let password, !password.isEmpty {
            security = """
                <key>EncryptionType</key><string>WPA</string>
                <key>Password</key><string>\(esc(password))</string>
                <key>HIDDEN_NETWORK</key><true/>
            """
        } else {
            security = "<key>EncryptionType</key><string>None</string>"
        }
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>PayloadContent</key>
            <array>
                <dict>
                    <key>PayloadType</key><string>com.apple.wifi.managed</string>
                    <key>PayloadVersion</key><integer>1</integer>
                    <key>PayloadIdentifier</key><string>\(id).network</string>
                    <key>PayloadUUID</key><string>6A1F3C52-6C1E-4B57-9D0B-2F5E2C1A7D11</string>
                    <key>PayloadDisplayName</key><string>\(esc(cameraName)) Wi-Fi</string>
                    <key>SSID_STR</key><string>\(esc(ssid))</string>
                    <key>AutoJoin</key><true/>
                    \(security)
                </dict>
            </array>
            <key>PayloadType</key><string>Configuration</string>
            <key>PayloadVersion</key><integer>1</integer>
            <key>PayloadIdentifier</key><string>\(id)</string>
            <key>PayloadUUID</key><string>0C5D8E7B-3A2F-4E61-8B9C-7D4A1E2F3B60</string>
            <key>PayloadDisplayName</key><string>\(esc(cameraName)) Wi-Fi (Darkslide)</string>
            <key>PayloadDescription</key><string>Lets this iPhone join your camera's Wi-Fi so Darkslide can transfer photos.</string>
            <key>PayloadRemovalDisallowed</key><false/>
        </dict>
        </plist>
        """
        return Data(xml.utf8)
    }
}

/// Serves one file to Safari on this iPhone. Listens on the loopback interface only, so
/// nothing else on any network can fetch the Wi-Fi password.
final class LocalFileServer: @unchecked Sendable {
    private let listener: NWListener
    private let body: Data
    private let contentType: String
    private let path: String
    private let queue = DispatchQueue(label: "darkslide.profile-server")

    init(body: Data, contentType: String, path: String) throws {
        let params = NWParameters.tcp
        // Loopback only: nothing on any Wi-Fi network can reach it.
        params.requiredInterfaceType = .loopback
        listener = try NWListener(using: params)
        self.body = body
        self.contentType = contentType
        self.path = path
    }

    /// Starts listening; returns the URL to open.
    func start() async throws -> URL {
        listener.newConnectionHandler = { [weak self] conn in self?.serve(conn) }
        return try await withCheckedThrowingContinuation { cont in
            var resumed = false
            listener.stateUpdateHandler = { [weak self] state in
                guard let self, !resumed else { return }
                switch state {
                case .ready:
                    resumed = true
                    let port = self.listener.port?.rawValue ?? 0
                    cont.resume(returning: URL(string: "http://127.0.0.1:\(port)/\(self.path)")!)
                case .failed(let error):
                    resumed = true
                    cont.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() { listener.cancel() }

    private func serve(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [body, contentType, path] data, _, _, _ in
            let request = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let ok = request.hasPrefix("GET /\(path) ") || request.hasPrefix("GET /\(path)?")
            var head = ok
                ? "HTTP/1.1 200 OK\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\n"
                : "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n"
            head += "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
            var response = Data(head.utf8)
            if ok { response.append(body) }
            conn.send(content: response, completion: .contentProcessed { _ in conn.cancel() })
        }
    }
}
