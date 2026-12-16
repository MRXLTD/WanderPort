import Foundation
import CoreLocation
import MapKit

enum RouteMath {
    static func distance(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> CLLocationDistance {
        CLLocation(latitude: a.latitude, longitude: a.longitude)
            .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
    }

    static func length(_ path: [CLLocationCoordinate2D]) -> CLLocationDistance {
        zip(path, path.dropFirst()).reduce(0) { $0 + distance($1.0, $1.1) }
    }

    static func interpolate(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D, _ t: Double) -> CLLocationCoordinate2D {
        .init(latitude: a.latitude + (b.latitude - a.latitude) * t,
              longitude: a.longitude + (b.longitude - a.longitude) * t)
    }

    /// Turns a waypoint list into a dense path, following streets when a transport type is given.
    static func buildPath(waypoints: [CLLocationCoordinate2D],
                          transport: MKDirectionsTransportType) async throws -> (path: [CLLocationCoordinate2D], eta: Double?) {
        guard waypoints.count >= 2 else { return (waypoints, nil) }

        var path: [CLLocationCoordinate2D] = []
        var eta: Double? = 0
        for (a, b) in zip(waypoints, waypoints.dropFirst()) {
            let req = MKDirections.Request()
            req.source = MKMapItem(placemark: MKPlacemark(coordinate: a))
            req.destination = MKMapItem(placemark: MKPlacemark(coordinate: b))
            req.transportType = transport
            let resp = try await MKDirections(request: req).calculate()
            guard let route = resp.routes.first else { path.append(contentsOf: [a, b]); eta = nil; continue }
            eta = eta.map { $0 + route.expectedTravelTime }
            let poly = route.polyline
            var coords = [CLLocationCoordinate2D](repeating: .init(), count: poly.pointCount)
            poly.getCoordinates(&coords, range: NSRange(location: 0, length: poly.pointCount))
            if !path.isEmpty { coords = Array(coords.dropFirst()) }
            path.append(contentsOf: coords)
        }
        return (path, eta)
    }

    /// Compass bearing from a to b, in degrees (0 = north).
    static func bearing(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> CLLocationDirection {
        let φ1 = a.latitude * .pi / 180, φ2 = b.latitude * .pi / 180
        let Δλ = (b.longitude - a.longitude) * .pi / 180
        let y = sin(Δλ) * cos(φ2)
        let x = cos(φ1) * sin(φ2) - sin(φ1) * cos(φ2) * cos(Δλ)
        return (atan2(y, x) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
    }

    /// Parses "lat, lon" (also "lat lon").
    static func parseCoordinate(_ text: String) -> CLLocationCoordinate2D? {
        let parts = text.replacingOccurrences(of: ",", with: " ")
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
            .compactMap { Double($0) }
        guard parts.count == 2, abs(parts[0]) <= 90, abs(parts[1]) <= 180 else { return nil }
        return .init(latitude: parts[0], longitude: parts[1])
    }
}
