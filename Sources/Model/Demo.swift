import Foundation
import CoreLocation

/// Demo scenes for the README screenshots, taken in the iOS Simulator by CI
/// (`.github/workflows/screenshots.yml`). Started with the launch argument `-WPDemo <scene>`.
/// Nothing here talks to a device, and all places are public landmarks in London.
enum Demo {
    static let scene = UserDefaults.standard.string(forKey: "WPDemo")
    static var active: Bool { scene != nil }

    /// Tells the screenshot script the scene is set up (it waits for this file before shooting).
    static func markReady(_ scene: String) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("demo-ready.txt")
        try? scene.write(to: url, atomically: true, encoding: .utf8)
    }

    static let trafalgar = CLLocationCoordinate2D(latitude: 51.50803, longitude: -0.12804)
    static let towerBridge = CLLocationCoordinate2D(latitude: 51.50546, longitude: -0.07537)
    static let towerOfLondon = CLLocationCoordinate2D(latitude: 51.50812, longitude: -0.07595)
    static let buckingham = CLLocationCoordinate2D(latitude: 51.50136, longitude: -0.14189)
    static let hydePark = CLLocationCoordinate2D(latitude: 51.50727, longitude: -0.16573)
    static let londonEye = CLLocationCoordinate2D(latitude: 51.50330, longitude: -0.11953)
}

extension AppState {
    /// Sets the app up for one screenshot. Returns the sheet to open, if any.
    func startDemo(_ scene: String) async -> Sheet? {
        simulated = nil   // a location kept from the previous scene
        target = nil
        connection = .connected("16.7.10")
        signing.showDemo()
        deviceLocation = Demo.trafalgar
        realLocation = Demo.trafalgar
        places = [
            SavedPlace(name: "Tower Bridge", latitude: Demo.towerBridge.latitude, longitude: Demo.towerBridge.longitude),
            SavedPlace(name: "Buckingham Palace", latitude: Demo.buckingham.latitude, longitude: Demo.buckingham.longitude),
            SavedPlace(name: "Hyde Park", latitude: Demo.hydePark.latitude, longitude: Demo.hydePark.longitude),
        ]
        routes = [
            SavedRoute(name: "Morning walk", from: nil, via: [RouteStop(name: "London Eye", Demo.londonEye)],
                       to: RouteStop(name: "Buckingham Palace", Demo.buckingham), style: .walk, speedKmh: 5,
                       followLimits: nil, trafficLights: nil),
            SavedRoute(name: "To the Tower", from: nil, via: [],
                       to: RouteStop(name: "Tower of London", Demo.towerOfLondon), style: .drive, speedKmh: 50,
                       followLimits: true, trafficLights: true),
        ]

        switch scene {
        case "route", "driving":
            mode = .route
            routeStyle = .drive
            followLimits = true
            trafficLights = true
            routeTo = RouteStop(name: "Tower of London", Demo.towerOfLondon)
            await buildRoute()
            if scene == "driving" { demoDriving() }
            return nil
        case "favourites":
            simulated = Demo.towerBridge
            show(Demo.towerBridge, distance: 900, duration: 0)
            return .places
        case "settings":
            show(Demo.trafalgar, distance: 900, duration: 0)
            return .settings(nil)
        default: // "teleport"
            mode = .teleport
            drift = true
            target = Demo.towerBridge
            simulated = Demo.towerBridge
            deviceLocation = Demo.towerBridge
            show(Demo.towerBridge, distance: AppState.closeZoom * 2.4, duration: 0)
            flash("Location set", icon: Symbol.teleport)
            return nil
        }
    }

    /// A drive a third of the way along the built route, as if playing.
    private func demoDriving() {
        let route = path.count >= 2 ? path : routePoints
        let total = RouteMath.length(route)
        guard total > 0 else { return }
        let at = total * 0.34
        var walked = 0.0
        var here = route[0], heading = 0.0
        for (a, b) in zip(route, route.dropFirst()) {
            let d = RouteMath.distance(a, b)
            if walked + d >= at {
                here = RouteMath.interpolate(a, b, d > 0 ? (at - walked) / d : 0)
                heading = RouteMath.bearing(a, b)
                break
            }
            walked += d
        }
        isPlaying = true
        routeTotal = total
        travelled = at
        progress = at / total
        currentKmh = 47
        secondsLeft = (total - at) / (30 / 3.6)   // city average with lights and junctions
        simulated = here
        deviceLocation = here
        following = true
        camera = CameraCommand(center: here, distance: routeStyle.followDistance, heading: heading, pitch: 45, duration: 0)
        flash("Driving started", icon: Symbol.carSide)
    }
}
