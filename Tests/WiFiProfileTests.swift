import XCTest
@testable import Darkslide

final class WiFiProfileTests: XCTestCase {
    func testProfileDescribesHiddenWPANetwork() throws {
        let data = WiFiProfile.mobileconfig(ssid: "FUJIFILM-X-M5-4889", password: "a<b&c/\"d'", cameraName: "X-M5")
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(plist["PayloadType"] as? String, "Configuration")
        let wifi = try XCTUnwrap((plist["PayloadContent"] as? [[String: Any]])?.first)
        XCTAssertEqual(wifi["PayloadType"] as? String, "com.apple.wifi.managed")
        XCTAssertEqual(wifi["SSID_STR"] as? String, "FUJIFILM-X-M5-4889")
        XCTAssertEqual(wifi["Password"] as? String, "a<b&c/\"d'", "special characters survive escaping")
        XCTAssertEqual(wifi["HIDDEN_NETWORK"] as? Bool, true)
        XCTAssertEqual(wifi["EncryptionType"] as? String, "WPA")
        XCTAssertEqual(wifi["AutoJoin"] as? Bool, true)
    }

    func testOpenNetworkHasNoPassword() throws {
        let data = WiFiProfile.mobileconfig(ssid: "FUJIFILM-OLD", password: nil, cameraName: "X-T3")
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let wifi = try XCTUnwrap((plist["PayloadContent"] as? [[String: Any]])?.first)
        XCTAssertNil(wifi["Password"])
        XCTAssertEqual(wifi["EncryptionType"] as? String, "None")
    }

    func testServerServesProfileOnLoopback() async throws {
        let body = WiFiProfile.mobileconfig(ssid: "CAM", password: "secret123", cameraName: "X-M5")
        let server = try LocalFileServer(body: body, contentType: "application/x-apple-aspen-config", path: "camera-wifi.mobileconfig")
        let url = try await server.start()
        defer { server.stop() }
        XCTAssertEqual(url.host, "127.0.0.1")

        let (data, response) = try await URLSession.shared.data(from: url)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200)
        XCTAssertEqual(http.value(forHTTPHeaderField: "Content-Type"), "application/x-apple-aspen-config")
        XCTAssertEqual(data, body)

        let other = URL(string: url.absoluteString.replacingOccurrences(of: "camera-wifi.mobileconfig", with: "secret"))!
        let (_, missing) = try await URLSession.shared.data(from: other)
        XCTAssertEqual((missing as? HTTPURLResponse)?.statusCode, 404)
    }
}
