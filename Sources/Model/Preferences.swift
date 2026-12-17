import SwiftUI
import UIKit

enum SpeedUnit: String, CaseIterable, Identifiable {
    case kmh = "km/h"
    case mph = "mph"
    var id: String { rawValue }
    /// km/h in one of this unit.
    var factor: Double { self == .kmh ? 1 : 1.609344 }
}

enum DistanceUnit: String, CaseIterable, Identifiable {
    case km = "Kilometres"
    case mi = "Miles"
    var id: String { rawValue }
}

enum Appearance: String, CaseIterable, Identifiable {
    case system = "System"
    case light = "Light"
    case dark = "Dark"
    var id: String { rawValue }
    var scheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// Formats speeds and distances in the units chosen in Preferences.
struct Units {
    var speedUnit: SpeedUnit
    var distanceUnit: DistanceUnit

    /// "50 km/h" / "31 mph"
    func speed(_ kmh: Double) -> String { "\(Int((kmh / speedUnit.factor).rounded())) \(speedUnit.rawValue)" }

    /// "350 m", "3.2 km" / "800 ft", "2.1 mi"
    func distance(_ metres: Double) -> String {
        switch distanceUnit {
        case .km:
            if metres < 1000 { return "\(Int(metres.rounded())) m" }
            return String(format: metres < 10_000 ? "%.1f km" : "%.0f km", metres / 1000)
        case .mi:
            let miles = metres / 1609.344
            if miles < 0.1 { return "\(Int((metres * 3.28084).rounded())) ft" }
            return String(format: miles < 10 ? "%.1f mi" : "%.0f mi", miles)
        }
    }
}

/// SF Symbols that may be missing on older iOS fall back to an older look-alike.
enum Symbol {
    static let carSide = UIImage(systemName: "car.side.fill") != nil ? "car.side.fill" : "car.fill"
    static let walk = "figure.walk"
    static let teleport = "mappin.and.ellipse"
}
