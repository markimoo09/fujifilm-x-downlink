import UIKit

/// Known Fujifilm bodies and their cut-out product photos (App/Resources/Cameras).
struct CameraModel: Decodable, Identifiable, Hashable {
    let id: String
    let name: String
    let aliases: [String]
    let year: Int?
    let sensor: String?
    let image: String?
}

enum CameraCatalogue {
    static let all: [CameraModel] = {
        guard let url = Bundle.main.url(forResource: "catalogue", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let models = try? JSONDecoder().decode([CameraModel].self, from: data) else { return [] }
        return models
    }()

    /// Matches what a camera reports ("X-M5", "X-M5_1A2B", "FUJIFILM X100VI") to a model.
    /// The longest matching alias wins, so "X-T50" isn't mistaken for "X-T5".
    static func model(for reportedName: String) -> CameraModel? {
        var name = normalize(reportedName)
        if name.hasPrefix("FUJIFILM") { name.removeFirst("FUJIFILM".count) }
        guard !name.isEmpty else { return nil }
        var best: (model: CameraModel, length: Int)?
        for model in all {
            for alias in model.aliases + [model.name] {
                let a = normalize(alias)
                guard !a.isEmpty, name.hasPrefix(a) else { continue }
                // "XT5" must not match "XT50": the next character can't be a digit.
                let rest = name.dropFirst(a.count)
                if let next = rest.first, next.isNumber { continue }
                if a.count > (best?.length ?? 0) { best = (model, a.count) }
            }
        }
        return best?.model
    }

    private static var cache: [String: UIImage] = [:]

    static func image(for reportedName: String) -> UIImage? {
        guard var file = model(for: reportedName)?.image else { return nil }
        if file.lowercased().hasSuffix(".png") { file = String(file.dropLast(4)) }
        if let hit = cache[file] { return hit }
        guard let url = Bundle.main.url(forResource: file, withExtension: "png"),
              let image = UIImage(contentsOfFile: url.path) else { return nil }
        cache[file] = image
        return image
    }

    private static func normalize(_ s: String) -> String {
        s.uppercased().filter { $0.isLetter || $0.isNumber }
    }
}
