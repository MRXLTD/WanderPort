import Foundation
import CoreLocation
import MapKit
import SwiftUI

enum Mode: String, CaseIterable, Identifiable {
    case teleport = "Teleport"
    case route = "Route"
    var id: String { rawValue }
}

enum ConnectionState: Equatable {
    case disconnected
    case connecting
    case connected(String)   // iOS version
    case failed(String)
}

@MainActor
final class AppState: ObservableObject {
    // Device
    @Published var connection: ConnectionState = .disconnected
    @Published var host = UserDefaults.standard.string(forKey: "deviceHost") ?? "10.7.0.1" {
        didSet { UserDefaults.standard.set(host, forKey: "deviceHost") }
    }
    /// What happens to a simulated location when WanderPort is closed (swiped away).
    @Published var keepLocationOnClose = UserDefaults.standard.bool(forKey: "keepLocationOnClose") {
        didSet { UserDefaults.standard.set(keepLocationOnClose, forKey: "keepLocationOnClose"); updateKeeper() }
    }
    @Published var busyText: String?   // e.g. "Downloading developer image…"
    @Published var filesVersion = 0 // bumps when an imported file changes, to refresh Setup
    @Published var log: [String] = []

    // Map / teleport
    @Published var mode: Mode = .teleport
    @Published var target: CLLocationCoordinate2D?
    /// The location WanderPort last sent (nil = no simulation active).
    @Published var simulated: CLLocationCoordinate2D? = LocationMemory.loadSimulated() {
        didSet { LocationMemory.saveSimulated(simulated); updateKeeper() }
    }
    /// What iOS reports for this phone right now (equals the simulated location while simulating).
    @Published var deviceLocation: CLLocationCoordinate2D?
    /// The phone's last known real position, captured while no simulation was active.
    @Published var realLocation: CLLocationCoordinate2D? = LocationMemory.loadReal()
    @Published var camera: CameraCommand?
    @Published var following = false   // camera follows route playback
    @Published var places: [SavedPlace] = PlacesStore.load()
    @Published var routes: [SavedRoute] = RoutesStore.load()
    @Published var toast: String?

    // Route
    @Published var routeFrom: RouteStop? { didSet { path = [] } }   // nil = current location
    @Published var routeVia: [RouteStop] = [] { didSet { path = [] } }
    @Published var routeTo: RouteStop? { didSet { path = [] } }
    @Published var path: [CLLocationCoordinate2D] = []
    @Published var routeStyle: RouteStyle = RouteStyle(rawValue: UserDefaults.standard.string(forKey: "routeStyle") ?? "") ?? .drive {
        didSet {
            UserDefaults.standard.set(routeStyle.rawValue, forKey: "routeStyle")
            if oldValue != routeStyle { speedKmh = routeStyle.defaultSpeed; path = [] }
        }
    }
    @Published var speedKmh = UserDefaults.standard.object(forKey: "speedKmh") as? Double ?? RouteStyle.drive.defaultSpeed {
        didSet { UserDefaults.standard.set(speedKmh, forKey: "speedKmh") }
    }
    @Published var isBuilding = false
    @Published var isPlaying = false
    @Published var isPaused = false
    @Published var progress: Double = 0   // 0...1
    @Published var travelled: Double = 0  // metres covered in the playing route
    @Published var routeTotal: Double = 0 // metres in the playing route
    @Published var linkLost = false       // route auto-paused: the phone stopped accepting updates

    private let link = DeviceLink()
    private let keeper = BackgroundKeeper()
    private let tracker = LocationTracker()
    private var ignoreRealUntil = Date.distantPast
    private var centeredOnLaunch = false
    private var recenterOnRealFix = false
    private var launchCleared = false

    init() {
        // Closing WanderPort (swiping it away) restores the real GPS. iOS only tells a running app,
        // which is why the background keeper stays on while a location is simulated.
        let link = self.link
        NotificationCenter.default.addObserver(forName: UIApplication.willTerminateNotification,
                                               object: nil, queue: nil) { _ in
            guard !UserDefaults.standard.bool(forKey: "keepLocationOnClose") else { return }
            link.clearLocationBlocking(timeout: 3)
            LocationMemory.saveSimulated(nil)
        }
    }

    /// Every launch starts on the real GPS: clears any simulation left from a previous session
    /// (for example if iOS ended WanderPort without warning).
    func restoreRealGPSOnLaunch() async {
        guard !launchCleared, !keepLocationOnClose, isConnected, !isPlaying else { return }
        launchCleared = true
        do {
            try await link.clearLocation()
            simulated = nil
            ignoreRealUntil = Date().addingTimeInterval(4)
            recenterOnRealFix = true
            note("Launch: real GPS restored.")
        } catch {
            note("Launch reset failed: \(error.localizedDescription)")
        }
    }
    private var playTask: Task<Void, Never>?

    var isConnected: Bool { if case .connected = connection { return true }; return false }
    var routeLength: CLLocationDistance { RouteMath.length(path.isEmpty ? routePoints : path) }

    /// Where the phone is as far as other apps are concerned.
    var currentPosition: CLLocationCoordinate2D? { simulated ?? deviceLocation }

    /// Start (or current position), stops and destination, in order.
    var routePoints: [CLLocationCoordinate2D] {
        guard let to = routeTo else { return [] }
        guard let start = routeFrom?.coordinate ?? currentPosition else { return [] }
        return [start] + routeVia.map(\.coordinate) + [to.coordinate]
    }

    // MARK: Logging / feedback

    func note(_ s: String) {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        log.append("\(f.string(from: Date()))  \(s)")
        if log.count > 200 { log.removeFirst(log.count - 200) }
    }

    func flash(_ s: String) {
        toast = s
        Task { try? await Task.sleep(nanoseconds: 2_500_000_000); if toast == s { toast = nil } }
    }

    /// Background location keeps the process alive while a route plays.
    private func updateKeeper() {
        // While simulating in "restore on close" mode, stay alive so iOS tells us when the app is closed.
        if isPlaying || (simulated != nil && !keepLocationOnClose) { keeper.start() } else { keeper.stop() }
    }

    // MARK: Pairing file

    /// Imports a pairing file opened in WanderPort or dropped into its Files folder, then connects.
    func importPairing(from url: URL? = nil) async {
        var name: String?
        if let url {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let data = try? Data(contentsOf: url), StoredFile.looksLikePairing(data),
               (try? data.write(to: StoredFile.pairing.url, options: .atomic)) != nil {
                name = url.lastPathComponent
            } else {
                note("\(url.lastPathComponent) is not a pairing file.")
                flash("Not a pairing file")
                return
            }
        } else {
            name = StoredFile.importPairingFromDocuments()
        }
        guard let name else { return }
        filesVersion += 1
        note("Pairing file imported (\(name)).")
        flash("Pairing file imported")
        await connect()
    }

    // MARK: Connection

    func connect() async {
        guard connection != .connecting else { return }
        guard let pairing = StoredFile.pairing.load() else {
            connection = .failed(LinkError.noPairingFile.localizedDescription); return
        }
        connection = .connecting
        note("Connecting to \(host)…")
        defer { busyText = nil }

        // Quick check first, so an unreachable address fails in seconds instead of hanging.
        busyText = "Checking the VPN…"
        guard let route = await findRoute() else { return }

        do {
            let r: DeviceLink.ConnectResult
            do {
                r = try await link.connect(pairing: pairing, host: host, boundTo: route,
                                           image: StoredFile.image.load(),
                                           signature: StoredFile.signature.load())
            } catch LinkError.needsDeveloperImage where !DeveloperImage.isStored {
                // First run: fetch the iOS 16 developer image (about 7 MB), then try again.
                busyText = "Downloading developer image…"
                note("Developer image not mounted. Downloading it once (about 7 MB)…")
                try await DeveloperImage.download()
                busyText = "Mounting developer image…"
                r = try await link.connect(pairing: pairing, host: host, boundTo: route,
                                           image: StoredFile.image.load(),
                                           signature: StoredFile.signature.load())
            }
            connection = .connected(r.iosVersion)
            note("Connected. iOS \(r.iosVersion). Developer image \(r.imageWasAlreadyMounted ? "already mounted" : "mounted now").")
        } catch {
            let msg = error.localizedDescription
            connection = .failed(msg)
            note("Connect failed: \(msg)")
        }
    }

    /// Returns how to reach the device: `.some(nil)` = normal routing works,
    /// `.some(index)` = only when pinned to that VPN interface, `nil` = unreachable (state set to failed).
    private func findRoute() async -> UInt32?? {
        let direct = await DirectProbe.tcp(host, timeoutMs: 3000)
        note("  \(host):62078 → \(direct)")
        if direct == .open { return .some(nil) }

        let vpns = DirectProbe.vpnInterfaces()
        if vpns.isEmpty {
            note("  No VPN interface is active.")
            connection = .failed("No VPN is running. Open LocalDevVPN, tap Connect, then come back and tap Connect here.")
            return nil
        }
        for v in vpns {
            let r = await DirectProbe.tcp(host, timeoutMs: 3000, boundTo: v.index)
            note("  via \(v.name) (\(v.address)) → \(r)")
            if r == .open {
                note("  iOS routes \(host) outside the VPN; pinning connections to \(v.name).")
                return .some(v.index)
            }
        }
        let list = vpns.map { "\($0.name) \($0.address)" }.joined(separator: ", ")
        connection = .failed("""
            \(host) doesn't answer, even through the VPN (\(list)). \
            Check that LocalDevVPN says Connected and its Device IP is \(host). \
            Then try LocalDevVPN Tunnel IP 10.7.0.2/30, then 10.7.0.0/32, reconnecting it each time.
            """)
        return nil
    }

    func disconnect() async {
        stopRoute()
        await link.disconnect()   // clears the simulated location first
        if simulated != nil {
            simulated = nil
            ignoreRealUntil = Date().addingTimeInterval(4)
            recenterOnRealFix = true
        }
        connection = .disconnected
        note("Disconnected, real GPS restored.")
    }

    private func ensureConnected() async -> Bool {
        if isConnected { return true }
        await connect()
        return isConnected
    }

    // MARK: Teleport

    func teleport(to c: CLLocationCoordinate2D) async {
        guard await ensureConnected() else { flash("Not connected, open Setup"); return }
        do {
            try await link.setLocation(latitude: c.latitude, longitude: c.longitude)
            simulated = c
            show(c, distance: 900)
            note(String(format: "Teleported to %.6f, %.6f", c.latitude, c.longitude))
            flash("Location set")
        } catch {
            note("Teleport failed: \(error.localizedDescription)")
            flash("Teleport failed")
        }
    }

    func resetLocation() async {
        stopRoute()
        guard await ensureConnected() else { return }
        do {
            try await link.clearLocation()
            simulated = nil
            ignoreRealUntil = Date().addingTimeInterval(4)   // iOS may still report the old fake fix briefly
            recenterOnRealFix = true
            note("Real GPS restored.")
            flash("Real GPS restored")
        } catch {
            note("Reset failed: \(error.localizedDescription)")
        }
    }

    func savePlace(_ name: String, _ c: CLLocationCoordinate2D) {
        places.insert(SavedPlace(name: name.isEmpty ? "Pin" : name, latitude: c.latitude, longitude: c.longitude), at: 0)
        PlacesStore.save(places)
    }

    func deletePlaces(at offsets: IndexSet) {
        places.remove(atOffsets: offsets)
        PlacesStore.save(places)
    }

    // MARK: Location and camera

    func startLocationUpdates() {
        tracker.onUpdate = { [weak self] c in self?.deviceMoved(c) }
        tracker.start()
        if !centeredOnLaunch, let c = realLocation ?? currentPosition {
            centeredOnLaunch = true
            show(c, distance: 900, duration: 0)
        }
    }

    private func deviceMoved(_ c: CLLocationCoordinate2D) {
        deviceLocation = c
        if simulated == nil && Date() > ignoreRealUntil {
            realLocation = c
            LocationMemory.saveReal(c)
            if recenterOnRealFix { recenterOnRealFix = false; show(c) }
        }
        if !centeredOnLaunch {
            centeredOnLaunch = true
            show(simulated == nil ? c : (realLocation ?? c), distance: 900, duration: 0)
        }
    }

    func show(_ c: CLLocationCoordinate2D, distance: Double = 900, duration: Double = 0.5) {
        camera = CameraCommand(center: c, distance: distance, duration: duration)
    }

    /// The map's locate button. During a route it switches between following the route and
    /// leaving the map where it is (playback continues either way). Otherwise it brings the phone
    /// back to its real location: it stops any simulation and centers on the real GPS fix.
    func locate() {
        if isPlaying {
            following.toggle()
            if following, let s = simulated { followCamera(at: s, heading: nil, duration: 0.5) }
            flash(following ? "Following route" : "Map unlocked")
            return
        }
        following = false
        if simulated != nil {
            Task { await resetLocation() }   // recenters once iOS reports the real location
        } else if let d = deviceLocation ?? realLocation {
            show(d)
        } else {
            flash("Waiting for your location…")
        }
    }

    /// The user moved the map by hand: stop following.
    func userMovedMap() { following = false }

    private func followCamera(at c: CLLocationCoordinate2D, heading: CLLocationDirection?, duration: Double) {
        camera = CameraCommand(center: c, distance: routeStyle.followDistance, heading: heading, pitch: 45, duration: duration)
    }

    // MARK: Map input

    func mapLongPress(_ c: CLLocationCoordinate2D) {
        switch mode {
        case .teleport: target = c
        case .route:
            guard !isPlaying else { return }
            let stop = RouteStop(name: String(format: "%.5f, %.5f", c.latitude, c.longitude), c)
            if let to = routeTo { routeVia.append(to) }
            routeTo = stop
            nameStop(at: c)
        }
    }

    /// Replaces a dropped pin's coordinates with its street address once known.
    private func nameStop(at c: CLLocationCoordinate2D) {
        Task {
            guard let p = try? await CLGeocoder().reverseGeocodeLocation(CLLocation(latitude: c.latitude, longitude: c.longitude)).first else { return }
            let name = [p.name, p.locality].compactMap { $0 }.joined(separator: ", ")
            guard !name.isEmpty else { return }
            if routeTo?.latitude == c.latitude && routeTo?.longitude == c.longitude { routeTo?.name = name }
            if let i = routeVia.firstIndex(where: { $0.latitude == c.latitude && $0.longitude == c.longitude }) { routeVia[i].name = name }
            if routeFrom?.latitude == c.latitude && routeFrom?.longitude == c.longitude { routeFrom?.name = name }
        }
    }

    // MARK: Route

    func clearRoute() { stopRoute(); routeFrom = nil; routeVia = []; routeTo = nil; path = []; progress = 0 }

    func buildRoute() async {
        guard routeTo != nil else { flash("Choose a destination"); return }
        let pts = routePoints
        guard pts.count >= 2 else { flash("Waiting for your location…"); return }
        isBuilding = true
        defer { isBuilding = false }
        do {
            path = try await RouteMath.buildPath(waypoints: pts, transport: routeStyle.transport)
            note("Route built: \(path.count) points, \(Int(routeLength)) m.")
        } catch {
            path = pts
            note("Directions failed (\(error.localizedDescription)); using straight lines.")
            flash("No street route found, using straight lines")
        }
        if !isPlaying { camera = CameraCommand(fit: path) }
    }

    func playRoute() async {
        if isPlaying && isPaused { isPaused = false; return }
        guard !isPlaying else { return }
        if path.count < 2 { await buildRoute() }
        guard path.count >= 2 else { return }
        guard await ensureConnected() else { flash("Not connected, open Setup"); return }

        isPlaying = true; isPaused = false; progress = 0
        following = true
        updateKeeper()
        let route = path
        playTask = Task { [weak self] in
            await self?.runRoute(route)
        }
    }

    func pauseRoute() { if isPlaying { isPaused.toggle() } }

    func stopRoute() {
        playTask?.cancel(); playTask = nil
        isPlaying = false; isPaused = false
        following = false
        updateKeeper()
    }

    /// Travels the path at the chosen speed, by the clock: each update (about once a second) moves
    /// the position by speed × the real time elapsed, so slow updates don't slow the route down and
    /// segment ends don't lose distance. Time spent paused or waiting for the link doesn't count.
    private func runRoute(_ route: [CLLocationCoordinate2D]) async {
        var cumulative: [Double] = [0]
        for (a, b) in zip(route, route.dropFirst()) { cumulative.append(cumulative.last! + RouteMath.distance(a, b)) }
        let total = max(cumulative.last!, 1)
        routeTotal = total
        travelled = 0
        var seg = 0
        var last = Date()
        while travelled < total {
            if Task.isCancelled { return }
            if isPaused {
                while isPaused { try? await Task.sleep(nanoseconds: 250_000_000); if Task.isCancelled { return } }
                last = Date()
            }
            while seg < route.count - 2 && cumulative[seg + 1] <= travelled { seg += 1 }
            let a = route[seg], b = route[seg + 1]
            let len = cumulative[seg + 1] - cumulative[seg]
            let c = RouteMath.interpolate(a, b, len > 0 ? (travelled - cumulative[seg]) / len : 1)
            let ok = await send(c)
            if !ok {
                guard await waitForLink(c) else { return }
                last = Date()
            }
            if following { followCamera(at: c, heading: RouteMath.bearing(a, b), duration: 1) }
            progress = min(travelled / total, 1)
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            let now = Date()
            let dt = min(now.timeIntervalSince(last), 5)   // cap: after the app was suspended, don't leap
            last = now
            if !isPaused { travelled = min(travelled + max(speedKmh, 0.5) / 3.6 * dt, total) }
        }
        if let end = route.last {
            if !(await send(end)) { guard await waitForLink(end) else { return } }
        }
        travelled = total
        progress = 1

        isPlaying = false; isPaused = false
        following = false
        updateKeeper()
        note("Route finished.")
        flash("Route finished")
    }

    @discardableResult
    private func send(_ c: CLLocationCoordinate2D) async -> Bool {
        do {
            try await link.setLocation(latitude: c.latitude, longitude: c.longitude)
            simulated = c
            return true
        } catch {
            note("Update failed: \(error.localizedDescription)")
            return false
        }
    }

    /// The phone stopped accepting updates: the route pauses at `c` (the phone keeps the last
    /// location), retries every few seconds, and carries on from this same point once the link is
    /// back. Returns false only if the route was stopped meanwhile.
    private func waitForLink(_ c: CLLocationCoordinate2D) async -> Bool {
        linkLost = true
        flash("Connection lost, route paused")
        defer { linkLost = false }
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if Task.isCancelled { return false }
            if isPaused { continue }   // the user paused too: wait for Resume before retrying
            if await send(c) {
                note("Connection back, route resumed.")
                flash("Connection back, route resumed")
                return true
            }
        }
        return false
    }

    // MARK: Favourite routes

    var defaultRouteName: String {
        let from = routeFrom?.name ?? "Current location"
        return "\(from) → \(routeTo?.name ?? "?")"
    }

    func saveRoute(_ name: String) {
        guard let to = routeTo else { return }
        let r = SavedRoute(name: name.isEmpty ? defaultRouteName : name, from: routeFrom, via: routeVia,
                           to: to, style: routeStyle, speedKmh: speedKmh)
        routes.insert(r, at: 0)
        RoutesStore.save(routes)
        flash("Route saved")
    }

    func deleteRoutes(at offsets: IndexSet) {
        routes.remove(atOffsets: offsets)
        RoutesStore.save(routes)
    }

    /// Puts a favourite route on the map (ready to play).
    func load(_ r: SavedRoute) {
        stopRoute()
        mode = .route
        routeStyle = r.style
        speedKmh = r.speedKmh
        routeFrom = r.from
        routeVia = r.via
        routeTo = r.to
        progress = 0
        let pts = routePoints
        if pts.count >= 2 { camera = CameraCommand(fit: pts) }
    }
}
