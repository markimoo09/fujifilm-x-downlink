import Foundation
import NetworkExtension

/// Getting the iPhone onto the camera's Wi-Fi network.
enum CameraWiFi {
    /// Tries to join automatically. This needs Apple's "Hotspot Configuration" capability,
    /// which free (personal team) signing doesn't include, so expect it to fail there;
    /// the app then shows the network name and password to join in Settings instead.
    /// Returns true if iOS accepted the request.
    static func tryAutoJoin(ssid: String, password: String?) async -> Bool {
        guard !ssid.isEmpty else { return false }
        let config: NEHotspotConfiguration
        if let password, !password.isEmpty {
            config = NEHotspotConfiguration(ssid: ssid, passphrase: password, isWEP: false)
            config.hidden = true // the camera hides its network when it has a password
        } else {
            config = NEHotspotConfiguration(ssid: ssid)
        }
        config.joinOnce = false
        do {
            try await NEHotspotConfigurationManager.shared.apply(config)
            Log.shared.info("Joined \(ssid)")
            return true
        } catch {
            let ns = error as NSError
            if ns.domain == NEHotspotConfigurationErrorDomain, ns.code == NEHotspotConfigurationError.alreadyAssociated.rawValue {
                return true
            }
            Log.shared.verbose("Automatic Wi-Fi join unavailable: \(error.localizedDescription)")
            return false
        }
    }

    /// True when the iPhone's Wi-Fi has an address in the camera's network (192.168.0.x).
    /// Fujifilm cameras always host their access point at 192.168.0.1.
    static func isOnCameraNetwork(cameraIP: String) -> Bool {
        let prefix = cameraIP.split(separator: ".").prefix(3).joined(separator: ".") + "."
        return wifiIPv4Addresses().contains { $0.hasPrefix(prefix) && $0 != cameraIP }
    }

    static func wifiIPv4Addresses() -> [String] {
        var result: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: ifa.ifa_name)
            guard name.hasPrefix("en") else { continue } // en0 = Wi-Fi on iPhone
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                result.append(String(cString: host))
            }
        }
        return result
    }
}
