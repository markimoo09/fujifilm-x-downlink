import SwiftUI
import UIKit

/// Graphite: a dark, quiet stage for the camera and the photos.
/// The camera photo is the hero; controls are Liquid Glass floating over content;
/// colour is reserved for photos, ratings and status.
enum Theme {
    // Surfaces
    static let base = Color.black
    static let graphite = Color(hex: 0x24262B)      // the light behind the camera
    static let raised = Color(hex: 0x141518)        // photo placeholders, fallback cards

    // Text
    static let text = Color.white
    static let secondary = Color.white.opacity(0.62)
    static let tertiary = Color.white.opacity(0.36)
    static let hairline = Color.white.opacity(0.10)

    // Signals
    static let star = Color(hex: 0xF2C766)
    static let live = Color(hex: 0x5DD28B)
    static let working = Color(hex: 0xF5B451)
    static let alert = Color(hex: 0xFF6A5C)

    /// Wide, engraved-looking type for the model name and figures, like the badge on a camera's top plate.
    static func model(_ size: CGFloat) -> Font { .system(size: size, weight: .semibold).width(.expanded) }
    static func figure(_ size: CGFloat, weight: Font.Weight = .medium) -> Font {
        .system(size: size, weight: weight).width(.expanded).monospacedDigit()
    }
}

/// Black with a soft graphite light from the top, so the camera looks lit on a stage.
struct Backdrop: View {
    var body: some View {
        BackdropFill().ignoresSafeArea()
    }
}

/// The backdrop's paint without the layout. Anything that starts at the top of the screen and
/// spans its width can wear it and match the backdrop exactly (the light is sized in points).
struct BackdropFill: View {
    var body: some View {
        ZStack {
            Theme.base
            RadialGradient(colors: [Theme.graphite, Theme.base], center: .init(x: 0.5, y: 0.0), startRadius: 0, endRadius: 560)
                .opacity(0.9)
        }
    }
}

extension View {
    /// Liquid Glass on iOS 26+, a thin material elsewhere.
    @ViewBuilder
    func glass<S: Shape>(in shape: S, interactive: Bool = false, tint: Color? = nil) -> some View {
        if #available(iOS 26.0, *) {
            let base: Glass = tint.map { Glass.regular.tint($0) } ?? .regular
            self.glassEffect(interactive ? base.interactive() : base, in: shape)
        } else {
            self
                .background(.ultraThinMaterial, in: shape)
                .background((tint ?? .clear).opacity(0.35), in: shape)
                .overlay(shape.stroke(Color.white.opacity(0.14), lineWidth: 0.5))
        }
    }
}

/// White capsule, black label: the one primary action on a screen.
struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(isEnabled ? Color.black : Theme.tertiary)
            .padding(.vertical, 17)
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity)
            .background {
                if isEnabled {
                    Capsule().fill(Color.white)
                } else {
                    Capsule().fill(Color.clear).glass(in: Capsule())
                }
            }
            .contentShape(Capsule())
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.9 : 1)
            .animation(.snappy(duration: 0.18), value: configuration.isPressed)
    }
}

/// The compact white capsule that floats over the photos: sized to its label, never a slab.
struct PillButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(isEnabled ? Color.black : Theme.secondary)
            .padding(.horizontal, 20)
            .frame(height: 44)
            .background {
                if isEnabled {
                    Capsule().fill(Color.white)
                        .shadow(color: .black.opacity(0.5), radius: 18, y: 6)
                } else {
                    Capsule().fill(Color.clear).glass(in: Capsule())
                }
            }
            .contentShape(Capsule())
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .animation(.snappy(duration: 0.18), value: configuration.isPressed)
            .animation(.smooth(duration: 0.3), value: isEnabled)
    }
}

/// Plain grey text, for the small "Cancel" under the loader.
struct QuietButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(Theme.tertiary)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.5 : 1)
    }
}

/// Small glass capsule for secondary actions.
struct GlassPillStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .glass(in: Capsule(), interactive: true)
            .contentShape(Capsule())
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.snappy(duration: 0.15), value: configuration.isPressed)
    }
}

struct Stars: View {
    let rating: Int
    var size: CGFloat = 9

    var body: some View {
        HStack(spacing: size * 0.18) {
            ForEach(0..<rating, id: \.self) { _ in
                Image(systemName: "star.fill").font(.system(size: size, weight: .semibold))
            }
        }
        .foregroundStyle(Theme.star)
        .accessibilityLabel("\(rating) stars")
    }
}

extension UIColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(uiColor: UIColor(hex: hex, alpha: opacity))
    }
}
