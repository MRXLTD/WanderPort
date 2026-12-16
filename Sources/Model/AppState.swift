import Foundation
import CoreLocation
import MapKit
import SwiftUI

enum Mode: String, CaseIterable, Identifiable {
    case teleport = "Teleport"
    case route = "Route"
    var id: String { rawValue }
}

enum RouteStyle: String, CaseIterable, Identifiable {
    case straight = "Straight"
    case walk = "Walk"
    case drive = "Drive"
    var id: String { rawValue }
    var transport: MKDirectionsTransportType? {
        switch self {
        case .straight: return nil
        case .walk: return .walking
        case .drive: return .automobile
        }
    }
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
    @Published var keepAlive = UserDefaults.standard.object(forKey: "keepAlive") as? Bool ?? true {
        didSet { UserDefaults.standard.set(keepAlive, forKey: "keepAlive") }
    }
    @Published var useBuiltInTunnel = UserDefaults.standard.object(forKey: "useBuiltInTunnel") as? Bool ?? true {
        didSet { UserDefaults.standard.set(useBuiltInTunnel, forKey: "useBuiltInTunnel"); startTunnelIfNeeded() }
    }
    @Published var keepTunnelAlive = UserDefaults.standard.bool(forKey: "keepTunnelAlive") {
        didSet { UserDefaults.standard.set(keepTunnelAlive, forKey: "keepTunnelAlive"); updateKeeper() }
    }
    @Published var probing = false
    @Published var probeSummary: String?
    @Published var filesVersion = 0 // bumps when an imported file changes, to refresh Setup
    @Published var log: [String] = []

    // Map / teleport
    @Published var mode: Mode = .teleport
    @Published var target: CLLocationCoordinate2D?
    @Published var simulated: CLLocationCoordinate2D?
    @Published var focus: CLLocationCoordinate2D?   // map recenters when this changes
    @Published var places: [SavedPlace] = PlacesStore.load()
    @Published var toast: String?

    // Route
    @Published var waypoints: [CLLocationCoordinate2D] = []
    @Published var path: [CLLocationCoordinate2D] = []
    @Published var routeStyle: RouteStyle = .walk
    @Published var speedKmh = UserDefaults.standard.object(forKey: "speedKmh") as? Double ?? 5 {
        didSet { UserDefaults.standard.set(speedKmh, forKey: "speedKmh") }
    }
    @Published var loopRoute = UserDefaults.standard.bool(forKey: "loopRoute") {
        didSet { UserDefaults.standard.set(loopRoute, forKey: "loopRoute") }
    }
    @Published var isBuilding = false
    @Published var isPlaying = false
    @Published var isPaused = false
    @Published var progress: Double = 0   // 0...1

    private let link = DeviceLink()
    private let keeper = BackgroundKeeper()
    private var peer: LoopbackPeer?
    private lazy var peerKeys = PeerKeys.loadOrCreate(at: StoredFile.directory.appendingPathComponent("wireguard-keys.json"))
    private var playTask: Task<Void, Never>?

    var isConnected: Bool { if case .connected = connection { return true }; return false }
    var routeLength: CLLocationDistance { RouteMath.length(path.isEmpty ? waypoints : path) }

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

    // MARK: Built-in loopback tunnel (WireGuard peer)

    /// Starts the WireGuard peer if it's enabled and not already listening (call on launch and on foreground).
    func startTunnelIfNeeded() {
        guard useBuiltInTunnel else {
            if peer?.isRunning == true { peer?.stop(); note("Built-in WireGuard peer stopped.") }
            updateKeeper()
            return
        }
        if peer == nil { peer = LoopbackPeer(staticKey: peerKeys.peerKey, allowedClient: peerKeys.clientPublic) }
        guard let peer, !peer.isRunning else { return }
        do {
            try peer.start()
            note("WireGuard peer listening on 127.0.0.1:\(peer.port).")
        } catch {
            note("WireGuard peer failed: \(error.localizedDescription)")
        }
        updateKeeper()
    }

    var tunnelStats: LoopbackPeer.Stats? { useBuiltInTunnel ? peer?.stats : nil }
    var tunnelPort: UInt16 { peer?.port ?? 51821 }

    /// Writes the WireGuard profile for the official WireGuard app and returns its URL.
    func tunnelConfigFile() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("WanderPort.conf")
        try? peerKeys.wireGuardConfig(port: tunnelPort).write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// Background location keeps the process (and the peer) alive while a route plays,
    /// or all the time when the user wants other apps such as SideStore to use the tunnel.
    private func updateKeeper() {
        let need = (isPlaying && keepAlive) || (useBuiltInTunnel && keepTunnelAlive)
        if need { keeper.start() } else { keeper.stop() }
    }

    // MARK: Direct connection test (no VPN)

    /// Tries to reach lockdownd at every local address without a VPN, logs each answer,
    /// and switches the device address to the first one that gives a working session.
    func runDirectProbe() async {
        guard !probing else { return }
        probing = true
        probeSummary = nil
        defer { probing = false }

        let pairing = StoredFile.pairing.load()
        let candidates = DirectProbe.candidates()
        note("Direct test (no VPN): trying \(candidates.count) addresses…")
        if pairing == nil { note("  No pairing file yet: only checking whether the port answers.") }

        var openPorts: [DirectProbe.Candidate] = []
        var working: (DirectProbe.Candidate, String)?
        for c in candidates {
            let tcp = await DirectProbe.tcp(c.address)
            note("  \(c.label) \(c.address): \(tcp)")
            guard tcp == .open else { continue }
            openPorts.append(c)
            guard let pairing else { continue }
            do {
                let version = try await link.probe(pairing: pairing, address: c.address)
                note("    ✅ lockdown session works (iOS \(version))")
                if working == nil { working = (c, version) }
            } catch {
                note("    ❌ \(error.localizedDescription)")
            }
        }

        if let c = working?.0 {
            host = c.address
            probeSummary = "Works without a VPN via \(c.label). Device address set to \(c.address)."
            note("Direct test: SUCCESS via \(c.label) \(c.address). Device address updated.")
            flash("No VPN needed!")
        } else if !openPorts.isEmpty && pairing == nil {
            probeSummary = "The port answered at \(openPorts.map(\.address).joined(separator: ", ")). Import your pairing file and run the test again."
            note("Direct test: port open but untested (no pairing file).")
        } else if !openPorts.isEmpty {
            probeSummary = "The port answered, but iOS refused the session. See the log; a VPN is still needed."
            note("Direct test: port reachable but session refused.")
        } else {
            probeSummary = "iOS blocked every direct address. A loopback VPN is still needed."
            note("Direct test: no direct route.")
        }
    }

    // MARK: Connection

    func connect() async {
        guard connection != .connecting else { return }
        guard let pairing = StoredFile.pairing.load() else {
            connection = .failed(LinkError.noPairingFile.localizedDescription); return
        }
        startTunnelIfNeeded()
        connection = .connecting
        note("Connecting to \(host)…")
        do {
            let r = try await link.connect(pairing: pairing, host: host,
                                           image: StoredFile.image.load(),
                                           signature: StoredFile.signature.load())
            connection = .connected(r.iosVersion)
            note("Connected. iOS \(r.iosVersion). Developer image \(r.imageWasAlreadyMounted ? "already mounted" : "mounted now").")
        } catch {
            let msg = error.localizedDescription
            connection = .failed(msg)
            note("Connect failed: \(msg)")
        }
    }

    func disconnect() async {
        stopRoute()
        await link.disconnect()
        connection = .disconnected
        note("Disconnected.")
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

    // MARK: Map input

    func mapLongPress(_ c: CLLocationCoordinate2D) {
        switch mode {
        case .teleport: target = c
        case .route:
            guard !isPlaying else { return }
            waypoints.append(c); path = []
        }
    }

    // MARK: Route

    func undoWaypoint() { if !waypoints.isEmpty { waypoints.removeLast(); path = [] } }
    func clearRoute() { stopRoute(); waypoints = []; path = []; progress = 0 }

    func loadGPX(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { flash("Can't read file"); return }
        let pts = GPXReader.read(data)
        guard pts.count >= 2 else { flash("No track points in GPX"); return }
        stopRoute()
        mode = .route
        waypoints = pts
        path = pts          // GPX is already a dense path
        routeStyle = .straight
        focus = pts.first
        note("Loaded GPX with \(pts.count) points.")
    }

    func buildRoute() async {
        guard waypoints.count >= 2 else { flash("Add 2+ waypoints (long‑press map)"); return }
        isBuilding = true
        defer { isBuilding = false }
        do {
            path = try await RouteMath.buildPath(waypoints: waypoints, transport: routeStyle.transport)
            note("Route built: \(path.count) points, \(Int(routeLength)) m.")
        } catch {
            path = waypoints
            note("Directions failed (\(error.localizedDescription)); using straight lines.")
            flash("Using straight lines")
        }
    }

    func playRoute() async {
        if isPlaying && isPaused { isPaused = false; return }
        guard !isPlaying else { return }
        if path.count < 2 { await buildRoute() }
        guard path.count >= 2 else { return }
        guard await ensureConnected() else { flash("Not connected, open Setup"); return }

        isPlaying = true; isPaused = false; progress = 0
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
        updateKeeper()
    }

    /// Walks the path at the chosen speed, sending one update per second.
    private func runRoute(_ route: [CLLocationCoordinate2D]) async {
        let total = max(RouteMath.length(route), 1)
        let tick: Double = 1.0
        repeat {
            var travelled: Double = 0
            for (a, b) in zip(route, route.dropFirst()) {
                let seg = RouteMath.distance(a, b)
                var along: Double = 0
                while along < seg {
                    if Task.isCancelled { return }
                    while isPaused { try? await Task.sleep(nanoseconds: 250_000_000); if Task.isCancelled { return } }
                    let c = RouteMath.interpolate(a, b, seg > 0 ? along / seg : 1)
                    await send(c)
                    progress = min((travelled + along) / total, 1)
                    try? await Task.sleep(nanoseconds: UInt64(tick * 1_000_000_000))
                    along += max(speedKmh, 0.5) / 3.6 * tick
                }
                travelled += seg
            }
            if let last = route.last { await send(last) }
            progress = 1
        } while loopRoute && !Task.isCancelled

        isPlaying = false; isPaused = false
        updateKeeper()
        note("Route finished.")
        flash("Route finished")
    }

    private func send(_ c: CLLocationCoordinate2D) async {
        do {
            try await link.setLocation(latitude: c.latitude, longitude: c.longitude)
            simulated = c
        } catch {
            note("Update failed: \(error.localizedDescription)")
        }
    }
}
