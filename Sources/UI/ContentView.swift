import SwiftUI
import UniformTypeIdentifiers
import CoreLocation

enum Sheet: String, Identifiable {
    case setup, search, places
    var id: String { rawValue }
}

struct ContentView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.scenePhase) private var scenePhase
    @State private var sheet: Sheet?
    @State private var importingGPX = false

    var body: some View {
        ZStack(alignment: .top) {
            MapView(state: state).ignoresSafeArea()

            topBar
                .padding(.horizontal, 10)
                .padding(.top, 4)

            if let t = state.toast {
                Text(t)
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.ultraThickMaterial, in: Capsule())
                    .padding(.top, 52)
                    .transition(.opacity)
            }
        }
        .safeAreaInset(edge: .bottom) {
            ControlPanel(importGPX: { importingGPX = true }, showPlaces: { sheet = .places })
                .padding(.horizontal, 8)
                .padding(.bottom, 4)
        }
        .animation(.easeInOut(duration: 0.2), value: state.toast)
        .sheet(item: $sheet) { s in
            Group {
                switch s {
                case .setup: SetupView()
                case .search: SearchView()
                case .places: PlacesView()
                }
            }
            .environmentObject(state)
        }
        .fileImporter(isPresented: $importingGPX, allowedContentTypes: [UTType(filenameExtension: "gpx") ?? .xml, .xml, .data]) { result in
            if case .success(let url) = result { state.loadGPX(url) }
        }
        .task {
            await state.importPairing()   // a file dropped into WanderPort's Files folder
            if StoredFile.pairing.exists && !state.isConnected { await state.connect() }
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

            roundButton("magnifyingglass") { sheet = .search }
            roundButton("star") { sheet = .places }
            roundButton("gearshape") { sheet = .setup }
        }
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
