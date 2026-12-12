import CoreGraphics
import Foundation

/// Reads the in-camera star rating (and capture date) from the first bytes of a JPEG,
/// so we only have to pull a small header off the camera instead of the whole photo.
///
/// Looks in three places, in this order:
/// 1. XMP `xmp:Rating` (what Lightroom and most cameras write)
/// 2. EXIF IFD0 tag 0x4746 "Rating"
/// 3. Fujifilm MakerNote tag 0x1431 "Rating"
enum RatingReader {
    struct Result: Equatable {
        /// 0 = unrated, 1...5 stars. nil if the header had no rating anywhere.
        var rating: Int?
        var captureDate: Date?
        /// EXIF orientation, 1...8 (1 = upright). nil if the header didn't say.
        var orientation: Int?
        /// Where the small JPEG thumbnail embedded in the EXIF header sits in the data.
        var thumbnail: Range<Int>?
        /// The full image's stored size (EXIF PixelX/YDimension, before orientation), if given.
        /// Fujifilm pads the 160×120 thumbnail of a 3:2 photo with black bands; this says
        /// how much of it is picture.
        var pixelSize: CGSize?
    }

    enum Outcome: Equatable {
        case done(Result)
        /// The metadata runs past the end of `data`; fetch at least this many bytes and retry.
        case needMoreBytes(Int)
        /// Not a JPEG we understand.
        case notJPEG
    }

    static func parse(_ data: Data) -> Outcome {
        let b = [UInt8](data)
        guard b.count >= 4, b[0] == 0xFF, b[1] == 0xD8 else { return .notJPEG }

        var xmpRating: Int?
        var exifRating: Int?
        var makerRating: Int?
        var date: Date?
        var orientation: Int?
        var thumbnail: Range<Int>?
        var pixelSize: CGSize?

        var i = 2
        var reachedImageData = false
        while i + 4 <= b.count {
            guard b[i] == 0xFF else { reachedImageData = true; break } // corrupt; stop looking
            let marker = b[i + 1]
            if marker == 0xD8 || (marker >= 0xD0 && marker <= 0xD7) || marker == 0x01 { i += 2; continue }
            if marker == 0xFF { i += 1; continue }
            if marker == 0xDA || marker == 0xD9 { reachedImageData = true; break } // no more metadata after this
            let length = Int(b[i + 2]) << 8 | Int(b[i + 3])
            // A length below 2 is corrupt (and would make an inverted range below).
            guard length >= 2 else { reachedImageData = true; break }
            let segStart = i + 4
            let segEnd = i + 2 + length
            if marker == 0xE1 {
                if segEnd > b.count { return .needMoreBytes(segEnd) }
                let seg = Array(b[segStart..<segEnd])
                if seg.starts(with: Array("Exif\0\0".utf8)) {
                    let tiff = Array(seg[6...])
                    let exif = parseTIFF(tiff)
                    exifRating = exif.rating ?? exifRating
                    makerRating = exif.makerRating ?? makerRating
                    date = exif.date ?? date
                    orientation = exif.orientation ?? orientation
                    pixelSize = exif.pixelSize ?? pixelSize
                    if let t = exif.thumbnail {
                        let base = segStart + 6 // the TIFF header's position in the file
                        thumbnail = (base + t.lowerBound)..<(base + t.upperBound)
                    }
                } else if seg.starts(with: Array("http://ns.adobe.com/xap/1.0/\0".utf8)) {
                    xmpRating = parseXMPRating(seg) ?? xmpRating
                }
            }
            i = segEnd
        }
        // The buffer ended while still inside the metadata, and no rating was found yet:
        // the rating may be in a later segment.
        if !reachedImageData && xmpRating == nil && exifRating == nil && makerRating == nil {
            return .needMoreBytes(max(b.count * 2, 65_536))
        }

        let rating = (xmpRating ?? exifRating ?? makerRating).map { min(max($0, 0), 5) }
        return .done(Result(rating: rating, captureDate: date, orientation: orientation,
                            thumbnail: thumbnail, pixelSize: pixelSize))
    }

    // MARK: XMP

    static func parseXMPRating(_ seg: [UInt8]) -> Int? {
        guard let text = String(bytes: seg, encoding: .utf8) ?? String(bytes: seg, encoding: .isoLatin1) else { return nil }
        // Attribute form: xmp:Rating="4"   Element form: <xmp:Rating>4</xmp:Rating>
        for pattern in [#"xmp:Rating\s*=\s*["'](-?\d+)["']"#, #"<xmp:Rating>\s*(-?\d+)\s*</xmp:Rating>"#] {
            if let r = text.range(of: pattern, options: .regularExpression) {
                let match = String(text[r])
                if let num = match.range(of: #"-?\d+"#, options: .regularExpression) {
                    return Int(match[num])
                }
            }
        }
        return nil
    }

    // MARK: EXIF / TIFF

    struct TIFFResult { var rating: Int?; var makerRating: Int?; var date: Date?; var orientation: Int?; var thumbnail: Range<Int>?; var pixelSize: CGSize? }

    static func parseTIFF(_ t: [UInt8]) -> TIFFResult {
        var out = TIFFResult()
        guard t.count >= 8 else { return out }
        let little: Bool
        if t[0] == 0x49 && t[1] == 0x49 { little = true } else if t[0] == 0x4D && t[1] == 0x4D { little = false } else { return out }
        let r = ByteReader(bytes: t, little: little)
        guard let ifd0 = r.u32(4) else { return out }

        var exifIFD: Int?
        r.forEachEntry(ifd: Int(ifd0)) { tag, type, count, valueOffset in
            switch tag {
            case 0x4746: out.rating = r.intValue(type: type, count: count, at: valueOffset)
            case 0x0112:
                if let o = r.intValue(type: type, count: count, at: valueOffset), (1...8).contains(o) { out.orientation = o }
            case 0x8769: exifIFD = r.intValue(type: type, count: count, at: valueOffset)
            default: break
            }
        }

        // IFD1 follows IFD0 and describes the embedded thumbnail (offsets relative to the TIFF header).
        if let n = r.u16(Int(ifd0)), let next = r.u32(Int(ifd0) + 2 + Int(n) * 12), next > 0 {
            var start: Int?, length: Int?
            r.forEachEntry(ifd: Int(next)) { tag, type, count, valueOffset in
                if tag == 0x0201 { start = r.intValue(type: type, count: count, at: valueOffset) }
                if tag == 0x0202 { length = r.intValue(type: type, count: count, at: valueOffset) }
            }
            if let start, let length, start > 0, length > 100, start + length <= t.count {
                out.thumbnail = start..<(start + length)
            }
        }

        if let exifIFD {
            var width: Int?, height: Int?
            r.forEachEntry(ifd: exifIFD) { tag, type, count, valueOffset in
                switch tag {
                case 0xA002: width = r.intValue(type: type, count: count, at: valueOffset)
                case 0xA003: height = r.intValue(type: type, count: count, at: valueOffset)
                case 0x9003: // DateTimeOriginal
                    if let s = r.ascii(type: type, count: count, at: valueOffset) { out.date = exifDate(s) }
                case 0x927C: // MakerNote
                    let start = r.dataOffset(type: type, count: count, at: valueOffset)
                    if let start { out.makerRating = parseFujiMakerNote(t, start: start, length: Int(count)) }
                default: break
                }
            }
            if let width, let height, width > 0, height > 0 { out.pixelSize = CGSize(width: width, height: height) }
        }
        return out
    }

    /// Fujifilm maker notes: "FUJIFILM" + LE u32 offset to an IFD; offsets are relative
    /// to the start of the maker note and always little-endian.
    static func parseFujiMakerNote(_ t: [UInt8], start: Int, length: Int) -> Int? {
        guard start + 12 <= t.count else { return nil }
        guard Array(t[start..<start + 8]) == Array("FUJIFILM".utf8) else { return nil }
        let end = min(t.count, start + length)
        let note = Array(t[start..<end])
        let r = ByteReader(bytes: note, little: true)
        guard let ifd = r.u32(8) else { return nil }
        var rating: Int?
        r.forEachEntry(ifd: Int(ifd)) { tag, type, count, valueOffset in
            if tag == 0x1431 { rating = r.intValue(type: type, count: count, at: valueOffset) }
        }
        return rating
    }

    private static let exifFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return f
    }()

    static func exifDate(_ s: String) -> Date? { exifFormatter.date(from: String(s.prefix(19))) }
}

/// Minimal bounds-checked TIFF reader.
private struct ByteReader {
    let bytes: [UInt8]
    let little: Bool

    func u16(_ o: Int) -> UInt16? {
        guard o >= 0, o + 2 <= bytes.count else { return nil }
        return little ? UInt16(bytes[o]) | UInt16(bytes[o + 1]) << 8 : UInt16(bytes[o]) << 8 | UInt16(bytes[o + 1])
    }

    func u32(_ o: Int) -> UInt32? {
        guard o >= 0, o + 4 <= bytes.count else { return nil }
        let a = UInt32(bytes[o]), b = UInt32(bytes[o + 1]), c = UInt32(bytes[o + 2]), d = UInt32(bytes[o + 3])
        return little ? a | b << 8 | c << 16 | d << 24 : a << 24 | b << 16 | c << 8 | d
    }

    /// Calls `body(tag, type, count, entryValueFieldOffset)` for each entry in an IFD.
    func forEachEntry(ifd: Int, _ body: (UInt16, UInt16, UInt32, Int) -> Void) {
        guard let n = u16(ifd), n < 1000 else { return }
        for k in 0..<Int(n) {
            let e = ifd + 2 + k * 12
            guard let tag = u16(e), let type = u16(e + 2), let count = u32(e + 4), e + 12 <= bytes.count else { return }
            body(tag, type, count, e + 8)
        }
    }

    static func typeSize(_ type: UInt16) -> Int {
        switch type {
        case 1, 2, 6, 7: return 1
        case 3, 8: return 2
        case 4, 9, 11: return 4
        case 5, 10, 12: return 8
        default: return 1
        }
    }

    /// Where the value lives: inline in the entry if it fits in 4 bytes, else at the stored offset.
    func dataOffset(type: UInt16, count: UInt32, at field: Int) -> Int? {
        let size = ByteReader.typeSize(type) * Int(count)
        if size <= 4 { return field }
        guard let off = u32(field) else { return nil }
        return Int(off)
    }

    func intValue(type: UInt16, count: UInt32, at field: Int) -> Int? {
        switch type {
        case 3: return u16(field).map { Int($0) }
        case 8: return u16(field).map { Int(Int16(bitPattern: $0)) }
        case 4: return u32(field).map { Int($0) }
        case 9: return u32(field).map { Int(Int32(bitPattern: $0)) }
        case 1, 7: return field < bytes.count ? Int(bytes[field]) : nil
        default: return nil
        }
    }

    func ascii(type: UInt16, count: UInt32, at field: Int) -> String? {
        guard type == 2, let start = dataOffset(type: type, count: count, at: field) else { return nil }
        let end = min(bytes.count, start + Int(count))
        guard start < end else { return nil }
        let slice = bytes[start..<end].prefix { $0 != 0 }
        return String(bytes: slice, encoding: .ascii)
    }
}
