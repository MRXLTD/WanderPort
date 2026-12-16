import SwiftUI
import UIKit

/// WanderPort brand colours (same as the app icon gradient).
extension UIColor {
    static let wpBlue = UIColor(red: 0x53 / 255, green: 0x95 / 255, blue: 0xFE / 255, alpha: 1)   // #5395FE
    static let wpIndigo = UIColor(red: 0x32 / 255, green: 0x13 / 255, blue: 0x88 / 255, alpha: 1) // #321388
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
            .frame(minHeight: 44)
            .background(Color.wpGradient, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.4)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
    }
}

extension ButtonStyle where Self == GradientButtonStyle {
    static var wpGradient: GradientButtonStyle { GradientButtonStyle() }
}

enum Theme {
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
