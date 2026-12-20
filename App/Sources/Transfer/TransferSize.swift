import Foundation

/// Which copy of a photo the camera sends: the file as shot, or the smaller copy it makes for
/// phones (Fujifilm's XApp calls this "Resize").
///
/// What the smaller copy is, measured on an X-M5 (firmware 1.30): a JPEG at half the width and
/// height (6240×4160 → 3120×2080, 26 → 6.5 MP), re-encoded at the camera's NORMAL quality (its
/// tables are about IJG quality 92–95; no blocking at 100%), keeping the camera's metadata
/// (capture time and time zone, lens, film simulation in the maker note, an XMP rating field).
/// About 2.8 MB instead of 17, and about 1.7 s over Wi-Fi instead of about 6. So it costs
/// resolution, not visible quality: plenty for a phone screen, not for cropping or printing.
enum TransferSize: String, CaseIterable, Identifiable, Sendable {
    case original
    case smaller

    var id: String { rawValue }

    var title: String { self == .original ? "Original" : "Smaller" }

    /// What the camera actually sends for a file of `kind` when this size is asked for.
    /// It only shrinks JPEGs (libfuji asks for the original of anything else), and only on the
    /// X App-style connection: the older Wi-Fi menu connection has no size switch.
    func applied(to kind: FileKind, cameraResizes: Bool) -> TransferSize {
        self == .smaller && kind == .jpeg && cameraResizes ? .smaller : .original
    }

    /// True when a copy of this size on the iPhone already gives you `wanted`: an original
    /// stands in for either, a smaller copy only for another smaller one.
    func covers(_ wanted: TransferSize) -> Bool { self == .original || wanted == .smaller }

    /// The better of two copies, or nil if there's neither.
    static func best(_ a: TransferSize?, _ b: TransferSize?) -> TransferSize? {
        if a == .original || b == .original { return .original }
        return a ?? b
    }

    /// Whether a photo counts as already on this iPhone for the next transfer: what's there
    /// (`copy`) is at least what the transfer would send it as. A photo that only has its
    /// smaller copy here doesn't count when you ask for originals, so it can be sent again.
    static func isOnIPhone(copy: TransferSize?, kind: FileKind, wanted: TransferSize, cameraResizes: Bool) -> Bool {
        guard let copy else { return false }
        return copy.covers(wanted.applied(to: kind, cameraResizes: cameraResizes))
    }

    /// The figures shown beside each choice. Only measured on an X-M5 (26 MP, L-size JPEGs);
    /// other bodies get a plain description instead of numbers nobody has checked.
    static func detail(_ size: TransferSize, camera: String) -> String {
        let measured = CameraCatalogue.model(for: camera)?.id == "x-m5"
        switch size {
        case .original: return measured ? "26 MP · about 17 MB" : "Full resolution, as shot"
        case .smaller: return measured ? "6.5 MP · about 3 MB · 3× faster" : "Resized by the camera · much faster"
        }
    }

    /// The kinds that always come as shot, for the note under the choice.
    static let alwaysOriginalNote = "RAW, HEIF and videos always come at full size."
}

extension ConnectionManager {
    /// The size picked for transfers, remembered between launches (stored as "downlink.fullSize",
    /// the switch it replaces, so an earlier choice carries over).
    var transferSize: TransferSize {
        get { fullSizeImages ? .original : .smaller }
        set { fullSizeImages = newValue == .original }
    }

    /// The camera can only make its smaller copies on the X App-style (Bluetooth) connection.
    var cameraResizes: Bool { method == .bluetooth }
}

extension TransferLedger.Stored {
    /// Notes that `key` now has a copy of `size` on this iPhone. An original is never
    /// downgraded: sending a smaller copy of a photo whose original is already here changes nothing.
    mutating func insert(_ key: String, size: TransferSize) {
        let hadOriginal = keys.contains(key) && smaller?.contains(key) != true
        keys.insert(key)
        if size == .smaller && !hadOriginal {
            smaller = (smaller ?? []).union([key])
        } else {
            smaller?.remove(key)
        }
    }

    /// Which copy of `key` is on this iPhone, or nil if none. Photos recorded before there was
    /// a choice were all originals.
    func copy(of key: String) -> TransferSize? {
        guard keys.contains(key) else { return nil }
        return smaller?.contains(key) == true ? .smaller : .original
    }
}
