import SwiftUI
import CoreLocation

/// Compact bottom card. Sized to stay under ~230pt so the map stays usable on a 4.7" iPhone 8.
struct ControlPanel: View {
    @EnvironmentObject var state: AppState
    var search: (SearchPurpose) -> Void
    @State private var naming = false
    @State private var placeName = ""
    @State private var namingRoute = false
    @State private var routeName = ""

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
        .alert("Save route", isPresented: $namingRoute) {
            TextField(state.defaultRouteName, text: $routeName)
            Button("Save") { state.saveRoute(routeName) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(state.routeStyle.rawValue) · \(Int(state.speedKmh)) km/h")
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
            if !state.isPlaying {
                VStack(spacing: 0) {
                    endpoint(icon: "circle.fill", tint: .wpBlue,
                             text: state.routeFrom?.name ?? "Current location", placeholder: false) { search(.routeFrom) }
                    if !state.routeVia.isEmpty {
                        Text("+ \(state.routeVia.count) stop\(state.routeVia.count == 1 ? "" : "s")")
                            .font(.caption2).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 28)
                    }
                    Divider().padding(.leading, 28)
                    endpoint(icon: "flag.checkered", tint: .wpIndigo,
                             text: state.routeTo?.name ?? "Choose destination", placeholder: state.routeTo == nil) { search(.routeTo) }
                }
                .padding(.horizontal, 10)
                .background(Color(.secondarySystemBackground).opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
            }

            HStack(spacing: 8) {
                Picker("Method", selection: $state.routeStyle) {
                    ForEach(RouteStyle.allCases) { Image(systemName: $0.icon).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(width: 96)
                .disabled(state.isPlaying)
                Slider(value: $state.speedKmh, in: 1...150, step: 1)
                Text("\(Int(state.speedKmh)) km/h").font(.caption.monospacedDigit()).frame(width: 58, alignment: .trailing)
            }

            if state.isPlaying {
                ProgressView(value: state.progress).tint(.wpBlue)
            }
            Text(routeSummary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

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
                        Label(state.isBuilding ? "Building…" : "Start", systemImage: "play.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.wpGradient)
                    .disabled(state.routeTo == nil || state.isBuilding)

                    Button { routeName = ""; namingRoute = true } label: { Image(systemName: "star") }
                        .buttonStyle(.bordered).disabled(state.routeTo == nil)
                    Button(role: .destructive) { state.clearRoute() } label: { Image(systemName: "trash") }
                        .buttonStyle(.bordered).disabled(state.routeTo == nil && state.routeFrom == nil)
                }
            }
            .controlSize(.large)
        }
    }

    private func endpoint(icon: String, tint: Color, text: String, placeholder: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.caption).foregroundStyle(tint).frame(width: 18)
                Text(text).font(.subheadline).lineLimit(1)
                    .foregroundStyle(placeholder ? Color.secondary : Color.primary)
                Spacer(minLength: 0)
            }
            .frame(height: 34)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var routeSummary: String {
        if state.isPlaying {
            let left = max(state.routeTotal - state.travelled, 0)
            let secs = left / (max(state.speedKmh, 0.5) / 3.6)
            let arrive = Date().addingTimeInterval(secs).formatted(date: .omitted, time: .shortened)
            let time = secs < 60 ? "<1 min" : secs < 3600 ? "\(Int(secs / 60)) min"
                : String(format: "%d h %02d min", Int(secs) / 3600, Int(secs) % 3600 / 60)
            let dist = left < 1000 ? "\(Int(left)) m" : String(format: "%.1f km", left / 1000)
            return "\(dist) left · \(time) · arrive \(arrive)"
        }
        guard state.routeTo != nil else { return "Pick a destination, or long‑press the map" }
        let km = state.routeLength / 1000
        let mins = km / max(state.speedKmh, 0.5) * 60
        let kind = state.path.count >= 2 ? "" : "≈ "
        return String(format: "%@%.1f km · ~%.0f min %@", kind, km, mins, state.routeStyle == .drive ? "driving" : "walking")
    }
}
