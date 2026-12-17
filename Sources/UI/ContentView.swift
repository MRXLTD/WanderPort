import SwiftUI
import UniformTypeIdentifiers
import CoreLocation

enum Sheet: Identifiable {
    case settings(SettingsPage?)
    case places
    case search(SearchPurpose)
    var id: String {
        switch self {
        case .settings: return "settings"
        case .places: return "places"
        case .search(let p): return "search-\(p.rawValue)"
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.scenePhase) private var scenePhase
    @State private var sheet: Sheet?

    var body: some View {
        ZStack(alignment: .top) {
            MapView(state: state).ignoresSafeArea()

            VStack(spacing: 8) {
                topBar
                HStack(alignment: .top, spacing: 8) {
                    if state.simulated != nil { simulationChip }
                    Spacer(minLength: 0)
                    compassButton
                    locateButton
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 4)
            .background(GeometryReader { g in
                Color.clear
                    .onAppear { setTopInset(g.frame(in: .global).maxY) }
                    .onChange(of: g.frame(in: .global).maxY) { setTopInset($0) }
            })

            // Notifications sit just above the bottom panel.
            VStack {
                Spacer()
                if let t = state.toast {
                    HStack(spacing: 8) {
                        Image(systemName: t.icon).foregroundStyle(t.tint)
                        Text(t.text).lineLimit(2)
                    }
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 16).padding(.vertical, 11)
                    .background(.ultraThickMaterial, in: Capsule())
                    .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
                    .padding(.bottom, 10).padding(.horizontal, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .id(t.id)
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            ControlPanel(search: { sheet = .search($0) })
                .padding(.horizontal, 8)
                .padding(.bottom, 4)
                .background(GeometryReader { g in
                    Color.clear
                        .onAppear { setBottomInset(g.frame(in: .global).minY) }
                        .onChange(of: g.frame(in: .global).minY) { setBottomInset($0) }
                })
        }
        .animation(.easeInOut(duration: 0.2), value: state.toast)
        .modifier(TwoFactorPrompt(signing: state.signing))
        .sheet(item: $sheet) { s in
            Group {
                switch s {
                case .settings(let page): SettingsView(start: page)
                case .search(let purpose): SearchView(purpose: purpose)
                case .places: PlacesView()
                }
            }
            .environmentObject(state)
            .preferredColorScheme(state.appearance.scheme)
        }
        .animation(.easeInOut(duration: 0.2), value: state.simulated != nil)
        .task {
            if let scene = Demo.scene {   // README screenshots (Simulator only)
                if let s = await state.startDemo(scene) { sheet = s }
                Demo.markReady(scene)
                return
            }
            state.startLocationUpdates()
            await state.importPairing()   // a file dropped into WanderPort's Files folder
            if StoredFile.pairing.exists && !state.isConnected { await state.connect() }
            await state.restoreRealGPSOnLaunch()
            await state.signingCheck()
            state.resumeDrift()
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active && !Demo.active { Task { await state.importPairing(); await state.signingCheck() } }
        }
        .onOpenURL { url in   // "Open in WanderPort" from Files, Mail or AirDrop
            Task { await state.importPairing(from: url) }
        }
    }

    /// Keeps the map's idea of its visible area in step with the overlays.
    private func setTopInset(_ maxY: CGFloat) {
        if abs(state.mapInsets.top - maxY) > 1 { state.mapInsets.top = maxY }
    }

    private func setBottomInset(_ panelTop: CGFloat) {
        let screen = UIScreen.main.bounds.height
        let covered = max(screen - panelTop, 0)
        if abs(state.mapInsets.bottom - covered) > 1 { state.mapInsets.bottom = covered }
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            Button { sheet = .settings(.setup) } label: {
                HStack(spacing: 8) {
                    Circle().fill(statusColor).frame(width: 11, height: 11)
                    Text(statusText).font(.subheadline.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
                }
                .padding(.horizontal, 14).frame(height: 46)
                .background(.ultraThickMaterial, in: Capsule())
            }
            .buttonStyle(.plain)

            Spacer(minLength: 0)

            roundButton("magnifyingglass") { sheet = .search(.place) }
            roundButton("star") { sheet = .places }
            roundButton("gearshape") { sheet = .settings(nil) }
        }
    }

    /// Shown while a simulated location is active; Stop restores the real GPS.
    private var simulationChip: some View {
        HStack(spacing: 10) {
            if state.redLight != nil {
                TrafficLightIcon(lit: 0).frame(width: 11, height: 22)
            } else if state.isPlaying {
                // A car bobbing along, or a person walking; still when paused.
                Group {
                    if state.routeStyle == .walk {
                        WalkingFigure(moving: !state.isPaused && !state.linkLost)
                    } else {
                        DrivingCar(moving: !state.isPaused && !state.linkLost)
                    }
                }
                .foregroundStyle(Color.wpBlue)
            } else {
                Image(systemName: Symbol.teleport).foregroundStyle(Color.wpBlue)
            }
            Text(chipText)
                .font(.subheadline.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
            if state.redLight != nil {
                Button { state.skipRedLight() } label: {
                    Text("Skip").font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14).frame(height: 34)
                        .background(Color.green.opacity(0.9), in: Capsule())
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            } else if !state.isPlaying {   // during a route, the panel's Pause/Stop control it
                Button {
                    Task { await state.resetLocation() }
                } label: {
                    Text("Stop").font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14).frame(height: 34)
                        .background(Color.red.opacity(0.85), in: Capsule())
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.leading, 14).padding(.trailing, state.isPlaying && state.redLight == nil ? 14 : 6).frame(height: 46)
        .background(.ultraThickMaterial, in: Capsule())
        .transition(.opacity)
    }

    private var chipText: String {
        if state.linkLost { return "Connection lost · retrying" }
        if let r = state.redLight { return "Red light · \(r) s" }
        return state.isPlaying ? (state.routeStyle == .walk ? "Walking route" : "Driving route") : "Virtual location"
    }

    /// Compass button: north up, or the map turns with the phone.
    private var compassButton: some View {
        Button { state.headingUp.toggle() } label: {
            CompassRose()
                .frame(width: 34, height: 34)
                .rotationEffect(.degrees(state.headingUp ? -state.compassHeading : 0))
                .animation(.easeOut(duration: 0.2), value: state.compassHeading)
                .frame(width: 46, height: 46)
                .background(.ultraThickMaterial, in: Circle())
                .overlay(Circle().stroke(state.headingUp ? Color.wpBlue : Color.clear, lineWidth: 2))
        }
        .buttonStyle(.plain)
    }

    /// Locate button: centers on the simulated location while one is active, otherwise on the real GPS.
    private var locateButton: some View {
        Button { state.locate() } label: {
            Image(systemName: state.following ? "location.fill" : "location")
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(Color.wpBlue)
                .frame(width: 46, height: 46)
                .background(.ultraThickMaterial, in: Circle())
        }
        .buttonStyle(.plain)
    }

    private func roundButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 19, weight: .semibold))
                .frame(width: 46, height: 46)
                .background(.ultraThickMaterial, in: Circle())
        }
        .buttonStyle(.plain)
    }

    private var statusColor: Color {
        switch state.connection {
        case .connected: return .green
        case .connecting: return .orange
        case .failed: return .red
        case .disconnected: return .gray
        }
    }

    private var statusText: String {
        switch state.connection {
        case .connected(let v): return "Connected · iOS \(v)"
        case .connecting: return "Connecting…"
        case .failed: return "Not connected, tap"
        case .disconnected: return StoredFile.pairing.exists ? "Disconnected, tap" : "Set up, tap here"
        }
    }
}


/// A compass rose: a four-point star with a red north point and an "N" above it.
/// Turned so it always points at real north.
struct CompassRose: View {
    var body: some View {
        GeometryReader { g in
            let r = min(g.size.width, g.size.height) / 2
            let c = CGPoint(x: g.size.width / 2, y: g.size.height / 2)
            ZStack {
                // East/west points.
                Star(points: [.init(x: 1, y: 0), .init(x: -1, y: 0)], long: r * 0.62, short: r * 0.16, center: c)
                    .fill(Color.secondary.opacity(0.55))
                // South point.
                Star(points: [.init(x: 0, y: 1)], long: r * 0.62, short: r * 0.2, center: c)
                    .fill(Color.secondary.opacity(0.85))
                // North point.
                Star(points: [.init(x: 0, y: -1)], long: r * 0.62, short: r * 0.2, center: c)
                    .fill(Color.red)
                Text("N")
                    .font(.system(size: r * 0.5, weight: .heavy, design: .rounded))
                    .foregroundStyle(Color.red)
                    .position(x: c.x, y: c.y - r * 0.82)
            }
        }
    }

    /// Kite-shaped points from the centre outwards.
    private struct Star: Shape {
        let points: [CGPoint]   // unit directions
        let long: CGFloat
        let short: CGFloat
        let center: CGPoint

        func path(in rect: CGRect) -> Path {
            var p = Path()
            for d in points {
                let side = CGPoint(x: -d.y, y: d.x)
                p.move(to: CGPoint(x: center.x + d.x * long, y: center.y + d.y * long))
                p.addLine(to: CGPoint(x: center.x + side.x * short, y: center.y + side.y * short))
                p.addLine(to: center)
                p.addLine(to: CGPoint(x: center.x - side.x * short, y: center.y - side.y * short))
                p.closeSubpath()
            }
            return p
        }
    }
}
