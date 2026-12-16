import SwiftUI
import UniformTypeIdentifiers
import CoreLocation

enum Sheet: Identifiable {
    case setup, places
    case search(SearchPurpose)
    var id: String {
        switch self {
        case .setup: return "setup"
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

            VStack(spacing: 6) {
                topBar
                if state.simulated != nil { simulationChip }
            }
            .padding(.horizontal, 10)
            .padding(.top, 4)

            if let t = state.toast {
                Text(t)
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.ultraThickMaterial, in: Capsule())
                    .padding(.top, 92)
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .bottomTrailing) { locateButton.padding(.trailing, 12).padding(.bottom, 10) }
        .safeAreaInset(edge: .bottom) {
            ControlPanel(search: { sheet = .search($0) })
                .padding(.horizontal, 8)
                .padding(.bottom, 4)
        }
        .animation(.easeInOut(duration: 0.2), value: state.toast)
        .sheet(item: $sheet) { s in
            Group {
                switch s {
                case .setup: SetupView()
                case .search(let purpose): SearchView(purpose: purpose)
                case .places: PlacesView()
                }
            }
            .environmentObject(state)
        }
        .animation(.easeInOut(duration: 0.2), value: state.simulated != nil)
        .task {
            state.startLocationUpdates()
            await state.importPairing()   // a file dropped into WanderPort's Files folder
            if StoredFile.pairing.exists && !state.isConnected { await state.connect() }
            await state.restoreRealGPSOnLaunch()
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active { Task { await state.importPairing() } }
        }
        .onOpenURL { url in   // "Open in WanderPort" from Files, Mail or AirDrop
            Task { await state.importPairing(from: url) }
        }
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            Button { sheet = .setup } label: {
                HStack(spacing: 6) {
                    Circle().fill(statusColor).frame(width: 9, height: 9)
                    Text(statusText).font(.footnote.weight(.medium)).lineLimit(1)
                }
                .padding(.horizontal, 10).frame(height: 36)
                .background(.ultraThickMaterial, in: Capsule())
            }
            .buttonStyle(.plain)

            Spacer(minLength: 0)

            roundButton("magnifyingglass") { sheet = .search(.place) }
            roundButton("star") { sheet = .places }
            roundButton("gearshape") { sheet = .setup }
        }
    }

    /// Shown while a simulated location is active; Stop restores the real GPS.
    private var simulationChip: some View {
        HStack(spacing: 8) {
            Image(systemName: state.isPlaying ? "location.north.line.fill" : "mappin.and.ellipse")
                .foregroundStyle(Color.wpBlue)
            Text(state.linkLost ? "Connection lost · retrying" : state.isPlaying ? "Simulating route" : "Simulated location")
                .font(.footnote.weight(.medium))
            Button {
                Task { await state.resetLocation() }
            } label: {
                Text("Stop").font(.footnote.weight(.semibold))
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Color.red.opacity(0.85), in: Capsule())
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, 12).padding(.trailing, 5).frame(height: 34)
        .background(.ultraThickMaterial, in: Capsule())
        .frame(maxWidth: .infinity, alignment: .leading)
        .transition(.opacity)
    }

    /// Locate button: back to the real location; during a route, follow / unlock the map.
    private var locateButton: some View {
        Button { state.locate() } label: {
            Image(systemName: state.isPlaying ? (state.following ? "location.north.line.fill" : "location.north.line")
                                               : (state.simulated == nil ? "location" : "location.fill"))
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Color.wpBlue)
                .frame(width: 44, height: 44)
                .background(.ultraThickMaterial, in: Circle())
                .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
        }
        .buttonStyle(.plain)
    }

    private func roundButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 15, weight: .semibold))
                .frame(width: 36, height: 36)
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
