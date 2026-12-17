import Foundation
import CoreLocation
import CryptoKit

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
    static let lateral = 2.2    // m/s² sideways: how fast corners are taken
    static let stopChance = 0.5 // share of traffic lights that are red when you arrive

    /// The roads and traffic lights along a route, and the country (for its default speed limits).
    struct Road { var data: OSMRoadData; var country: String? }

    /// Road data for a route that was driven before, from the cache: no network needed.
    @MainActor static func cachedRoad(along route: [CLLocationCoordinate2D]) async -> Road? {
        guard route.count >= 2, let data = OSMRoadData.cached(along: route) else { return nil }
        let country = await countryCode(at: route[route.count / 2])
        return Road(data: data, country: country)
    }

    /// Downloads the road data for a route. nil if no server could provide it.
    @MainActor static func loadRoad(along route: [CLLocationCoordinate2D], log: (String) -> Void) async -> Road? {
        guard route.count >= 2 else { return nil }
        async let code = countryCode(at: route[route.count / 2])
        do {
            let data = try await OSMRoadData.fetch(along: route)
            let country = await code
            log("Road data: \(data.ways.count) roads, \(data.signals.count) traffic lights, country \(country ?? "unknown").")
            return Road(data: data, country: country)
        } catch {
            if !Task.isCancelled { log("Road data unavailable (\(error.localizedDescription)).") }
            return nil
        }
    }

    /// - Parameters:
    ///   - limits: follow speed limits (OpenStreetMap, plus the country's default limits) instead of `fixedKmh`.
    ///   - lights: wait at some traffic lights along the way.
    ///   - fallbackKmh: Apple's average speed for the route, used when there is no road data.
    ///   - road: the road data, or nil to use estimates (cruising speed, lights at sharp turns).
    @MainActor static func make(route: [CLLocationCoordinate2D], drive: Bool, fixedKmh: Double,
                                limits: Bool, lights: Bool, fallbackKmh: Double?,
                                road roadInfo: Road?, log: (String) -> Void) -> DriveProfile {
        let fixed = fixedKmh / 3.6
        // Walking, or driving at a set speed without lights: constant speed.
        guard drive, route.count >= 2, limits || lights else {
            return constant(route, fixed, builtKmh: fixedKmh)
        }
        let road = roadInfo?.data
        let rules = SpeedRules(country: roadInfo?.country)

        // 1. Densify to ≤20 m pieces so speed can change along long straight segments.
        var pts: [CLLocationCoordinate2D] = [route[0]]
        for (a, b) in zip(route, route.dropFirst()) {
            let n = max(Int(ceil(RouteMath.distance(a, b) / 20)), 1)
            for k in 1...n { pts.append(RouteMath.interpolate(a, b, Double(k) / Double(n))) }
        }
        var cum: [Double] = [0]
        for (a, b) in zip(pts, pts.dropFirst()) { cum.append(cum.last! + RouteMath.distance(a, b)) }
        let total = cum.last!

        // 2. How sharply the road turns at each point (degrees over ±20 m), for corners and junctions.
        var turn = [Double](repeating: 0, count: pts.count)
        var radius = [Double](repeating: .infinity, count: pts.count)
        for i in 1..<max(pts.count - 1, 1) {
            var j = i, k = i
            while j > 0 && cum[i] - cum[j] < 20 { j -= 1 }
            while k < pts.count - 1 && cum[k] - cum[i] < 20 { k += 1 }
            guard j < i, k > i, cum[i] - cum[j] > 2, cum[k] - cum[i] > 2 else { continue }
            let deg = angle(RouteMath.bearing(pts[j], pts[i]), RouteMath.bearing(pts[i], pts[k]))
            turn[i] = deg
            if deg > 10 { radius[i] = (cum[k] - cum[j]) / (deg * .pi / 180) }
        }

        // 3. Speed limit of each piece.
        var pieceLimit = [Double](repeating: fixed, count: pts.count - 1)
        if limits {
            if let road, !road.ways.isEmpty {
                let index = RoadIndex(road)
                let junctions = Self.junctions(road.ways, pts: pts, cum: cum)
                var matched = [Double?](repeating: nil, count: pts.count - 1)
                for i in 0..<(pts.count - 1) {
                    let b = RouteMath.bearing(pts[i], pts[i + 1])
                    guard let m = index.way(near: RouteMath.interpolate(pts[i], pts[i + 1], 0.5), bearing: b) else { continue }
                    let at = (cum[i] + cum[i + 1]) / 2
                    let nearby = junctions.filter { abs($0 - at) < 500 }.count
                    matched[i] = rules.limitKmh(m.way, forward: m.forward, urban: nearby >= 4) / 3.6
                }
                if let first = matched.first(where: { $0 != nil }) ?? nil {
                    // Pieces with no matching road keep the limit of the road before them.
                    var last = first
                    for i in matched.indices {
                        if let m = matched[i] { last = m }
                        pieceLimit[i] = last
                    }
                    let found = matched.compactMap { $0 }.count
                    log("Speed limits matched on \(found * 100 / max(matched.count, 1))% of the route.")
                } else {
                    pieceLimit = .init(repeating: cruise(fallbackKmh), count: pts.count - 1)
                    log("No roads matched; driving at about \(Int(cruise(fallbackKmh) * 3.6)) km/h.")
                }
            } else {
                pieceLimit = .init(repeating: cruise(fallbackKmh), count: pts.count - 1)
                log("Estimated speeds: about \(Int(cruise(fallbackKmh) * 3.6)) km/h.")
            }
            // Drivers hover just under the limit; vary it slowly so it doesn't look robotic.
            var f = 0.98
            for i in pieceLimit.indices {
                if i % 20 == 0 { f = Double.random(in: 0.94...1.0) }
                pieceLimit[i] *= f
            }
        }

        // 4. Red lights: real signal positions when known, otherwise sharp turns (junctions).
        var stops: [DriveProfile.Stop] = []
        if lights {
            var candidates: [Double] = []
            if let road, !road.signals.isEmpty {
                for s in road.signals {
                    if let at = project(s, onto: pts, cum: cum, within: 20) { candidates.append(at) }
                }
            } else {
                for i in turn.indices where turn[i] > 60 { candidates.append(cum[i]) }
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

        // 5. Target speed at each point (limit, corners), then acceleration/braking limits.
        var v = [Double](repeating: 0, count: pts.count)
        for i in 0..<pts.count {
            let before = i > 0 ? pieceLimit[i - 1] : pieceLimit[0]
            let after = i < pieceLimit.count ? pieceLimit[i] : pieceLimit[pieceLimit.count - 1]
            let corner = limits && radius[i].isFinite ? max(sqrt(lateral * radius[i]), 12 / 3.6) : .infinity
            v[i] = min(before, after, corner)
        }
        v[0] = 0; v[v.count - 1] = 0
        for s in stops {
            var lo = 0, hi = cum.count - 1
            while hi - lo > 1 { let m = (lo + hi) / 2; if cum[m] <= s.at { lo = m } else { hi = m } }
            v[(s.at - cum[lo] < cum[hi] - s.at) ? lo : hi] = 0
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
        if limits, let top = v.max() { log("Top speed on this route: \(Int(top * 3.6)) km/h.") }
        return DriveProfile(points: pts, cumulative: cum, speeds: v, timeAt: t, stops: stops,
                            builtKmh: limits ? nil : fixedKmh, usedRoadData: road != nil)
    }

    /// Cruising speed when nothing is known about the roads: Apple's average for the trip includes
    /// slowing down and stopping, so the speed between those is higher.
    private static func cruise(_ averageKmh: Double?) -> Double {
        min(max((averageKmh ?? 40) * 1.35, 50), 110) / 3.6
    }

    @MainActor static func countryCode(at c: CLLocationCoordinate2D) async -> String? {
        try? await CLGeocoder().reverseGeocodeLocation(CLLocation(latitude: c.latitude, longitude: c.longitude))
            .first?.isoCountryCode
    }

    /// Where side roads meet the route (metres from the start). Many of them close together means a
    /// built-up area, where untagged roads take the urban limit.
    private static func junctions(_ ways: [OSMRoadData.Way], pts: [CLLocationCoordinate2D], cum: [Double]) -> [Double] {
        let cell = 0.002   // degrees, about 200 m
        func key(_ c: CLLocationCoordinate2D) -> Int64 {
            Int64(floor(c.latitude / cell)) << 32 | Int64(UInt32(bitPattern: Int32(floor(c.longitude / cell))))
        }
        var grid: [Int64: [Int]] = [:]
        for i in pts.indices { grid[key(pts[i]), default: []].append(i) }

        var out: [Double] = []
        func near(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {   // fast, for short distances
            let x = (a.longitude - b.longitude) * cos(a.latitude * .pi / 180) * 111_320
            let y = (a.latitude - b.latitude) * 110_540
            return (x * x + y * y).squareRoot()
        }
        for w in ways {
            var hit: (Double, Int)?
            for p in w.geometry {
                let la = Int64(floor(p.latitude / cell)), lo = Int64(floor(p.longitude / cell))
                for dla in -1...1 {
                    for dlo in -1...1 {
                        let k = (la + Int64(dla)) << 32 | Int64(UInt32(bitPattern: Int32(lo + Int64(dlo))))
                        for i in grid[k] ?? [] {
                            let d = near(p, pts[i])
                            if d < 15, hit == nil || d < hit!.0 { hit = (d, i) }
                        }
                    }
                }
            }
            guard let i = hit?.1 else { continue }
            // A road running along the route is the route itself, not a side road.
            let routeBearing = RouteMath.bearing(pts[max(i - 1, 0)], pts[min(i + 1, pts.count - 1)])
            var along = false
            for (a, b) in zip(w.geometry, w.geometry.dropFirst()) where Geo.pointToSegment(pts[i], a, b).0 < 15 {
                var diff = abs(RouteMath.bearing(a, b) - routeBearing).truncatingRemainder(dividingBy: 180)
                if diff > 90 { diff = 180 - diff }
                if diff < 30 { along = true; break }
            }
            if !along { out.append(cum[i]) }
        }
        return out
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

// MARK: - Speed limits

/// Default speed limits by country, and reading OpenStreetMap's maxspeed tags.
///
/// OpenStreetMap stores posted limits as `maxspeed` on roads ("50", "30 mph", or a rule such as
/// "LV:urban"). Where a road has no tag, the country's default for that kind of road applies:
/// urban inside built-up areas, rural outside, and the motorway limit on motorways.
struct SpeedRules {
    let urban: Double, rural: Double, motorway: Double, trunk: Double

    init(country: String?) {
        // (urban, rural, motorway, expressway/trunk) in km/h.
        let table: [String: (Double, Double, Double, Double)] = [
            "LV": (50, 90, 110, 100), "LT": (50, 90, 130, 110), "EE": (50, 90, 110, 100),
            "FI": (50, 80, 120, 100), "SE": (50, 70, 110, 90), "NO": (50, 80, 110, 90), "DK": (50, 80, 130, 90),
            "PL": (50, 90, 140, 120), "DE": (50, 100, 130, 100), "AT": (50, 100, 130, 100), "CH": (50, 80, 120, 100),
            "CZ": (50, 90, 130, 110), "SK": (50, 90, 130, 90), "HU": (50, 90, 130, 110), "RO": (50, 90, 130, 100),
            "FR": (50, 80, 130, 110), "IT": (50, 90, 130, 110), "ES": (50, 90, 120, 100), "PT": (50, 90, 120, 100),
            "NL": (50, 80, 100, 100), "BE": (50, 70, 120, 120), "IE": (50, 80, 120, 100), "GR": (50, 90, 130, 110),
            "GB": (48.3, 96.6, 112.7, 112.7), "US": (40.2, 88.5, 112.7, 88.5), "CA": (50, 80, 100, 100),
            "AU": (50, 100, 110, 110), "UA": (50, 90, 130, 110), "BY": (60, 90, 120, 90), "RU": (60, 90, 110, 90),
            "TR": (50, 90, 120, 110),
        ]
        let v = table[country?.uppercased() ?? ""] ?? (50, 90, 120, 100)
        urban = v.0; rural = v.1; motorway = v.2; trunk = v.3
    }

    enum Value { case kmh(Double), urban, rural, motorway, trunk }

    /// "50", "30 mph", "LV:urban", "DE:zone30", "GB:nsl_single", "none", "walk".
    static func parse(_ raw: String) -> Value? {
        let t = raw.lowercased().trimmingCharacters(in: .whitespaces)
        if t == "none" { return .kmh(130) }
        if t.hasSuffix("walk") { return .kmh(7) }
        if t.contains("living_street") { return .kmh(20) }
        if t.contains("nsl_restricted") { return .kmh(48.3) }
        if t.contains("nsl_single") { return .kmh(96.6) }
        if t.contains("nsl_dual") { return .kmh(112.7) }
        if t.contains("motorway") { return .motorway }
        if t.contains("trunk") { return .trunk }
        if t.contains("urban") { return .urban }
        if t.contains("rural") { return .rural }
        if let r = t.range(of: "zone") {
            let n = t[r.upperBound...].drop { !$0.isNumber }.prefix { $0.isNumber }
            if let v = Double(n), v > 0 { return .kmh(v) }
        }
        let digits = t.prefix { $0.isNumber || $0 == "." }
        guard let n = Double(digits), n > 0 else { return nil }
        return .kmh(t.contains("mph") ? n * 1.609 : n)
    }

    func kmh(_ v: Value) -> Double {
        switch v {
        case .kmh(let k): return k
        case .urban: return urban
        case .rural: return rural
        case .motorway: return motorway
        case .trunk: return trunk
        }
    }

    /// The limit for travelling along `w` (in its drawing direction when `forward`).
    func limitKmh(_ w: OSMRoadData.Way, forward: Bool, urban isUrban: Bool) -> Double {
        let raw = (forward ? w.maxForward : w.maxBackward) ?? w.maxspeed
        if let raw, let v = Self.parse(raw) { return kmh(v) }
        if let hint = w.zone, let v = Self.parse(hint) { return kmh(v) }
        switch w.highway {
        case "motorway": return motorway
        case "trunk": return isUrban ? max(urban, 70) : trunk
        case "motorway_link", "trunk_link": return min(rural, 70)
        case "primary_link", "secondary_link", "tertiary_link": return isUrban ? urban : min(rural, 70)
        case "living_street": return 20
        case "residential": return urban
        default: return isUrban ? urban : rural   // primary, secondary, tertiary, unclassified, road
        }
    }
}

// MARK: - OpenStreetMap road data (speed limits and traffic signals) via the Overpass API

struct OSMRoadData {
    struct Way {
        var id: Int64
        var highway: String
        var maxspeed: String?
        var maxForward: String?
        var maxBackward: String?
        var zone: String?          // maxspeed:type / source:maxspeed / zone:maxspeed, e.g. "LV:urban"
        var geometry: [CLLocationCoordinate2D]
        var oneway: Bool
    }
    var ways: [Way]
    var signals: [CLLocationCoordinate2D]

    /// Public Overpass servers, tried in turn (the main one is often busy).
    static let endpoints = [
        "https://overpass-api.de/api/interpreter",
        "https://overpass.kumi.systems/api/interpreter",
        "https://overpass.private.coffee/api/interpreter",
    ].compactMap(URL.init(string:))

    struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    /// Downloads the roads and traffic signals along the route, in pieces of up to 40 km.
    /// Pieces downloaded before (in the last 30 days) come from the cache.
    static func fetch(along route: [CLLocationCoordinate2D]) async throws -> OSMRoadData {
        var parts: [OSMRoadData] = []
        for query in queries(along: route) {
            if let data = RoadCache.read(query), let part = try? parse(data) {
                parts.append(part)
            } else {
                let (data, part) = try await download(query)
                RoadCache.write(query, data)
                parts.append(part)
            }
        }
        return merge(parts)
    }

    /// The whole route from the cache, or nil if any piece of it isn't there.
    static func cached(along route: [CLLocationCoordinate2D]) -> OSMRoadData? {
        var parts: [OSMRoadData] = []
        for query in queries(along: route) {
            guard let data = RoadCache.read(query), let part = try? parse(data) else { return nil }
            parts.append(part)
        }
        return parts.isEmpty ? nil : merge(parts)
    }

    private static func merge(_ parts: [OSMRoadData]) -> OSMRoadData {
        var out = OSMRoadData(ways: [], signals: [])
        var seen = Set<Int64>()
        for part in parts {
            for w in part.ways where seen.insert(w.id).inserted { out.ways.append(w) }
            out.signals += part.signals
        }
        return out
    }

    /// One Overpass query per piece of the route (up to 40 km each).
    private static func queries(along route: [CLLocationCoordinate2D]) -> [String] {
        guard route.count >= 2 else { return [] }
        let line = simplify(route, tolerance: 8)
        var chunks: [[CLLocationCoordinate2D]] = [[line[0]]]
        var length = 0.0
        for (a, b) in zip(line, line.dropFirst()) {
            length += RouteMath.distance(a, b)
            chunks[chunks.count - 1].append(b)
            if length > 40_000 { chunks.append([b]); length = 0 }
        }
        let roads = "motorway|trunk|primary|secondary|tertiary|unclassified|residential|living_street|road|motorway_link|trunk_link|primary_link|secondary_link|tertiary_link"
        return chunks.filter { $0.count >= 2 }.map { chunk in
            let coords = chunk.map { String(format: "%.6f,%.6f", $0.latitude, $0.longitude) }.joined(separator: ",")
            return """
            [out:json][timeout:60];
            (way(around:30,\(coords))["highway"~"^(\(roads))$"];
             node(around:30,\(coords))["highway"="traffic_signals"];);
            out geom;
            """
        }
    }

    /// The public servers are often busy: the main one turns queries away ("at capacity") or takes
    /// 30–40 s to answer, and the mirrors come and go. So go round them several times, waiting
    /// longer each round. The drive doesn't wait for this; it runs on estimates meanwhile.
    private static func download(_ query: String) async throws -> (Data, OSMRoadData) {
        var allowed = CharacterSet.alphanumerics; allowed.insert(charactersIn: "-._~")
        let body = ("data=" + (query.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")).data(using: .utf8)
        var failures: [String] = []
        for pause in [0, 5, 10, 20, 40] {
            if pause > 0 { try await Task.sleep(nanoseconds: UInt64(pause) * 1_000_000_000) }
            failures = []
            for url in endpoints {
                try Task.checkCancellation()
                var req = URLRequest(url: url, timeoutInterval: 90)
                req.httpMethod = "POST"
                req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                req.setValue("WanderPort/1.1", forHTTPHeaderField: "User-Agent")
                req.httpBody = body
                do {
                    let (data, resp) = try await URLSession.shared.data(for: req)
                    let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    guard status == 200 else {
                        throw Failure(status == 429 || status >= 500 ? "busy (\(status))" : "error \(status)")
                    }
                    let part = try parse(data)
                    guard !part.ways.isEmpty else { throw Failure("no roads in the answer") }
                    return (data, part)
                } catch {
                    try Task.checkCancellation()
                    failures.append("\(url.host ?? "?"): \(error.localizedDescription)")
                }
            }
        }
        throw Failure(failures.joined(separator: "; "))
    }

    /// Reads an Overpass answer. Servers in trouble answer with an error page, or with JSON that
    /// carries a "remark" about a runtime error and only part of the data.
    static func parse(_ data: Data) throws -> OSMRoadData {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let elements = root["elements"] as? [[String: Any]] else {
            let text = String(decoding: data.prefix(4000), as: UTF8.self)
            throw Failure(text.contains("runtime error") ? "server error" : "unreadable answer")
        }
        if let remark = root["remark"] as? String, remark.localizedCaseInsensitiveContains("error") {
            throw Failure(remark.localizedCaseInsensitiveContains("timed out") ? "query timed out" : "server error")
        }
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
                let id = (e["id"] as? NSNumber)?.int64Value ?? Int64(ways.count)
                ways.append(.init(id: id, highway: tags["highway"] ?? "",
                                  maxspeed: tags["maxspeed"], maxForward: tags["maxspeed:forward"],
                                  maxBackward: tags["maxspeed:backward"],
                                  zone: tags["maxspeed:type"] ?? tags["source:maxspeed"] ?? tags["zone:maxspeed"],
                                  geometry: geom, oneway: tags["oneway"] == "yes"))
            }
        }
        return .init(ways: ways, signals: signals)
    }

    /// Douglas–Peucker: fewer points, same shape (within `tolerance` metres).
    static func simplify(_ pts: [CLLocationCoordinate2D], tolerance: Double) -> [CLLocationCoordinate2D] {
        guard pts.count > 2 else { return pts }
        var keep = [Bool](repeating: false, count: pts.count)
        keep[0] = true; keep[pts.count - 1] = true
        var stack = [(0, pts.count - 1)]
        while let range = stack.popLast() {
            let (a, b) = range
            guard b > a + 1 else { continue }
            var worst = 0.0, at = a
            for i in (a + 1)..<b {
                let d = Geo.pointToSegment(pts[i], pts[a], pts[b]).0
                if d > worst { worst = d; at = i }
            }
            if worst > tolerance { keep[at] = true; stack.append((a, at)); stack.append((at, b)) }
        }
        return pts.indices.filter { keep[$0] }.map { pts[$0] }
    }
}

/// Road data downloaded before, so a route driven again needs no network. Kept for 30 days in
/// the app's Caches folder (which iOS may also clear when space runs low).
enum RoadCache {
    static let maxAge: TimeInterval = 30 * 86_400

    private static var folder: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RoadData", isDirectory: true)
    }

    private static func file(_ query: String) -> URL {
        let name = SHA256.hash(data: Data(query.utf8)).map { String(format: "%02x", $0) }.joined()
        return folder.appendingPathComponent(name + ".json")
    }

    private static func age(_ url: URL) -> TimeInterval? {
        guard let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        else { return nil }
        return Date().timeIntervalSince(date)
    }

    static func read(_ query: String) -> Data? {
        let url = file(query)
        guard let a = age(url), a < maxAge else { return nil }
        return try? Data(contentsOf: url)
    }

    static func write(_ query: String, _ data: Data) {
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try? data.write(to: file(query), options: .atomic)
        for old in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        where (age(old) ?? 0) > maxAge {
            try? fm.removeItem(at: old)
        }
    }
}

/// Grid index of road segments, to find the road a route piece runs along.
struct RoadIndex {
    struct Match { let way: OSMRoadData.Way; let forward: Bool }
    private struct Seg { let a: CLLocationCoordinate2D; let b: CLLocationCoordinate2D; let way: Int }
    private var cells: [Int64: [Seg]] = [:]
    private let ways: [OSMRoadData.Way]
    private let cell = 0.001   // degrees, about 110 m

    init(_ data: OSMRoadData) {
        ways = data.ways
        for (n, w) in data.ways.enumerated() {
            for (a, b) in zip(w.geometry, w.geometry.dropFirst()) {
                let s = Seg(a: a, b: b, way: n)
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

    /// The nearest road within 25 m running in the travel direction (a one-way road the other way,
    /// or a crossing road, doesn't count).
    func way(near p: CLLocationCoordinate2D, bearing: Double) -> Match? {
        let la = Int(floor(p.latitude / cell)), lo = Int(floor(p.longitude / cell))
        var best: (Double, Match)?
        for dla in -1...1 {
            for dlo in -1...1 {
                for s in cells[key(la + dla, lo + dlo)] ?? [] {
                    let (d, _) = Geo.pointToSegment(p, s.a, s.b)
                    guard d <= 25 else { continue }
                    var diff = abs(RouteMath.bearing(s.a, s.b) - bearing).truncatingRemainder(dividingBy: 360)
                    if diff > 180 { diff = 360 - diff }
                    let forward = diff < 90
                    let off = forward ? diff : 180 - diff
                    guard off < 35 else { continue }                 // a crossing road
                    let w = ways[s.way]
                    if w.oneway && !forward { continue }             // the other carriageway
                    let score = d + off * 0.2
                    if best == nil || score < best!.0 { best = (score, Match(way: w, forward: forward)) }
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
