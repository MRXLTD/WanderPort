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
    // Preferences
    @Published var appearance = Appearance(rawValue: UserDefaults.standard.string(forKey: "appearance") ?? "") ?? .system {
        didSet { UserDefaults.standard.set(appearance.rawValue, forKey: "appearance") }
    }
    @Published var speedUnit = SpeedUnit(rawValue: UserDefaults.standard.string(forKey: "speedUnit") ?? "") ?? .kmh {
        didSet { UserDefaults.standard.set(speedUnit.rawValue, forKey: "speedUnit") }
    }
    @Published var distanceUnit = DistanceUnit(rawValue: UserDefaults.standard.string(forKey: "distanceUnit") ?? "") ?? .km {
        didSet { UserDefaults.standard.set(distanceUnit.rawValue, forKey: "distanceUnit") }
    }
    var units: Units { Units(speedUnit: speedUnit, distanceUnit: distanceUnit) }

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
    /// Compass button: false = north up, true = the map turns with the phone.
    @Published var headingUp = false {
        didSet { headingUp ? tracker.startHeading() : tracker.stopHeading() }
    }
    @Published var compassHeading: Double = 0
    /// How much of the map the top buttons and the bottom panel cover (screen points).
    @Published var mapInsets = UIEdgeInsets(top: 110, left: 0, bottom: 300, right: 0)
    @Published var following = false   // camera follows route playback
    @Published var places: [SavedPlace] = PlacesStore.load()
    @Published var routes: [SavedRoute] = RoutesStore.load()
    @Published var toast: Toast?

    // Route
    @Published var routeFrom: RouteStop? { didSet { path = [] } }   // nil = current location
    @Published var routeVia: [RouteStop] = [] { didSet { path = [] } }
    @Published var routeTo: RouteStop? { didSet { path = [] } }
    @Published var path: [CLLocationCoordinate2D] = [] { didSet { if path.isEmpty { routeETA = nil } } }
    @Published var routeStyle: RouteStyle = RouteStyle(rawValue: UserDefaults.standard.string(forKey: "routeStyle") ?? "") ?? .drive {
        didSet {
            UserDefaults.standard.set(routeStyle.rawValue, forKey: "routeStyle")
            if oldValue != routeStyle { speedKmh = routeStyle.defaultSpeed; path = [] }
        }
    }
    @Published var speedKmh = UserDefaults.standard.object(forKey: "speedKmh") as? Double ?? RouteStyle.drive.defaultSpeed {
        didSet { UserDefaults.standard.set(speedKmh, forKey: "speedKmh") }
    }
    /// Driving: follow posted speed limits instead of the set speed.
    @Published var followLimits = UserDefaults.standard.bool(forKey: "followLimits") {
        didSet { UserDefaults.standard.set(followLimits, forKey: "followLimits") }
    }
    /// Driving: wait at some traffic lights along the way.
    @Published var trafficLights = UserDefaults.standard.bool(forKey: "trafficLights") {
        didSet { UserDefaults.standard.set(trafficLights, forKey: "trafficLights") }
    }
    @Published var routeETA: Double?      // Apple's driving/walking time estimate for the built route
    @Published var secondsLeft: Double = 0
    @Published var redLight: Int?         // seconds left waiting at a red light
    @Published var currentKmh: Double = 0 // speed of the simulated car/walker right now
    /// Teleport: wobble a few metres around the pin like a real GPS fix does.
    @Published var drift = UserDefaults.standard.bool(forKey: "teleportDrift") {
        didSet { UserDefaults.standard.set(drift, forKey: "teleportDrift"); updateDrift() }
    }
    private var driftCenter: CLLocationCoordinate2D?
    private var driftTask: Task<Void, Never>?
    private var skipLight = false
    /// The background road-data download's result for the playing route (nil: still loading).
    private enum RoadLoad { case loaded(DriveProfileBuilder.Road), failed }
    private var roadLoad: RoadLoad?
    private var roadTask: Task<Void, Never>?
    @Published var isBuilding = false
    @Published var isPlaying = false
    @Published var isPaused = false
    @Published var progress: Double = 0   // 0...1
    @Published var travelled: Double = 0  // metres covered in the playing route
    @Published var routeTotal: Double = 0 // metres in the playing route
    @Published var linkLost = false       // route auto-paused: the phone stopped accepting updates

    private let link = DeviceLink()
    let signing = SigningManager()
    /// For the background refresh task, which iOS starts outside any view.
    static weak var shared: AppState?
    private let keeper = BackgroundKeeper()
    private let tracker = LocationTracker()
    private var ignoreRealUntil = Date.distantPast
    private var centeredOnLaunch = false
    private var recenterOnRealFix = false
    private var launchCleared = false

    init() {
        defer { AppState.shared = self }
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

    // MARK: Signing

    /// After connecting / returning to the app: read the real expiry, refresh if 6.5 days have passed.
    func signingCheck() async {
        guard isConnected, !Demo.active else { return }
        await signing.readInstalledExpiry(from: link)
        await signing.refreshIfDue(link: link, interactive: true, log: { [weak self] in self?.note($0) })
    }

    /// The Refresh signing now button.
    func refreshSigning() async {
        guard await ensureConnected() else { flash("Connect first (LocalDevVPN on)", icon: "exclamationmark.triangle.fill", tint: .orange); return }
        if await signing.refresh(link: link, log: { [weak self] in self?.note($0) }) {
            flash("Signing renewed", icon: "checkmark.seal.fill")
        }
    }

    /// iOS background time: connect, then refresh if due. No prompts are possible here.
    func backgroundSigningRefresh() async -> Bool {
        guard signing.hasCredentials, signing.isDue else { return true }
        if !isConnected { await connect() }
        guard isConnected else { return false }
        return await signing.refreshIfDue(link: link, interactive: false, log: { [weak self] in self?.note($0) })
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

    func flash(_ s: String, icon: String = "checkmark.circle.fill", tint: Color = .wpBlue) {
        let t = Toast(text: s, icon: icon, tint: tint)
        toast = t
        let seconds = Demo.active ? 600.0 : 2.5   // screenshots keep the notification on screen
        Task { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)); if toast == t { toast = nil } }
    }

    /// Background location keeps the process alive while a route plays.
    private func updateKeeper() {
        // While simulating in "restore on close" mode, stay alive so iOS tells us when the app is closed.
        if isPlaying || driftTask != nil || (simulated != nil && !keepLocationOnClose) { keeper.start() } else { keeper.stop() }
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
                flash("Not a pairing file", icon: "exclamationmark.triangle.fill", tint: .orange)
                return
            }
        } else {
            if let account = StoredFile.takeAccountFromDocuments() {
                signing.saveAccount(appleID: account.appleID, password: account.password)
                if let state = account.anisette {
                    signing.importVerifiedIdentity(state)
                    note("Apple ID received from WanderPort PC, with its verified sign-in: renewing needs no code.")
                } else {
                    note("Apple ID received from WanderPort PC.")
                }
                flash("Apple ID saved", icon: "person.crop.circle.badge.checkmark")
            }
            name = StoredFile.importPairingFromDocuments()
        }
        guard let name else { return }
        filesVersion += 1
        note("Pairing file imported (\(name)).")
        flash("Pairing file imported", icon: "doc.badge.plus")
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
            flash("Connected to iPhone", icon: "link")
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
        guard await ensureConnected() else { flash("Not connected, open Setup", icon: "exclamationmark.triangle.fill", tint: .orange); return }
        do {
            try await link.setLocation(latitude: c.latitude, longitude: c.longitude)
            simulated = c
            driftCenter = c
            updateDrift()
            show(c, distance: Self.closeZoom)
            note(String(format: "Teleported to %.6f, %.6f", c.latitude, c.longitude))
            flash("Location set", icon: Symbol.teleport)
        } catch {
            note("Teleport failed: \(error.localizedDescription)")
            flash("Teleport failed", icon: "exclamationmark.triangle.fill", tint: .orange)
        }
    }

    // MARK: Drift (natural GPS wobble while teleported)

    /// Starts or stops the wobble to match the toggle and the current state.
    func updateDrift() {
        driftTask?.cancel(); driftTask = nil
        if drift, !isPlaying, simulated != nil, let c = driftCenter {
            driftTask = Task { [weak self] in await self?.runDrift(around: c) }
        } else if !drift, !isPlaying, simulated != nil, let c = driftCenter {
            // Turned off: settle back exactly on the pin.
            Task { [link] in try? await link.setLocation(latitude: c.latitude, longitude: c.longitude) }
        }
        updateKeeper()
    }

    /// After launch in "keep location" mode: wobble around the location that was kept.
    func resumeDrift() {
        guard driftCenter == nil, let s = simulated, isConnected else { return }
        driftCenter = s
        updateDrift()
    }

    /// Mostly stays exactly on the pin. Every few minutes, at random, the fix wanders off a few
    /// metres for a short while and settles back, the way a phone lying still occasionally does.
    private func runDrift(around c: CLLocationCoordinate2D) async {
        func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000)) }
        func send(_ east: Double, _ north: Double) async {
            let lat = c.latitude + north / 111_320
            let lon = c.longitude + east / (111_320 * cos(c.latitude * .pi / 180))
            try? await link.setLocation(latitude: lat, longitude: lon)
        }
        while !Task.isCancelled {
            await sleep(Double.random(in: 45...240))            // steady on the pin
            if Task.isCancelled || isPlaying { return }

            // One episode: drift out, wobble a little, come back.
            let angle = Double.random(in: 0..<(2 * .pi))
            let dist = Double.random(in: 3...12)
            let outSteps = Int.random(in: 4...10), holdSteps = Int.random(in: 3...15), backSteps = Int.random(in: 4...10)
            var east = 0.0, north = 0.0
            for i in 1...outSteps {
                let t = Double(i) / Double(outSteps)
                let ease = t * t * (3 - 2 * t)
                east = cos(angle) * dist * ease + Double.random(in: -0.6...0.6)
                north = sin(angle) * dist * ease + Double.random(in: -0.6...0.6)
                await send(east, north); await sleep(Double.random(in: 1.2...2.0))
                if Task.isCancelled { return }
            }
            let (e0, n0) = (east, north)
            for _ in 0..<holdSteps {
                east = e0 + Double.random(in: -1.2...1.2)
                north = n0 + Double.random(in: -1.2...1.2)
                await send(east, north); await sleep(Double.random(in: 1.2...2.0))
                if Task.isCancelled { return }
            }
            let (e1, n1) = (east, north)
            for i in 1...backSteps {
                let t = Double(i) / Double(backSteps)
                let ease = t * t * (3 - 2 * t)
                await send(e1 * (1 - ease), n1 * (1 - ease)); await sleep(Double.random(in: 1.2...2.0))
                if Task.isCancelled { return }
            }
            await send(0, 0)                                    // exactly back on the pin
        }
    }

    func resetLocation() async {
        stopRoute()
        driftCenter = nil
        driftTask?.cancel(); driftTask = nil
        guard await ensureConnected() else { return }
        let was = simulated
        do {
            try await link.clearLocation()
            simulated = nil
            ignoreRealUntil = Date().addingTimeInterval(4)   // iOS may still report the old fake fix briefly
            recenterOnRealFix = true
            note("Real GPS restored.")
            flash("Real GPS restored", icon: "location.fill")
            if let was { Task { await confirmCleared(was) } }
        } catch {
            note("Reset failed: \(error.localizedDescription)")
            flash("Couldn't reach the iPhone", icon: "exclamationmark.triangle.fill", tint: .orange)
        }
    }

    /// iOS keeps reporting the virtual location until the "clear" really arrives. If it still does
    /// after a few seconds, send the clear again on a fresh connection.
    private func confirmCleared(_ was: CLLocationCoordinate2D) async {
        for attempt in 1...3 {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard simulated == nil, let now = deviceLocation, RouteMath.distance(now, was) < 3 else { return }
            note("iPhone still reports the virtual location; clearing again (\(attempt)).")
            try? await link.clearLocation()
        }
    }

    func savePlace(_ name: String, _ c: CLLocationCoordinate2D) {
        places.insert(SavedPlace(name: name.isEmpty ? "Pin" : name, latitude: c.latitude, longitude: c.longitude), at: 0)
        PlacesStore.save(places)
        flash("Place saved to favourites", icon: "star.fill")
    }

    func deletePlaces(at offsets: IndexSet) {
        places.remove(atOffsets: offsets)
        PlacesStore.save(places)
    }

    // MARK: Location and camera

    func startLocationUpdates() {
        tracker.onUpdate = { [weak self] c in self?.deviceMoved(c) }
        tracker.onHeading = { [weak self] h in self?.compassHeading = h }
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

    /// Metres shown across the visible map for "show me this spot" (teleport, locate).
    static let closeZoom = 150.0

    func show(_ c: CLLocationCoordinate2D, distance: Double = 900, duration: Double = 0.5) {
        camera = CameraCommand(center: c, distance: distance, duration: duration)
    }

    /// The locate button: shows where the phone is, the simulated location while one is active
    /// (during a route it also turns "follow" back on), otherwise the real GPS position.
    func locate() {
        if isPlaying {
            following = true
            if let s = simulated { followCamera(at: s, heading: nil, duration: 0.5) }
            return
        }
        following = false
        if let s = simulated {
            show(s, distance: Self.closeZoom)
        } else if let d = deviceLocation ?? realLocation {
            show(d, distance: Self.closeZoom)
        } else {
            flash("Waiting for your location…", icon: "location.circle")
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
        guard routeTo != nil else { flash("Choose a destination", icon: "exclamationmark.triangle.fill", tint: .orange); return }
        let pts = routePoints
        guard pts.count >= 2 else { flash("Waiting for your location…", icon: "location.circle"); return }
        isBuilding = true
        defer { isBuilding = false }
        do {
            (path, routeETA) = try await RouteMath.buildPath(waypoints: pts, transport: routeStyle.transport)
            note("Route built: \(path.count) points, \(Int(routeLength)) m.")
        } catch {
            path = pts
            note("Directions failed (\(error.localizedDescription)); using straight lines.")
            flash("No street route found, using straight lines", icon: "exclamationmark.triangle.fill", tint: .orange)
        }
        if !isPlaying { camera = CameraCommand(fit: path) }
    }

    func playRoute() async {
        if isPlaying && isPaused { isPaused = false; return }
        guard !isPlaying else { return }
        if path.count < 2 { await buildRoute() }
        guard path.count >= 2 else { return }
        guard await ensureConnected() else { flash("Not connected, open Setup", icon: "exclamationmark.triangle.fill", tint: .orange); return }

        driftTask?.cancel(); driftTask = nil; driftCenter = nil
        if routeStyle == .walk { speedKmh = min(max(speedKmh, 1), 20) }
        isPlaying = true; isPaused = false; progress = 0
        flash(routeStyle == .walk ? "Walking started" : "Driving started",
              icon: routeStyle == .walk ? Symbol.walk : Symbol.carSide)
        following = true
        updateKeeper()
        let route = path
        playTask = Task { [weak self] in
            await self?.runRoute(route)
        }
    }

    /// The green Skip button on the red-light chip: pull away now.
    func skipRedLight() { skipLight = true; redLight = nil }

    func pauseRoute() {
        guard isPlaying else { return }
        isPaused.toggle()
        flash(isPaused ? "Paused" : "Resumed", icon: isPaused ? "pause.circle.fill" : "play.circle.fill")
    }

    /// The panel's Finish during a route: the route ends and the phone stays where it is.
    func endRoute() {
        guard isPlaying else { return }
        stopRoute()
        if let s = simulated { driftCenter = s; updateDrift() }
        note("Route finished early.")
        flash("Finished here · location kept", icon: "flag.checkered")
    }

    func stopRoute() {
        playTask?.cancel(); playTask = nil
        isPlaying = false; isPaused = false
        following = false
        redLight = nil; currentKmh = 0
        // Cancelled here, not later, so a late answer can't reach the next route.
        roadTask?.cancel(); roadTask = nil; roadLoad = nil
        updateKeeper()
    }

    /// Travels the path by the clock: each update (about once a second) moves the position by the
    /// current speed × the real time elapsed. Speeds come from the drive profile (set speed or speed
    /// limits, with gradual acceleration and braking). Time paused, offline or at red lights adds up
    /// separately and never makes the car jump.
    private func runRoute(_ route: [CLLocationCoordinate2D]) async {
        let drive = routeStyle == .drive
        let limits = drive && followLimits, lights = drive && trafficLights
        let fallback = routeETA.flatMap { eta in eta > 0 ? RouteMath.length(route) / eta * 3.6 : nil }
        func build(_ road: DriveProfileBuilder.Road?, log: (String) -> Void) -> DriveProfile {
            DriveProfileBuilder.make(route: route, drive: drive, fixedKmh: speedKmh, limits: limits, lights: lights,
                                     fallbackKmh: fallback, road: road, log: log)
        }

        var profile: DriveProfile
        var loader: Task<Void, Never>?
        roadTask?.cancel(); roadLoad = nil
        if (limits || lights), let cached = await DriveProfileBuilder.cachedRoad(along: route) {
            // Driven before: the road data is in the cache, no waiting.
            note("Road data from the cache: \(cached.data.ways.count) roads, \(cached.data.signals.count) traffic lights.")
            profile = build(cached, log: { [weak self] in self?.note($0) })
        } else {
            // Start straight away at estimated speeds; switch to the real limits when OpenStreetMap
            // answers. Its servers are often busy, so that can take a minute or more.
            profile = build(nil, log: { _ in })
            if limits || lights {
                note("Loading road data; estimated speeds until it arrives.")
                loader = Task { [weak self] in
                    let road = await DriveProfileBuilder.loadRoad(along: route, log: { self?.note($0) })
                    guard !Task.isCancelled else { return }
                    if let road { self?.roadLoad = .loaded(road) } else { self?.roadLoad = .failed }
                }
                roadTask = loader
            }
        }
        defer { loader?.cancel() }
        if Task.isCancelled { return }

        var total = max(profile.total, 1)
        routeTotal = total
        travelled = 0
        var nextStop = 0
        var last = Date()
        var speed = 0.0   // m/s, changes gradually

        func timeLeft() -> Double {
            profile.drivingSecondsLeft(from: travelled, currentKmh: speedKmh)
                + profile.stops.dropFirst(nextStop).reduce(0) { $0 + $1.seconds } + Double(redLight ?? 0)
        }

        while travelled < total {
            if Task.isCancelled { return }
            if isPaused {
                while isPaused { try? await Task.sleep(nanoseconds: 250_000_000); if Task.isCancelled { return } }
                last = Date()
            }
            if let result = roadLoad {
                roadLoad = nil
                switch result {
                case .loaded(let road):
                    profile = build(road, log: { [weak self] in self?.note($0) })
                    total = max(profile.total, 1)
                    routeTotal = total
                    nextStop = profile.stops.firstIndex { $0.at > travelled + 1 } ?? profile.stops.count
                    if limits { flash("Speed limits loaded", icon: "speedometer") }
                    else { flash("Traffic lights loaded", icon: "checkmark.circle.fill") }
                case .failed:
                    if limits {
                        flash("Speed limits unavailable, using estimates", icon: "exclamationmark.triangle.fill", tint: .orange)
                    }
                }
            }
            let (c, heading) = profile.position(at: travelled)
            if !(await send(c)) {
                guard await waitForLink(c) else { return }
                last = Date()
            }
            if following { followCamera(at: c, heading: heading, duration: 1) }
            progress = min(travelled / total, 1)
            secondsLeft = timeLeft()

            // At a red light: wait, then pull away.
            if nextStop < profile.stops.count, travelled >= profile.stops[nextStop].at - 0.5 {
                var wait = Int(profile.stops[nextStop].seconds)
                nextStop += 1
                skipLight = false
                currentKmh = 0; speed = 0
                while wait > 0 && !skipLight {
                    redLight = wait
                    secondsLeft = timeLeft()
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    if Task.isCancelled { redLight = nil; return }
                    if !isPaused { wait -= 1 }
                }
                redLight = nil
                last = Date()
                continue
            }

            try? await Task.sleep(nanoseconds: 1_000_000_000)
            let now = Date()
            let dt = min(now.timeIntervalSince(last), 5)   // cap: after the app was suspended, don't leap
            last = now
            guard !isPaused else { continue }
            // Speed changes gradually, also when the limits arrive or the speed setting changes mid-route.
            let target = max(profile.speed(at: travelled, currentKmh: speedKmh), 1.0)
            speed = min(max(target, speed - 3.5 * dt), speed + 2.5 * dt)
            currentKmh = speed * 3.6
            var next = travelled + speed * dt
            if nextStop < profile.stops.count { next = min(next, profile.stops[nextStop].at) }
            travelled = min(next, total)
        }
        if let end = profile.points.last {
            if !(await send(end)) { guard await waitForLink(end) else { return } }
        }
        travelled = total
        progress = 1
        secondsLeft = 0

        isPlaying = false; isPaused = false
        following = false
        updateKeeper()
        if let end = profile.points.last { driftCenter = end; updateDrift() }
        note("Route finished.")
        flash("Arrived", icon: "flag.checkered")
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
        flash("Connection lost, route paused", icon: "wifi.exclamationmark", tint: .orange)
        defer { linkLost = false }
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if Task.isCancelled { return false }
            if isPaused { continue }   // the user paused too: wait for Resume before retrying
            if await send(c) {
                note("Connection back, route resumed.")
                flash("Connection back, route resumed", icon: "wifi")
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
                           to: to, style: routeStyle, speedKmh: speedKmh,
                           followLimits: followLimits, trafficLights: trafficLights)
        routes.insert(r, at: 0)
        RoutesStore.save(routes)
        flash("Route saved to favourites", icon: "star.fill")
    }

    func deleteRoutes(at offsets: IndexSet) {
        routes.remove(atOffsets: offsets)
        RoutesStore.save(routes)
    }

    /// Puts a favourite route on the map (ready to play).
    /// Favourite place → Drive or Walk there from the current position, starting at once.
    func travel(to p: SavedPlace, style: RouteStyle) async {
        stopRoute()
        mode = .route
        routeStyle = style
        routeFrom = nil
        routeVia = []
        routeTo = RouteStop(name: p.name, p.coordinate)
        progress = 0
        await playRoute()
    }

    func load(_ r: SavedRoute) {
        stopRoute()
        mode = .route
        routeStyle = r.style
        speedKmh = r.style == .walk ? min(r.speedKmh, 20) : r.speedKmh
        if let f = r.followLimits { followLimits = f }
        if let t = r.trafficLights { trafficLights = t }
        routeFrom = r.from
        routeVia = r.via
        routeTo = r.to
        progress = 0
        let pts = routePoints
        if pts.count >= 2 { camera = CameraCommand(fit: pts) }
    }
}


/// A short notification shown above the bottom panel.
struct Toast: Equatable {
    let id = UUID()
    var text: String
    var icon: String
    var tint: Color
    static func == (a: Toast, b: Toast) -> Bool { a.id == b.id }
}
