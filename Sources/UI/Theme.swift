import SwiftUI
import UIKit

/// WanderPort brand colours (same as the app icon gradient).
extension UIColor {
    static let wpBlue = UIColor(red: 0x21 / 255, green: 0x96 / 255, blue: 0xF3 / 255, alpha: 1)   // #2196F3
    static let wpIndigo = UIColor(red: 0x3C / 255, green: 0x0F / 255, blue: 0x8C / 255, alpha: 1) // #3C0F8C
}

extension Color {
    static let wpBlue = Color(uiColor: .wpBlue)
    static let wpIndigo = Color(uiColor: .wpIndigo)
    static let wpGradient = LinearGradient(colors: [.wpBlue, .wpIndigo],
                                           startPoint: .topLeading, endPoint: .bottomTrailing)
}

/// Primary action button: blue → indigo gradient, white label.
struct GradientButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .frame(height: Theme.buttonHeight)
            .background(Color.wpGradient, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.4)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
    }
}

/// A light blue button with blue text, beside a gradient one (Finish during a route).
struct TintedButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(Color.wpBlue)
            .padding(.horizontal, 14)
            .frame(height: Theme.buttonHeight)
            .background(Color.wpBlue.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.4)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
    }
}

/// A filled button in one colour.
struct SolidButtonStyle: ButtonStyle {
    var color: Color
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .frame(height: Theme.buttonHeight)
            .background(color, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.4)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
    }
}

/// A square icon button the same height as the main buttons (favourite, delete).
struct SquareButtonStyle: ButtonStyle {
    var tint: Color = .primary
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 18, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: Theme.buttonHeight, height: Theme.buttonHeight)
            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.35)
    }
}

extension ButtonStyle where Self == GradientButtonStyle {
    static var wpGradient: GradientButtonStyle { GradientButtonStyle() }
}

extension ButtonStyle where Self == TintedButtonStyle {
    static var tinted: TintedButtonStyle { TintedButtonStyle() }
}

extension ButtonStyle where Self == SolidButtonStyle {
    static func solid(_ color: Color) -> SolidButtonStyle { SolidButtonStyle(color: color) }
}

extension ButtonStyle where Self == SquareButtonStyle {
    static var square: SquareButtonStyle { SquareButtonStyle() }
    static func squareTinted(_ tint: Color) -> SquareButtonStyle { SquareButtonStyle(tint: tint) }
}

enum Theme {
    static let buttonHeight: CGFloat = 48

    /// UIKit controls SwiftUI doesn't let us colour directly.
    static func applyAppearance() {
        let seg = UISegmentedControl.appearance()
        seg.selectedSegmentTintColor = .wpBlue
        seg.setTitleTextAttributes([.foregroundColor: UIColor.white], for: .selected)
        seg.setTitleTextAttributes([.foregroundColor: UIColor.label], for: .normal)
        UISlider.appearance().minimumTrackTintColor = .wpBlue
        UISwitch.appearance().onTintColor = .wpBlue
    }
}
