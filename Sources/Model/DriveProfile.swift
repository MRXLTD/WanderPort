import Foundation
import CoreLocation

/// How fast to travel at each point of a route, plus where to wait at red lights.
/// Speeds are smoothed so the car accelerates and brakes gradually.
struct DriveProfile {
    struct Stop { var at: Double; var seconds: Double }

    let points: [CLLocationCoordinate2D]
    let cumulative: [Double]     // metres from the start at each point
    let speeds: [Double]         // m/s at each point
    let timeAt: [Double]         // driving seconds from the start at each point (stops excluded)
    let stops: [Stop]            // sorted by distance
    let builtKmh: Double?        // set: fixed-speed profile built for this speed (scales with the slider)
    let usedRoadData: Bool       // speed limits / traffic lights came from OpenStreetMap

    var total: Double { cumulative.last ?? 0 }

    private func index(at d: Double) -> Int {
        var lo = 0, hi = cumulative.count - 1
        while hi - lo > 1 { let m = (lo + hi) / 2; if cumulative[m] <= d { lo = m } else { hi = m } }
        return min(lo, max(cumulative.count - 2, 0))
    }

    func position(at d: Double) -> (CLLocationCoordinate2D, CLLocationDirection) {
        guard points.count >= 2 else { return (points.first ?? .init(), 0) }
        let i = index(at: d)
        let len = cumulative[i + 1] - cumulative[i]
        let t = len > 0 ? min(max((d - cumulative[i]) / len, 0), 1) : 1
        return (RouteMath.interpolate(points[i], points[i + 1], t), RouteMath.bearing(points[i], points[i + 1]))
    }

    /// Speed (m/s) at distance d, for a fixed-speed profile scaled to the current slider value.
    func speed(at d: Double, currentKmh: Double) -> Double {
        guard points.count >= 2 else { return 0 }
        let i = index(at: d)
        let len = cumulative[i + 1] - cumulative[i]
        let t = len > 0 ? min(max((d - cumulative[i]) / len, 0), 1) : 1
        let v2 = speeds[i] * speeds[i] + (speeds[i + 1] * speeds[i + 1] - speeds[i] * speeds[i]) * t
        return sqrt(max(v2, 0)) * scale(currentKmh)
    }

    func drivingSecondsLeft(from d: Double, currentKmh: Double) -> Double {
        guard points.count >= 2 else { return 0 }
        let i = index(at: d)
        let len = cumulative[i + 1] - cumulative[i]
        let t = len > 0 ? min(max((d - cumulative[i]) / len, 0), 1) : 1
        let now = timeAt[i] + (timeAt[i + 1] - timeAt[i]) * t
        return max((timeAt.last ?? 0) - now, 0) / scale(currentKmh)
    }

    private func scale(_ kmh: Double) -> Double {
        guard let b = builtKmh, b > 0 else { return 1 }
        return max(kmh, 0.5) / b
    }
}

enum DriveProfileBuilder {
    static let accel = 2.0      // m/s², gentle acceleration
    static let brake = 2.5      // m/s², comfortable braking
    static let stopChance = 0.5 // share of traffic lights that are red when you arrive

    /// - Parameters:
    ///   - limits: follow posted speed limits (OpenStreetMap) instead of `fixedKmh`.
    ///   - lights: wait at some traffic lights along the way.
    ///   - fallbackKmh: average speed to use where no limit is known (Apple's estimate when available).
    @MainActor static func make(route: [CLLocationCoordinate2D], drive: Bool, fixedKmh: Double,
                     limits: Bool, lights: Bool, fallbackKmh: Double?,
                     log: (String) -> Void) async -> DriveProfile {
        let fixed = fixedKmh / 3.6
        // Walking, or driving at a set speed without lights: constant speed, as before.
        guard drive, route.count >= 2 else {
            return constant(route, fixed, builtKmh: fixedKmh)
        }

        var road: OSMRoadData?
        if limits || lights {
            do {
                road = try await OSMRoadData.fetch(along: route)
                log("Road data: \(road!.ways.count) roads, \(road!.signals.count) traffic lights.")
            } catch {
                log("Road data unavailable (\(error.localizedDescription)); using estimates.")
            }
        }

        // 1. Densify to ≤20 m pieces so speed can change along long straight segments.
        var pts: [CLLocationCoordinate2D] = [route[0]]
        var isCorner: [Double?] = [nil]   // corner speed limit at original vertices
        var pieceLimit: [Double] = []     // m/s for the piece ending at each new point
        let defaultLimit = (fallbackKmh ?? 50) / 3.6
        let index = road.map { RoadIndex($0) }
        for i in 0..<(route.count - 1) {
            let a = route[i], b = route[i + 1]
            let d = RouteMath.distance(a, b)
            var limit = fixed
            if limits {
                let mid = RouteMath.interpolate(a, b, 0.5)
                limit = (index?.limitKmh(near: mid, bearing: RouteMath.bearing(a, b)).map { $0 / 3.6 }) ?? (pieceLimit.last ?? defaultLimit)
            }
            let n = max(Int(ceil(d / 20)), 1)
            for k in 1...n {
                pts.append(RouteMath.interpolate(a, b, Double(k) / Double(n)))
                pieceLimit.append(limit)
                isCorner.append(nil)
            }
            if limits, i + 2 < route.count {
                let turn = angle(RouteMath.bearing(a, b), RouteMath.bearing(b, route[i + 2]))
                if RouteMath.distance(b, route[i + 2]) > 3 {
                    if turn > 100 { isCorner[isCorner.count - 1] = 15 / 3.6 }
                    else if turn > 60 { isCorner[isCorner.count - 1] = 22 / 3.6 }
                    else if turn > 35 { isCorner[isCorner.count - 1] = 35 / 3.6 }
                }
            }
        }
        var cum: [Double] = [0]
        for (a, b) in zip(pts, pts.dropFirst()) { cum.append(cum.last! + RouteMath.distance(a, b)) }
        let total = cum.last!

        // 2. Red lights: real signal positions when known, otherwise sharp turns (junctions).
        var stops: [DriveProfile.Stop] = []
        if lights {
            var candidates: [Double] = []
            if let road, !road.signals.isEmpty {
                for s in road.signals {
                    if let at = project(s, onto: pts, cum: cum, within: 20) { candidates.append(at) }
                }
            } else {
                for (i, c) in isCorner.enumerated() where c != nil && c! <= 22 / 3.6 { candidates.append(cum[i]) }
                if !limits {   // corners weren't computed: find junction turns now
                    for i in 1..<(route.count - 1) where angle(RouteMath.bearing(route[i - 1], route[i]),
                                                               RouteMath.bearing(route[i], route[i + 1])) > 60 {
                        if let at = project(route[i], onto: pts, cum: cum, within: 5) { candidates.append(at) }
                    }
                }
            }
            candidates.sort()
            var last = -1000.0
            for at in candidates where at - last > 60 && at > 30 && at < total - 30 {
                last = at   // signals of one junction count once
                if Double.random(in: 0..<1) < stopChance {
                    stops.append(.init(at: at, seconds: Double.random(in: 8...45).rounded()))
                }
            }
            log("Traffic lights on route: \(stops.count) red.")
        }

        // 3. Target speed at each point, then acceleration/braking limits.
        var v = [Double](repeating: 0, count: pts.count)
        for i in 0..<pts.count {
            let before = i > 0 ? pieceLimit[i - 1] : pieceLimit[0]
            let after = i < pieceLimit.count ? pieceLimit[i] : pieceLimit[pieceLimit.count - 1]
            v[i] = min(before, after, isCorner[i] ?? .infinity)
        }
        v[0] = 0; v[v.count - 1] = 0
        for s in stops {
            var lo = 0, hi = cum.count - 1
            while hi - lo > 1 { let m = (lo + hi) / 2; if cum[m] <= s.at { lo = m } else { hi = m } }
            let i = (s.at - cum[lo] < cum[hi] - s.at) ? lo : hi
            v[i] = 0
        }
        for i in 1..<v.count { v[i] = min(v[i], sqrt(v[i - 1] * v[i - 1] + 2 * accel * (cum[i] - cum[i - 1]))) }
        for i in stride(from: v.count - 2, through: 0, by: -1) {
            v[i] = min(v[i], sqrt(v[i + 1] * v[i + 1] + 2 * brake * (cum[i + 1] - cum[i])))
        }

        var t: [Double] = [0]
        for i in 1..<v.count {
            let avg = max((v[i - 1] + v[i]) / 2, 1.0)
            t.append(t.last! + (cum[i] - cum[i - 1]) / avg)
        }
        // Snap stops onto the exact points that have speed 0.
        stops = stops.map { s in
            var best = 0
            for i in 0..<cum.count where v[i] == 0 && abs(cum[i] - s.at) < abs(cum[best] - s.at) { best = i }
            return .init(at: cum[best], seconds: s.seconds)
        }
        return DriveProfile(points: pts, cumulative: cum, speeds: v, timeAt: t, stops: stops,
                            builtKmh: limits ? nil : fixedKmh, usedRoadData: road != nil)
    }

    private static func constant(_ route: [CLLocationCoordinate2D], _ v: Double, builtKmh: Double) -> DriveProfile {
        var cum: [Double] = [0]
        for (a, b) in zip(route, route.dropFirst()) { cum.append(cum.last! + RouteMath.distance(a, b)) }
        let t = cum.map { $0 / max(v, 0.1) }
        return DriveProfile(points: route, cumulative: cum, speeds: .init(repeating: v, count: route.count),
                            timeAt: t, stops: [], builtKmh: builtKmh, usedRoadData: false)
    }

    private static func angle(_ a: Double, _ b: Double) -> Double {
        let d = abs(a - b).truncatingRemainder(dividingBy: 360)
        return d > 180 ? 360 - d : d
    }

    /// Distance along the path of the point nearest to `p`, if it's within `within` metres.
    private static func project(_ p: CLLocationCoordinate2D, onto pts: [CLLocationCoordinate2D],
                                cum: [Double], within: Double) -> Double? {
        var best: (Double, Double)?
        for i in 0..<(pts.count - 1) {
            let (dist, t) = Geo.pointToSegment(p, pts[i], pts[i + 1])
            if dist <= within, best == nil || dist < best!.0 {
                best = (dist, cum[i] + (cum[i + 1] - cum[i]) * t)
            }
        }
        return best?.1
    }
}

// MARK: - OpenStreetMap road data (speed limits and traffic signals) via the Overpass API

struct OSMRoadData {
    struct Way { var limitKmh: Double; var geometry: [CLLocationCoordinate2D]; var oneway: Bool }
    var ways: [Way]
    var signals: [CLLocationCoordinate2D]

    static let endpoint = URL(string: "https://overpass-api.de/api/interpreter")!

    /// Downloads the roads and traffic signals within a few metres of the route.
    static func fetch(along route: [CLLocationCoordinate2D]) async throws -> OSMRoadData {
        let length = RouteMath.length(route)
        let spacing = max(120, length / 250)
        var samples: [CLLocationCoordinate2D] = [route[0]]
        var since = 0.0
        for (a, b) in zip(route, route.dropFirst()) {
            since += RouteMath.distance(a, b)
            if since >= spacing { samples.append(b); since = 0 }
        }
        if let l = route.last { samples.append(l) }
        let line = samples.map { String(format: "%.6f,%.6f", $0.latitude, $0.longitude) }.joined(separator: ",")
        let roads = "motorway|trunk|primary|secondary|tertiary|unclassified|residential|living_street|road|motorway_link|trunk_link|primary_link|secondary_link|tertiary_link"
        let query = """
        [out:json][timeout:40];
        (way(around:25,\(line))["highway"~"^(\(roads))$"];
         node(around:25,\(line))["highway"="traffic_signals"];);
        out geom;
        """
        var req = URLRequest(url: endpoint, timeoutInterval: 45)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("WanderPort/1.0", forHTTPHeaderField: "User-Agent")
        var allowed = CharacterSet.alphanumerics; allowed.insert(charactersIn: "-._~")
        req.httpBody = ("data=" + (query.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")).data(using: .utf8)
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let h = resp as? HTTPURLResponse, h.statusCode != 200 {
            throw NSError(domain: "Overpass", code: h.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "OpenStreetMap server returned \(h.statusCode)"])
        }
        return try parse(data)
    }

    static func parse(_ data: Data) throws -> OSMRoadData {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let elements = root["elements"] as? [[String: Any]] else { return .init(ways: [], signals: []) }
        var ways: [Way] = [], signals: [CLLocationCoordinate2D] = []
        for e in elements {
            let tags = e["tags"] as? [String: String] ?? [:]
            if e["type"] as? String == "node", let lat = e["lat"] as? Double, let lon = e["lon"] as? Double {
                signals.append(.init(latitude: lat, longitude: lon))
            } else if e["type"] as? String == "way", let g = e["geometry"] as? [[String: Any]] {
                let geom = g.compactMap { p -> CLLocationCoordinate2D? in
                    guard let la = p["lat"] as? Double, let lo = p["lon"] as? Double else { return nil }
                    return .init(latitude: la, longitude: lo)
                }
                guard geom.count >= 2 else { continue }
                ways.append(.init(limitKmh: limitKmh(tags), geometry: geom, oneway: tags["oneway"] == "yes"))
            }
        }
        return .init(ways: ways, signals: signals)
    }

    /// Posted limit from OSM tags, or a typical speed for the road type when none is tagged.
    static func limitKmh(_ tags: [String: String]) -> Double {
        if let raw = tags["maxspeed"] ?? tags["maxspeed:forward"], let v = parseMaxspeed(raw) { return v }
        switch tags["highway"] ?? "" {
        case "motorway": return 110
        case "trunk": return 90
        case "primary": return 70
        case "secondary": return 60
        case "tertiary", "unclassified", "road": return 50
        case "residential": return 40
        case "motorway_link", "trunk_link": return 60
        case "primary_link", "secondary_link", "tertiary_link": return 40
        case "living_street": return 20
        case "service": return 20
        default: return 50
        }
    }

    static func parseMaxspeed(_ s: String) -> Double? {
        let t = s.lowercased().trimmingCharacters(in: .whitespaces)
        if t == "none" { return 130 }
        if t == "walk" { return 7 }
        if t.hasSuffix(":urban") { return 50 }
        if t.hasSuffix(":rural") { return 90 }
        if t.hasSuffix(":motorway") { return 110 }
        if t.hasSuffix(":trunk") { return 90 }
        if t.hasSuffix(":living_street") { return 20 }
        let digits = t.prefix { $0.isNumber || $0 == "." }
        guard let n = Double(digits), n > 0 else { return nil }
        return t.contains("mph") ? n * 1.609 : n
    }
}

/// Grid index of road segments, to find the road a route piece runs along.
struct RoadIndex {
    private struct Seg { let a: CLLocationCoordinate2D; let b: CLLocationCoordinate2D; let limit: Double }
    private var cells: [Int64: [Seg]] = [:]
    private let cell = 0.001   // degrees, about 110 m

    init(_ data: OSMRoadData) {
        for w in data.ways {
            for (a, b) in zip(w.geometry, w.geometry.dropFirst()) {
                let s = Seg(a: a, b: b, limit: w.limitKmh)
                for k in keys(minLat: min(a.latitude, b.latitude), maxLat: max(a.latitude, b.latitude),
                              minLon: min(a.longitude, b.longitude), maxLon: max(a.longitude, b.longitude)) {
                    cells[k, default: []].append(s)
                }
            }
        }
    }

    private func key(_ la: Int, _ lo: Int) -> Int64 { Int64(la) << 32 | Int64(UInt32(bitPattern: Int32(lo))) }

    private func keys(minLat: Double, maxLat: Double, minLon: Double, maxLon: Double) -> [Int64] {
        var out: [Int64] = []
        for la in Int(floor(minLat / cell))...Int(floor(maxLat / cell)) {
            for lo in Int(floor(minLon / cell))...Int(floor(maxLon / cell)) { out.append(key(la, lo)) }
        }
        return out
    }

    /// Limit of the nearest road within 20 m that runs roughly in the same direction.
    func limitKmh(near p: CLLocationCoordinate2D, bearing: Double) -> Double? {
        let la = Int(floor(p.latitude / cell)), lo = Int(floor(p.longitude / cell))
        var best: (Double, Double)?
        for dla in -1...1 {
            for dlo in -1...1 {
                for s in cells[key(la + dla, lo + dlo)] ?? [] {
                    let (d, _) = Geo.pointToSegment(p, s.a, s.b)
                    guard d <= 20 else { continue }
                    var diff = abs(RouteMath.bearing(s.a, s.b) - bearing).truncatingRemainder(dividingBy: 180)
                    if diff > 90 { diff = 180 - diff }
                    guard diff < 35 else { continue }   // a crossing road, not this one
                    if best == nil || d < best!.0 { best = (d, s.limit) }
                }
            }
        }
        return best?.1
    }
}

enum Geo {
    /// Distance (m) from p to segment ab, and the position along ab (0...1) of the closest point.
    static func pointToSegment(_ p: CLLocationCoordinate2D, _ a: CLLocationCoordinate2D,
                               _ b: CLLocationCoordinate2D) -> (Double, Double) {
        let k = cos(p.latitude * .pi / 180) * 111_320.0
        let ax = (a.longitude - p.longitude) * k, ay = (a.latitude - p.latitude) * 110_540
        let bx = (b.longitude - p.longitude) * k, by = (b.latitude - p.latitude) * 110_540
        let dx = bx - ax, dy = by - ay
        let len2 = dx * dx + dy * dy
        let t = len2 > 0 ? min(max(-(ax * dx + ay * dy) / len2, 0), 1) : 0
        let x = ax + dx * t, y = ay + dy * t
        return ((x * x + y * y).squareRoot(), t)
    }
}
