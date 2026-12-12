import SwiftUI
import UIKit

/// Darkslide's visual language: a darkroom contact sheet.
///
/// Photo paper for the background, film base for the photo strips, amber edge print
/// for frame numbers and star ratings, and a deep emulsion green for actions.
enum Theme {
    // MARK: Color

    /// Cool, slightly green-grey white, like fiber photo paper. Pure black in dark mode.
    static let paper = dynamic(light: 0xEEF0EC, dark: 0x000000)
    /// Raised surfaces sitting on the paper (filter pills, panels).
    static let sheet = dynamic(light: 0xF8F9F6, dark: 0x16181A)
    static let ink = dynamic(light: 0x1D2320, dark: 0xECEEEA)
    static let inkSoft = dynamic(light: 0x5E6762, dark: 0x9AA39E)
    static let hairline = dynamic(light: 0xD5D9D3, dark: 0x2A2E2C)
    /// Actions: the Transfer button, active filters, links.
    static let emulsion = dynamic(light: 0x2E6A4E, dark: 0x6DB08D)
    /// Film base behind the thumbnails.
    static let filmBase = dynamic(light: 0x221E1A, dark: 0x1C1915)
    /// Edge print on the film strip, also used for stars.
    static let edgePrint = Color(hex: 0xD9A441)
    static let alert = dynamic(light: 0xB4432F, dark: 0xE07A5F)

    // MARK: Type

    /// The camera's name and screen titles: New York, set large and light.
    static func display(_ size: CGFloat = 40) -> Font { .system(size: size, weight: .regular, design: .serif) }
    /// Frame numbers and file types printed along the film strip.
    static func edge(_ size: CGFloat = 13) -> Font { .custom("DINCondensed-Bold", size: size) }

    // MARK: Helpers

    private static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(UIColor { traits in
            UIColor(hex: traits.userInterfaceStyle == .dark ? dark : light)
        })
    }
}

extension UIColor {
    convenience init(hex: UInt32) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255,
                  green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255,
                  alpha: 1)
    }
}

extension Color {
    init(hex: UInt32) { self.init(uiColor: UIColor(hex: hex)) }
}

/// Stars as edge print: filled for the rating, nothing for the rest.
struct EdgeStars: View {
    let rating: Int
    var size: CGFloat = 9

    var body: some View {
        HStack(spacing: 1.5) {
            ForEach(0..<rating, id: \.self) { _ in
                Image(systemName: "star.fill").font(.system(size: size, weight: .bold))
            }
        }
        .foregroundStyle(Theme.edgePrint)
        .accessibilityLabel("\(rating) stars")
    }
}
