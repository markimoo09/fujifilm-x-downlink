import Foundation

enum FileKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case jpeg, heif, raw, video, other

    var id: String { rawValue }

    /// The kinds shown as filter chips.
    static let filterable: [FileKind] = [.jpeg, .heif, .raw, .video]

    var label: String {
        switch self {
        case .jpeg: return "JPEG"
        case .heif: return "HEIF"
        case .raw: return "RAW"
        case .video: return "Video"
        case .other: return "Other"
        }
    }

    init(filename: String, format: UInt16) {
        let ext = (filename as NSString).pathExtension.uppercased()
        switch ext {
        case "JPG", "JPEG": self = .jpeg
        case "HIF", "HEIF", "HEIC": self = .heif
        case "RAF": self = .raw
        case "MOV", "MP4": self = .video
        default:
            switch format {
            case 0x3801: self = .jpeg
            case 0x300D, 0xB982: self = .video
            case 0xB103: self = .raw
            default: self = .other
            }
        }
    }
}
