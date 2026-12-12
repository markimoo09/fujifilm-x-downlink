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

    func testTimePacketMatchesFujiRemoteAndGeoShutter() {
        // Their shared example: 2026-09-29 12:34:56 UTC in Berlin (UTC+1, summer time).
        let date = Date(timeIntervalSince1970: 1_790_685_296)
        let packet = BluetoothLink.timePacket(now: date, zone: TimeZone(identifier: "Europe/Berlin")!)
        XCTAssertEqual(Array(packet), [0xEA, 0x07, 0x09, 0x1D, 0x0C, 0x22, 0x38, 0x64, 0x00, 0x00, 0x00, 0x01])
    }

    func testTimePacketOffsetsInHundredthsOfAnHour() {
        let date = Date(timeIntervalSince1970: 1_768_435_200) // 2026-01-15 00:00:00 UTC
        func offset(_ zone: String) -> [UInt8] {
            Array(BluetoothLink.timePacket(now: date, zone: TimeZone(identifier: zone)!)[7..<11])
        }
        XCTAssertEqual(offset("Asia/Kolkata"), [0x26, 0x02, 0x00, 0x00]) // +5:30 = 550
        XCTAssertEqual(offset("America/St_Johns"), [0xA2, 0xFE, 0xFF, 0xFF]) // −3:30 = −350
        XCTAssertEqual(offset("America/Los_Angeles"), [0xE0, 0xFC, 0xFF, 0xFF]) // −8:00 = −800
    }

    func testCameraClockMatchesWhatTheXM5Stamped() {
        // The field test: the app set the clock in Manila, then at 21:15:16 local time
        // (13:15:16 UTC) the X-M5 stamped a JPEG "2026:12:12 21:15:16" at "+08:00".
        let date = Date(timeIntervalSince1970: 1_797_081_316)
        let packet = Array(BluetoothLink.timePacket(now: date, zone: TimeZone(identifier: "Asia/Manila")!))
        XCTAssertEqual(packet, [0xEA, 0x07, 12, 12, 13, 15, 16, 0x20, 0x03, 0x00, 0x00, 0])

        // The camera reads the fields as UTC and adds the offset (plus an hour for daylight saving).
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let fields = DateComponents(year: Int(packet[0]) | Int(packet[1]) << 8, month: Int(packet[2]), day: Int(packet[3]),
                                    hour: Int(packet[4]), minute: Int(packet[5]), second: Int(packet[6]))
        let hundredths = Int32(bitPattern: UInt32(packet[7]) | UInt32(packet[8]) << 8 | UInt32(packet[9]) << 16 | UInt32(packet[10]) << 24)
        let wall = utc.date(from: fields)!.addingTimeInterval(TimeInterval(hundredths) * 36 + (packet[11] == 1 ? 3600 : 0))
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.timeZone = TimeZone(identifier: "UTC")
        stamp.dateFormat = "yyyy:MM:dd HH:mm:ss"
        XCTAssertEqual(stamp.string(from: wall), "2026:12:12 21:15:16")
    }

    func testLocalTimePacketIsWallClockWithoutZone() {
        let date = Date(timeIntervalSince1970: 1_797_081_316) // 2026-12-12 13:15:16 UTC
        let manila = BluetoothLink.localTimePacket(now: date, zone: TimeZone(identifier: "Asia/Manila")!)
        XCTAssertEqual(Array(manila), [0xEA, 0x07, 12, 12, 21, 15, 16])
        let losAngeles = BluetoothLink.localTimePacket(now: date, zone: TimeZone(identifier: "America/Los_Angeles")!)
        XCTAssertEqual(Array(losAngeles), [0xEA, 0x07, 12, 12, 5, 15, 16])
    }

    func testOldSavedCameraStillDecodes() throws {
        let json = #"{"peripheralID":"8C1F64B0-6A5B-4F1E-9D2A-3E4F5A6B7C8D","name":"X-M5","securePairing":false}"#
        let cam = try JSONDecoder().decode(SavedCamera.self, from: Data(json.utf8))
        XCTAssertNil(cam.identificationNumber)
    }
}
