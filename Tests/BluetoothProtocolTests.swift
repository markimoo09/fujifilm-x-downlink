import XCTest
@testable import Darkslide

final class BluetoothProtocolTests: XCTestCase {
    func testClientNameIsNulTerminated() {
        XCTAssertEqual(BluetoothLink.clientNameBytes("Darkslide"), Data("Darkslide".utf8) + Data([0]))
    }

    func testClientNameFitsThirtyBytesWithoutSplittingCharacters() {
        let long = String(repeating: "é", count: 20) // 40 bytes of UTF-8
        let bytes = BluetoothLink.clientNameBytes(long)
        XCTAssertLessThanOrEqual(bytes.count, 30)
        XCTAssertEqual(bytes.last, 0)
        XCTAssertNotNil(String(data: bytes.dropLast(), encoding: .utf8))
    }

    func testTimePacketInManila() {
        // 2026-12-12 10:30:45 UTC; Manila is UTC+8 with no daylight saving.
        let date = Date(timeIntervalSince1970: 1_797_071_445)
        let packet = BluetoothLink.timePacket(now: date, zone: TimeZone(identifier: "Asia/Manila")!)
        XCTAssertEqual(Array(packet), [0xEA, 0x07, 12, 12, 10, 30, 45, 0x20, 0x03, 0x00, 0x00, 0])
    }

    func testTimePacketDuringDaylightSaving() {
        // 2026-07-01 12:00:00 UTC in New York: standard offset −5 h, daylight saving on.
        let date = Date(timeIntervalSince1970: 1_782_907_200)
        let packet = BluetoothLink.timePacket(now: date, zone: TimeZone(identifier: "America/New_York")!)
        XCTAssertEqual(Array(packet), [0xEA, 0x07, 7, 1, 12, 0, 0, 0x0C, 0xFE, 0xFF, 0xFF, 1])
    }

    func testOldSavedCameraStillDecodes() throws {
        let json = #"{"peripheralID":"8C1F64B0-6A5B-4F1E-9D2A-3E4F5A6B7C8D","name":"X-M5","securePairing":false}"#
        let cam = try JSONDecoder().decode(SavedCamera.self, from: Data(json.utf8))
        XCTAssertNil(cam.identificationNumber)
    }
}
