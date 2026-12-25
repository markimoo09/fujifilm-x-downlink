import XCTest
@testable import Downlink

final class RatingReaderTests: XCTestCase {
    private func fixture(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: nil))
        return try Data(contentsOf: url)
    }

    func testReadsXMPRating() throws {
        guard case .done(let r) = RatingReader.parse(try fixture("rated-xmp-5.jpg")) else { return XCTFail("not parsed") }
        XCTAssertEqual(r.rating, 5)
        XCTAssertNotNil(r.captureDate)
    }

    func testReadsEXIFRating() throws {
        guard case .done(let r) = RatingReader.parse(try fixture("rated-exif-3.jpg")) else { return XCTFail("not parsed") }
        XCTAssertEqual(r.rating, 3)
    }

    func testUnratedPhotoHasNoRating() throws {
        guard case .done(let r) = RatingReader.parse(try fixture("unrated.jpg")) else { return XCTFail("not parsed") }
        XCTAssertNil(r.rating)
    }

    func testTruncatedHeaderAsksForMore() throws {
        let full = try fixture("rated-xmp-5.jpg")
        // Cut inside the first APP1 segment.
        let outcome = RatingReader.parse(full.prefix(40))
        guard case .needMoreBytes(let n) = outcome else { return XCTFail("expected needMoreBytes, got \(outcome)") }
        XCTAssertGreaterThan(n, 40)
    }

    func testNotAJPEG() {
        XCTAssertEqual(RatingReader.parse(Data([0x00, 0x01, 0x02, 0x03])), .notJPEG)
    }

    /// Builds a JPEG whose only rating is in a Fujifilm MakerNote (tag 0x1431).
    func testReadsFujiMakerNoteRating() {
        var note = Array("FUJIFILM".utf8) + le32(12)          // header + offset to IFD
        note += le16(1)                                        // 1 entry
        note += le16(0x1431) + le16(4) + le32(1) + le32(4)     // Rating LONG = 4
        note += le32(0)                                        // next IFD

        // TIFF (little-endian): IFD0 with ExifIFD pointer; ExifIFD with MakerNote.
        var tiff = Array("II".utf8) + le16(42) + le32(8)
        let ifd0Size = 2 + 12 + 4
        let exifIFDOffset = 8 + ifd0Size
        tiff += le16(1) + le16(0x8769) + le16(4) + le32(1) + le32(UInt32(exifIFDOffset)) + le32(0)
        let exifIFDSize = 2 + 12 + 4
        let makerOffset = exifIFDOffset + exifIFDSize
        tiff += le16(1) + le16(0x927C) + le16(7) + le32(UInt32(note.count)) + le32(UInt32(makerOffset)) + le32(0)
        tiff += note

        let app1 = Array("Exif\0\0".utf8) + tiff
        var jpeg: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE1]
        jpeg += be16(UInt16(app1.count + 2)) + app1
        jpeg += [0xFF, 0xDA, 0x00, 0x02] // start of scan

        guard case .done(let r) = RatingReader.parse(Data(jpeg)) else { return XCTFail("not parsed") }
        XCTAssertEqual(r.rating, 4)
    }

    private func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8)] }
    private func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
    private func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * $0)) & 0xFF) } }
}

final class PhotoFilterTests: XCTestCase {
    private let cal = Calendar(identifier: .gregorian)
    private func date(_ s: String) -> Date { RatingReader.exifDate(s)! }

    func testEmptyRatingsMeansAny() {
        let f = PhotoFilter(ratings: [], kinds: [.jpeg], date: .any)
        XCTAssertEqual(f.matchesRating(nil), true)
        XCTAssertEqual(f.matchesRating(0), true)
    }

    func testRatingSelection() {
        let f = PhotoFilter(ratings: [4, 5], kinds: [], date: .any)
        XCTAssertEqual(f.matchesRating(5), true)
        XCTAssertEqual(f.matchesRating(3), false)
        XCTAssertNil(f.matchesRating(nil), "unknown until the header is read")
        XCTAssertEqual(f.ratingSummary, "4 and up")
        XCTAssertEqual(PhotoFilter(ratings: [5], kinds: [], date: .any).ratingSummary, "5")
        XCTAssertEqual(PhotoFilter(ratings: [0, 3], kinds: [], date: .any).ratingSummary, "Unrated, 3")
    }

    func testKinds() {
        let f = PhotoFilter(ratings: [], kinds: [.jpeg], date: .any)
        XCTAssertTrue(f.matchesKind(.jpeg))
        XCTAssertFalse(f.matchesKind(.raw))
        XCTAssertTrue(PhotoFilter(ratings: [], kinds: [], date: .any).matchesKind(.video))
    }

    func testDateRangeIncludesWholeLastDay() {
        let f = PhotoFilter(ratings: [], kinds: [], date: .range(from: date("2026:12:10 00:00:00"), to: date("2026:12:11 00:00:00")))
        XCTAssertTrue(f.matchesDate(date("2026:12:11 23:59:00"), lastTransfer: nil, calendar: cal))
        XCTAssertFalse(f.matchesDate(date("2026:12:12 00:00:01"), lastTransfer: nil, calendar: cal))
        XCTAssertFalse(f.matchesDate(date("2026:12:09 23:00:00"), lastTransfer: nil, calendar: cal))
    }

    func testSinceLastTransfer() {
        let f = PhotoFilter(ratings: [], kinds: [], date: .sinceLastTransfer)
        let last = date("2026:12:11 12:00:00")
        XCTAssertTrue(f.matchesDate(date("2026:12:11 12:30:00"), lastTransfer: last))
        XCTAssertFalse(f.matchesDate(date("2026:12:11 11:00:00"), lastTransfer: last))
        XCTAssertTrue(f.matchesDate(date("2026:12:01 11:00:00"), lastTransfer: nil), "never transferred: everything is new")
    }

    func testFileKindFromName() {
        XCTAssertEqual(FileKind(filename: "DSCF0001.JPG", format: 0), .jpeg)
        XCTAssertEqual(FileKind(filename: "DSCF0001.RAF", format: 0), .raw)
        XCTAssertEqual(FileKind(filename: "DSCF0001.HIF", format: 0), .heif)
        XCTAssertEqual(FileKind(filename: "DSCF0001.MOV", format: 0), .video)
    }

    func testPTPDateLocal() {
        let d = PTPDate.parse("20261212T153000.0", utc: false)
        XCTAssertEqual(d, date("2026:12:12 15:30:00"))
    }

    /// The X-M5 lists DSCF0715 as 20261212T013300; its EXIF says 09:33:00 at +08:00.
    /// Dates are parsed by hand for speed; they come out as DateFormatter read them.
    func testPTPDateMatchesDateFormatter() {
        for utc in [true, false] {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = utc ? TimeZone(identifier: "UTC")! : .current
            f.dateFormat = "yyyyMMdd'T'HHmmss"
            // Every 9 days and a bit from 1999 to 2049: month ends, leap days, all hours.
            for step in 0..<2000 {
                let text = f.string(from: Date(timeIntervalSince1970: 920_000_000 + Double(step) * 789_123))
                XCTAssertEqual(PTPDate.parse(text, utc: utc), f.date(from: text), text)
            }
            for text in ["20240229T000000", "20000229T235959", "20261231T235959"] {
                XCTAssertEqual(PTPDate.parse(text, utc: utc), f.date(from: text), text)
            }
        }
        for bad in ["", "20261212", "20261212T0133", "20260229T000000", "19000229T000000", "20261301T000000",
                    "20261200T000000", "00000000T000000", "20261212T240000", "20261212 013300", "2026-12-12T0133"] {
            XCTAssertNil(PTPDate.parse(bad, utc: true), bad)
        }
    }

    func testPTPDateUTC() {
        let d = PTPDate.parse("20261212T013300", utc: true)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        XCTAssertEqual(d, cal.date(from: DateComponents(year: 2026, month: 12, day: 12, hour: 9, minute: 33)))
    }
}
