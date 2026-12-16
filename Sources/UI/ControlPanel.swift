import SwiftUI
import CoreLocation

/// Compact bottom card. Sized to stay under ~230pt so the map stays usable on a 4.7" iPhone 8.
struct ControlPanel: View {
    @EnvironmentObject var state: AppState
    var importGPX: () -> Void
    var showPlaces: () -> Void
    @State private var naming = false
    @State private var placeName = ""

    var body: some View {
        VStack(spacing: 8) {
            Picker("Mode", selection: $state.mode) {
                ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)

            if state.mode == .teleport { teleport } else { route }
        }
        .padding(10)
        .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .alert("Save place", isPresented: $naming) {
            TextField("Name", text: $placeName)
            Button("Save") { if let t = state.target { state.savePlace(placeName, t) } }
            Button("Cancel", role: .cancel) {}
        }
    }

    // MARK: Teleport

    private var teleport: some View {
        VStack(spacing: 8) {
            Text(targetText)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1).minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 8) {
                Button {
                    if let t = state.target { Task { await state.teleport(to: t) } }
                } label: {
                    Label("Teleport", systemImage: "location.north.line.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.wpGradient)
                .disabled(state.target == nil)

                Button {
                    placeName = ""; naming = true
                } label: { Image(systemName: "star") }
                .buttonStyle(.bordered)
                .disabled(state.target == nil)

                Button(role: .destructive) {
                    Task { await state.resetLocation() }
                } label: { Label("Real GPS", systemImage: "arrow.uturn.backward").labelStyle(.iconOnly) }
                .buttonStyle(.bordered)
            }
            .controlSize(.large)
        }
    }

    private var targetText: String {
        guard let t = state.target else { return "Long‑press the map to drop a pin" }
        return String(format: "Pin  %.6f, %.6f", t.latitude, t.longitude)
    }

    // MARK: Route

    private var route: some View {
        VStack(spacing: 8) {
            HStack {
                Text(routeSummary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Picker("Style", selection: $state.routeStyle) {
                    ForEach(RouteStyle.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.menu)
                .font(.caption)
                .disabled(state.isPlaying)
                .onChange(of: state.routeStyle) { _ in state.path = [] }
            }

            HStack(spacing: 6) {
                Image(systemName: "speedometer").foregroundStyle(.secondary).font(.caption)
                Slider(value: $state.speedKmh, in: 1...120, step: 1)
                Text("\(Int(state.speedKmh)) km/h").font(.caption.monospacedDigit()).frame(width: 62, alignment: .trailing)
            }

            if state.isPlaying {
                ProgressView(value: state.progress).tint(.wpBlue)
            }

            HStack(spacing: 6) {
                if state.isPlaying {
                    Button { state.pauseRoute() } label: {
                        Label(state.isPaused ? "Resume" : "Pause",
                              systemImage: state.isPaused ? "play.fill" : "pause.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.wpGradient)
                    Button(role: .destructive) { state.stopRoute() } label: { Image(systemName: "stop.fill") }
                        .buttonStyle(.bordered)
                } else {
                    Button { Task { await state.playRoute() } } label: {
                        Label(state.isBuilding ? "Building…" : "Play", systemImage: "play.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.wpGradient)
                    .disabled(state.waypoints.count < 2 || state.isBuilding)

                    Button { state.undoWaypoint() } label: { Image(systemName: "arrow.uturn.backward") }
                        .buttonStyle(.bordered).disabled(state.waypoints.isEmpty)
                    Button(role: .destructive) { state.clearRoute() } label: { Image(systemName: "trash") }
                        .buttonStyle(.bordered).disabled(state.waypoints.isEmpty)
                    Button { importGPX() } label: { Image(systemName: "square.and.arrow.down") }
                        .buttonStyle(.bordered)
                }
                Toggle(isOn: $state.loopRoute) { Image(systemName: "repeat") }
                    .toggleStyle(.button)
                    .buttonStyle(.bordered)
            }
            .controlSize(.large)
        }
    }

    private var routeSummary: String {
        let n = state.waypoints.count
        if n == 0 { return "Long‑press map to add stops" }
        let km = state.routeLength / 1000
        let mins = km / max(state.speedKmh, 0.5) * 60
        return String(format: "%d stops · %.2f km · ~%.0f min", n, km, mins)
    }
}
