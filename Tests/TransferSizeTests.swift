import XCTest
@testable import Downlink

/// The size choice, and what the ledger remembers about which copy of a photo is on the iPhone.
final class TransferSizeTests: XCTestCase {
    private let key = "X-M5|DSCF0825.JPG|20261213T073856"

    // MARK: What the camera is asked for

    func testOnlyJPEGsAreEverAskedForSmall() {
        XCTAssertEqual(TransferSize.smaller.applied(to: .jpeg, cameraResizes: true), .smaller)
        for kind in [FileKind.raw, .heif, .video, .other] {
            XCTAssertEqual(TransferSize.smaller.applied(to: kind, cameraResizes: true), .original, "\(kind) must come as shot")
        }
        XCTAssertEqual(TransferSize.original.applied(to: .jpeg, cameraResizes: true), .original)
    }

    /// The Camera Wi-Fi menu connection has no size switch, so nothing is sent (or recorded) as smaller.
    func testTheWiFiMenuConnectionAlwaysSendsOriginals() {
        XCTAssertEqual(TransferSize.smaller.applied(to: .jpeg, cameraResizes: false), .original)
    }

    // MARK: The ledger

    /// A ledger written before there was a size choice has no "smaller" list. It must still load,
    /// and everything in it counts as an original (that's all the app could send then).
    func testALedgerFromBeforeTheChoiceStillDecodes() throws {
        let old = #"{"keys":["\#(key)"],"lastTransfer":{"X-M5":788000000}}"#
        let stored = try JSONDecoder().decode(TransferLedger.Stored.self, from: Data(old.utf8))
        XCTAssertEqual(stored.keys, [key])
        XCTAssertNil(stored.smaller)
        XCTAssertEqual(stored.copy(of: key), .original)
        XCTAssertNil(stored.newestSent, "the old wall-clock lastTransfer is dropped; the bound is worked out again from the keys")
    }

    func testASmallerCopyIsRememberedAsSmaller() {
        var stored = TransferLedger.Stored()
        XCTAssertNil(stored.copy(of: key))
        stored.insert(key, size: .smaller)
        XCTAssertEqual(stored.copy(of: key), .smaller)
        XCTAssertEqual(stored.keys, [key], "a smaller copy is still a copy (Remembered transfers counts it)")
    }

    func testSendingTheOriginalAfterTheSmallerCopyUpgradesIt() {
        var stored = TransferLedger.Stored()
        stored.insert(key, size: .smaller)
        stored.insert(key, size: .original)
        XCTAssertEqual(stored.copy(of: key), .original)
        XCTAssertEqual(stored.smaller, [])
    }

    func testSendingASmallerCopyNeverDowngradesAnOriginal() {
        var stored = TransferLedger.Stored()
        stored.insert(key, size: .original)
        stored.insert(key, size: .smaller)
        XCTAssertEqual(stored.copy(of: key), .original)
        XCTAssertNil(stored.smaller, "nothing to note when the original is already here")
    }

    func testWhichCopyIsHereSurvivesSavingAndLoading() throws {
        var stored = TransferLedger.Stored()
        stored.insert(key, size: .smaller)
        stored.insert("X-M5|DSCF0826.JPG|20261213T073900", size: .original)
        let loaded = try JSONDecoder().decode(TransferLedger.Stored.self, from: JSONEncoder().encode(stored))
        XCTAssertEqual(loaded.copy(of: key), .smaller)
        XCTAssertEqual(loaded.copy(of: "X-M5|DSCF0826.JPG|20261213T073900"), .original)
    }

    // MARK: Already on this iPhone?

    /// The point of remembering the size: a photo sent smaller must not count as on the iPhone
    /// when you ask for originals, or you could never get its original.
    func testASmallerCopyDoesNotCountWhenOriginalsAreWanted() {
        XCTAssertFalse(TransferSize.isOnIPhone(copy: .smaller, kind: .jpeg, wanted: .original, cameraResizes: true))
        XCTAssertTrue(TransferSize.isOnIPhone(copy: .smaller, kind: .jpeg, wanted: .smaller, cameraResizes: true))
    }

    func testAnOriginalCountsWhateverSizeIsWanted() {
        XCTAssertTrue(TransferSize.isOnIPhone(copy: .original, kind: .jpeg, wanted: .original, cameraResizes: true))
        XCTAssertTrue(TransferSize.isOnIPhone(copy: .original, kind: .jpeg, wanted: .smaller, cameraResizes: true))
        XCTAssertTrue(TransferSize.isOnIPhone(copy: .original, kind: .raw, wanted: .smaller, cameraResizes: true))
        XCTAssertFalse(TransferSize.isOnIPhone(copy: nil, kind: .jpeg, wanted: .smaller, cameraResizes: true))
    }

    /// Over the Wi-Fi menu connection "Smaller" would bring the original, so a smaller copy
    /// from an earlier Bluetooth session doesn't count there either.
    func testASmallerCopyDoesNotCountWhenTheCameraCantResize() {
        XCTAssertFalse(TransferSize.isOnIPhone(copy: .smaller, kind: .jpeg, wanted: .smaller, cameraResizes: false))
    }

    @MainActor
    func testSelectAllPicksPhotosThatOnlyHaveTheirSmallerCopyHere() {
        func item(_ n: UInt32, copy: TransferSize?, wanted: TransferSize) -> CameraItem {
            let object = CameraObject(handle: n, format: 0x3801, size: 167_936,
                                      filename: String(format: "DSCF%04d.JPG", n), dateString: "20261213T073500")
            var item = CameraItem(object: object)
            item.onIPhone = copy
            item.alreadyTransferred = TransferSize.isOnIPhone(copy: copy, kind: .jpeg, wanted: wanted, cameraResizes: true)
            return item
        }
        let originals = [item(1, copy: .original, wanted: .original), item(2, copy: .smaller, wanted: .original),
                         item(3, copy: nil, wanted: .original)]
        XCTAssertEqual(CameraLibrary.selectable(originals).map(\.id), [2, 3])
        let smaller = [item(1, copy: .original, wanted: .smaller), item(2, copy: .smaller, wanted: .smaller),
                       item(3, copy: nil, wanted: .smaller)]
        XCTAssertEqual(CameraLibrary.selectable(smaller).map(\.id), [3])
    }

    func testTheBetterCopyWins() {
        XCTAssertEqual(TransferSize.best(.smaller, .original), .original)
        XCTAssertEqual(TransferSize.best(nil, .smaller), .smaller)
        XCTAssertNil(TransferSize.best(nil, nil))
    }

    // MARK: The figures shown

    /// Numbers only for the camera they were measured on.
    func testFiguresAreOnlyShownForTheMeasuredCamera() {
        XCTAssertEqual(TransferSize.detail(.original, camera: "X-M5"), "26 MP · about 17 MB")
        XCTAssertTrue(TransferSize.detail(.smaller, camera: "X-M5").hasPrefix("6.5 MP"))
        XCTAssertFalse(TransferSize.detail(.smaller, camera: "X-T5").contains("MP"))
    }
}
