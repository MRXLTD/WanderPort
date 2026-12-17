import Foundation
import CoreLocation
import MapKit

/// How a route is travelled. Street routing comes from Apple's directions service.
enum RouteStyle: String, CaseIterable, Identifiable, Codable {
    case drive = "Drive"
    case walk = "Walk"
    var id: String { rawValue }
    var transport: MKDirectionsTransportType { self == .drive ? .automobile : .walking }
    var defaultSpeed: Double { self == .drive ? 50 : 5 }
    var icon: String { self == .drive ? Symbol.carSide : Symbol.walk }
    /// Camera distance (m) while following playback, like a navigation app.
    var followDistance: Double { self == .drive ? 450 : 220 }
}

/// A named point on a route (start, stop or destination).
struct RouteStop: Codable, Hashable {
    var name: String
    var latitude: Double
    var longitude: Double
    init(name: String, _ c: CLLocationCoordinate2D) { self.name = name; latitude = c.latitude; longitude = c.longitude }
    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
}

/// A favourite route. `from == nil` means "start from wherever the phone is".
struct SavedRoute: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var from: RouteStop?
    var via: [RouteStop]
    var to: RouteStop
    var style: RouteStyle
    var speedKmh: Double
    var followLimits: Bool?    // nil in routes saved by older versions
    var trafficLights: Bool?
}

enum RoutesStore {
    private static let key = "savedRoutes"
    static func load() -> [SavedRoute] {
        guard let d = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([SavedRoute].self, from: d)) ?? []
    }
    static func save(_ routes: [SavedRoute]) {
        UserDefaults.standard.set(try? JSONEncoder().encode(routes), forKey: key)
    }
}

/// A one-shot instruction for the map camera. A new `id` means "apply this".
struct CameraCommand: Equatable {
    let id = UUID()
    var center: CLLocationCoordinate2D?
    var distance: Double = 900
    var heading: CLLocationDirection?
    var pitch: CGFloat = 0
    var duration: Double = 0.5
    var fit: [CLLocationCoordinate2D] = []   // non-empty: show all of these instead

    static func == (a: CameraCommand, b: CameraCommand) -> Bool { a.id == b.id }
}

/// Remembers the simulated and the last real location across launches.
/// A simulated location lasts until the phone restarts, so it is only restored within the same boot.
enum LocationMemory {
    private static var bootTime: TimeInterval { Date().timeIntervalSince1970 - ProcessInfo.processInfo.systemUptime }

    static func saveSimulated(_ c: CLLocationCoordinate2D?) {
        let d = UserDefaults.standard
        if let c {
            d.set([c.latitude, c.longitude, bootTime], forKey: "simulatedLocation")
        } else {
            d.removeObject(forKey: "simulatedLocation")
        }
    }

    static func loadSimulated() -> CLLocationCoordinate2D? {
        guard let a = UserDefaults.standard.array(forKey: "simulatedLocation") as? [Double], a.count == 3,
              abs(a[2] - bootTime) < 120 else { return nil }
        return .init(latitude: a[0], longitude: a[1])
    }

    static func saveReal(_ c: CLLocationCoordinate2D) {
        UserDefaults.standard.set([c.latitude, c.longitude], forKey: "realLocation")
    }

    static func loadReal() -> CLLocationCoordinate2D? {
        guard let a = UserDefaults.standard.array(forKey: "realLocation") as? [Double], a.count == 2 else { return nil }
        return .init(latitude: a[0], longitude: a[1])
    }
}

/// Foreground location updates: what iOS currently reports for this phone
/// (the simulated location while a simulation is active).
final class LocationTracker: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    var onUpdate: (@MainActor (CLLocationCoordinate2D) -> Void)?
    var onHeading: (@MainActor (Double) -> Void)?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = 5
    }

    func start() {
        if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() }
        manager.startUpdatingLocation()
    }

    /// Compass updates for the "phone facing" map.
    func startHeading() { manager.headingFilter = 2; manager.startUpdatingHeading() }
    func stopHeading() { manager.stopUpdatingHeading() }

    func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        let h = newHeading.trueHeading >= 0 ? newHeading.trueHeading : newHeading.magneticHeading
        Task { @MainActor in self.onHeading?(h) }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if manager.authorizationStatus == .authorizedWhenInUse || manager.authorizationStatus == .authorizedAlways {
            manager.startUpdatingLocation()
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let c = locations.last?.coordinate else { return }
        Task { @MainActor in self.onUpdate?(c) }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
}
