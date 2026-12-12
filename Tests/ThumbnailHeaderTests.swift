import ImageIO
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import Downlink

final class ThumbnailHeaderTests: XCTestCase {
    /// A 600×400 JPEG written by ImageIO with orientation 6 (portrait) and an embedded thumbnail.
    private func portraitJPEG() throws -> Data {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 400)).image { ctx in
            UIColor.red.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 300, height: 400))
            UIColor.blue.setFill(); ctx.fill(CGRect(x: 300, y: 0, width: 300, height: 400))
        }
        let out = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil))
        let props: [CFString: Any] = [
            kCGImagePropertyOrientation: 6,
            kCGImageDestinationEmbedThumbnail: true,
            kCGImageDestinationImageMaxPixelSize: 600,
        ]
        CGImageDestinationAddImage(dest, try XCTUnwrap(image.cgImage), props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }

    @MainActor
    func testReadsOrientationAndEmbeddedThumbnail() throws {
        let data = try portraitJPEG()
        guard case .done(let r) = RatingReader.parse(data) else { return XCTFail("not parsed") }
        XCTAssertEqual(r.orientation, 6)
        let range = try XCTUnwrap(r.thumbnail, "embedded thumbnail not found")
        let thumb = try XCTUnwrap(UIImage(data: data[range]), "thumbnail bytes aren't a JPEG")
        XCTAssertGreaterThan(thumb.size.width, thumb.size.height, "the stored thumbnail is sideways, like the sensor")
        let upright = CameraLibrary.upright(thumb, exifOrientation: r.orientation ?? 1)
        XCTAssertGreaterThan(upright.size.height, upright.size.width, "turned upright for display")
    }

    @MainActor
    func testGroupsByDayNewestFirst() {
        // Local wall-clock times, written the way the camera lists them (it may report UTC).
        let local = DateFormatter(), listed = DateFormatter()
        for f in [local, listed] { f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMdd'T'HHmmss" }
        local.timeZone = .current
        listed.timeZone = PTPDate.reportsUTC ? TimeZone(identifier: "UTC")! : .current
        func item(_ handle: UInt32, _ date: String) -> CameraItem {
            let shown = date.isEmpty ? date : local.date(from: date).map(listed.string(from:)) ?? date
            return CameraItem(object: CameraObject(handle: handle, format: 0x3801, size: 1, filename: "DSCF\(handle).JPG", dateString: shown))
        }
        let items = [item(5, "20261212T180000"), item(4, "20261212T090000"), item(3, "20261210T120000"), item(2, ""), item(1, "20261212T070000")]
        let groups = CameraLibrary.groupByDay(items)
        XCTAssertEqual(groups.map(\.items.count), [3, 1, 1])
        XCTAssertEqual(groups.first?.items.map(\.id), [5, 4, 1])
        XCTAssertNil(groups.last?.day, "undated files go last")
    }

    @MainActor
    func testSelectAllSkipsPhotosAlreadyOnThePhone() {
        var a = CameraItem(object: CameraObject(handle: 1, format: 0x3801, size: 1, filename: "A.JPG", dateString: ""))
        let b = CameraItem(object: CameraObject(handle: 2, format: 0x3801, size: 1, filename: "B.JPG", dateString: ""))
        a.alreadyTransferred = true
        XCTAssertEqual(CameraLibrary.selectable([a, b]).map(\.id), [2])
        XCTAssertEqual(CameraLibrary.selectable([a]).map(\.id), [1], "if every one is already on the phone, select them anyway")
    }

    // MARK: EXIF thumbnail and image size

    /// A Fujifilm-like header: IFD0 (orientation 8, Exif pointer) → IFD1 (JPEG thumbnail),
    /// Exif IFD with PixelX/YDimension 6240×4160. Offsets are relative to the TIFF header,
    /// which sits 12 bytes into the file (SOI + APP1 marker/length + "Exif\0\0").
    private func fujiLikeHeader(thumb: [UInt8], thumbLengthOverride: UInt32? = nil) -> Data {
        var tiff = Array("II".utf8) + le16(42) + le32(8)
        let ifd0 = 8, ifd0Size = 2 + 2 * 12 + 4
        let ifd1 = ifd0 + ifd0Size, ifd1Size = 2 + 2 * 12 + 4
        let exif = ifd1 + ifd1Size, exifSize = 2 + 2 * 12 + 4
        let thumbStart = exif + exifSize
        tiff += le16(2)
        tiff += le16(0x0112) + le16(3) + le32(1) + le16(8) + le16(0)            // Orientation = 8
        tiff += le16(0x8769) + le16(4) + le32(1) + le32(UInt32(exif))          // Exif IFD
        tiff += le32(UInt32(ifd1))                                             // next IFD = IFD1
        tiff += le16(2)
        tiff += le16(0x0201) + le16(4) + le32(1) + le32(UInt32(thumbStart))    // JPEGInterchangeFormat
        tiff += le16(0x0202) + le16(4) + le32(1) + le32(thumbLengthOverride ?? UInt32(thumb.count))
        tiff += le32(0)
        tiff += le16(2)
        tiff += le16(0xA002) + le16(4) + le32(1) + le32(6240)                  // PixelXDimension
        tiff += le16(0xA003) + le16(3) + le32(1) + le16(4160) + le16(0)        // PixelYDimension (SHORT)
        tiff += le32(0)
        XCTAssertEqual(tiff.count, thumbStart)
        tiff += thumb
        let app1 = Array("Exif\0\0".utf8) + tiff
        var jpeg: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE1] + be16(UInt16(app1.count + 2)) + app1
        jpeg += [0xFF, 0xDA, 0x00, 0x02]
        return Data(jpeg)
    }

    func testFindsIFD1ThumbnailRelativeToTIFFHeader() throws {
        let thumb = (0..<300).map { UInt8($0 % 251) }
        let data = fujiLikeHeader(thumb: thumb)
        guard case .done(let r) = RatingReader.parse(data) else { return XCTFail("not parsed") }
        let range = try XCTUnwrap(r.thumbnail)
        XCTAssertEqual(Array(data[range]), thumb, "range must point at the thumbnail bytes in the file")
        XCTAssertEqual(r.orientation, 8)
        XCTAssertEqual(r.pixelSize, CGSize(width: 6240, height: 4160))
    }

    func testIgnoresThumbnailRunningPastTheSegment() {
        let data = fujiLikeHeader(thumb: Array(repeating: 1, count: 300), thumbLengthOverride: 5000)
        guard case .done(let r) = RatingReader.parse(data) else { return XCTFail("not parsed") }
        XCTAssertNil(r.thumbnail)
    }

    /// Fujifilm's 160×120 thumbnail of a 3:2 photo has ~7 black rows top and bottom.
    @MainActor
    func testTrimsLetterboxBands() throws {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let banded = UIGraphicsImageRenderer(size: CGSize(width: 160, height: 120), format: format).image { ctx in
            UIColor.black.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 160, height: 120))
            UIColor.white.setFill(); ctx.fill(CGRect(x: 0, y: 6.67, width: 160, height: 106.67))
        }
        let cg = try XCTUnwrap(banded.cgImage)
        let trimmed = CameraLibrary.trimLetterbox(cg, imageSize: CGSize(width: 6240, height: 4160))
        XCTAssertEqual(trimmed.width, 160)
        XCTAssertLessThan(trimmed.height, 107)
        XCTAssertGreaterThan(trimmed.height, 100)
        XCTAssertFalse(hasDarkEdgeRow(trimmed), "no black band left")

        // Portrait-stored thumbnail (bands left and right) and no size: handled / untouched.
        XCTAssertEqual(CameraLibrary.trimLetterbox(cg, imageSize: nil).height, 120)
        XCTAssertEqual(CameraLibrary.trimLetterbox(cg, imageSize: CGSize(width: 4, height: 3)).height, 120)
        let sideways = CameraLibrary.trimLetterbox(cg, imageSize: CGSize(width: 4160, height: 6240))
        XCTAssertLessThan(sideways.width, 90)
        XCTAssertEqual(sideways.height, 120)
    }

    private func hasDarkEdgeRow(_ cg: CGImage) -> Bool {
        let w = cg.width, h = cg.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        func rowMean(_ y: Int) -> Int { (0..<w).reduce(0) { $0 + Int(px[(y * w + $1) * 4]) } / w }
        return rowMean(0) < 200 || rowMean(h - 1) < 200
    }

    // MARK: Remembered file details

    private func obj(_ handle: UInt32, _ name: String) -> CameraObject {
        CameraObject(handle: handle, format: 0x3801, size: UInt32(name.hashValue & 0xFFFF), filename: name, dateString: "20261212T120000")
    }

    /// Handles that are positions in the list (1...n): `files` in list order.
    private func card(_ files: [String]) -> [UInt32: CameraObject] {
        Dictionary(uniqueKeysWithValues: files.enumerated().map { (UInt32($0.offset + 1), obj(UInt32($0.offset + 1), $0.element)) })
    }

    private func check(remembered: [UInt32: CameraObject], camera: [UInt32: CameraObject]) async throws -> Bool {
        try await CameraLibrary.rememberedStillMatches(remembered, handles: camera.keys.sorted()) { camera[$0] }
    }

    // Field log 2026-12-12 23:52: the X-M5 lists every JPEG at a placeholder 167936 bytes
    // until a photo is opened full screen; that download leaves the camera listing real sizes.
    // The size changing made every photo look like a different file, and the scan restarted
    // over and over with nothing on screen.
    private func sized(_ o: CameraObject, _ size: UInt32) -> CameraObject {
        CameraObject(handle: o.handle, format: o.format, size: size, filename: o.filename, dateString: o.dateString)
    }

    func testReportedSizeIsNotPartOfAPhotosIdentity() {
        let listed = CameraObject(handle: 809, format: 0x3801, size: 167936, filename: "DSCF0775.JPG", dateString: "20261212T013300")
        let afterViewing = sized(listed, 2_808_866)
        XCTAssertTrue(listed.isSameFile(as: afterViewing))
        XCTAssertEqual(listed.stableKey, afterViewing.stableKey)

        let renamed = CameraObject(handle: 809, format: 0x3801, size: 167936, filename: "DSCF0776.JPG", dateString: "20261212T013300")
        let retimed = CameraObject(handle: 809, format: 0x3801, size: 167936, filename: "DSCF0775.JPG", dateString: "20261212T013301")
        let moved = CameraObject(handle: 810, format: 0x3801, size: 167936, filename: "DSCF0775.JPG", dateString: "20261212T013300")
        XCTAssertFalse(listed.isSameFile(as: renamed))
        XCTAssertFalse(listed.isSameFile(as: retimed))
        XCTAssertFalse(listed.isSameFile(as: moved))
    }

    @MainActor
    func testSpotCheckIgnoresAChangedSize() async throws {
        let before = card((1...40).map { String(format: "DSCF%04d.JPG", $0) })
        let camera = before.mapValues { sized($0, $0.size &+ 1_000_000) }
        let same = try await check(remembered: before, camera: camera)
        XCTAssertTrue(same)
    }

    func testStoredKeysWithASizeAreCarriedOver() {
        // Transfer history and ratings saved before the size left the key.
        XCTAssertEqual(CameraObject.keyWithoutSize("X-M5|DSCF0775.JPG|167936|20261212T013300"), "X-M5|DSCF0775.JPG|20261212T013300")
        XCTAssertEqual(CameraObject.keyWithoutSize("X-M5|DSCF0775.JPG|20261212T013300"), "X-M5|DSCF0775.JPG|20261212T013300")
        let listed = CameraObject(handle: 809, format: 0x3801, size: 167936, filename: "DSCF0775.JPG", dateString: "20261212T013300")
        XCTAssertEqual(CameraObject.keyWithoutSize("X-M5|DSCF0775.JPG|2808866|20261212T013300"), "X-M5|\(listed.stableKey)")
    }

    @MainActor
    func testSpotCheckCatchesRenumbering() async throws {
        let files = (1...900).map { String(format: "DSCF%04d.JPG", $0) }
        let before = card(files)
        let same = try await check(remembered: before, camera: before)
        XCTAssertTrue(same)

        // One photo deleted anywhere: everything after it moves down a handle.
        for deleted in [0, 1, 300, 777, 898] {
            var after = files; after.remove(at: deleted)
            let ok = try await check(remembered: before, camera: card(after))
            XCTAssertFalse(ok, "deleting #\(deleted) renumbers the rest")
        }
        // The very last one deleted: nothing else moved, and its handle is gone.
        let lastGone = try await check(remembered: before, camera: card(Array(files.dropLast())))
        XCTAssertTrue(lastGone)

        // A new photo put first in the list renumbers everything.
        let newFirst = try await check(remembered: before, camera: card(["DSCF0901.JPG"] + files))
        XCTAssertFalse(newFirst)

        // Another card with the same file names (different sizes and dates).
        let other = Dictionary(uniqueKeysWithValues: before.map { ($0.key, CameraObject(handle: $0.key, format: 0x3801, size: 1, filename: $0.value.filename, dateString: "20250101T000000")) })
        let otherCard = try await check(remembered: before, camera: other)
        XCTAssertFalse(otherCard)

        let nothing = try await check(remembered: [:], camera: before)
        XCTAssertTrue(nothing, "nothing remembered, nothing to distrust")
    }

    private func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8)] }
    private func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
    private func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * $0)) & 0xFF) } }
}
