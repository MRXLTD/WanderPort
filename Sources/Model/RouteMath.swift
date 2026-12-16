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
                          transport: MKDirectionsTransportType?) async throws -> [CLLocationCoordinate2D] {
        guard waypoints.count >= 2 else { return waypoints }
        guard let transport else { return waypoints }

        var path: [CLLocationCoordinate2D] = []
        for (a, b) in zip(waypoints, waypoints.dropFirst()) {
            let req = MKDirections.Request()
            req.source = MKMapItem(placemark: MKPlacemark(coordinate: a))
            req.destination = MKMapItem(placemark: MKPlacemark(coordinate: b))
            req.transportType = transport
            let resp = try await MKDirections(request: req).calculate()
            guard let route = resp.routes.first else { path.append(contentsOf: [a, b]); continue }
            let poly = route.polyline
            var coords = [CLLocationCoordinate2D](repeating: .init(), count: poly.pointCount)
            poly.getCoordinates(&coords, range: NSRange(location: 0, length: poly.pointCount))
            if !path.isEmpty { coords = Array(coords.dropFirst()) }
            path.append(contentsOf: coords)
        }
        return path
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

/// Minimal GPX reader: trkpt, rtept and wpt elements, in document order.
final class GPXReader: NSObject, XMLParserDelegate {
    private var points: [CLLocationCoordinate2D] = []

    static func read(_ data: Data) -> [CLLocationCoordinate2D] {
        let r = GPXReader()
        let p = XMLParser(data: data)
        p.delegate = r
        p.parse()
        return r.points
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        guard ["trkpt", "rtept", "wpt"].contains(name),
              let lat = attributes["lat"].flatMap(Double.init),
              let lon = attributes["lon"].flatMap(Double.init) else { return }
        points.append(.init(latitude: lat, longitude: lon))
    }
}
