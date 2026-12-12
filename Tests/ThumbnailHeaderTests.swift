import ImageIO
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import Darkslide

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
        func item(_ handle: UInt32, _ date: String) -> CameraItem {
            CameraItem(object: CameraObject(handle: handle, format: 0x3801, size: 1, filename: "DSCF\(handle).JPG", dateString: date))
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
}
