import SwiftUI
import CoreLocation

/// Bottom card: Teleport or Route.
struct ControlPanel: View {
    @EnvironmentObject var state: AppState
    var search: (SearchPurpose) -> Void
    @State private var naming = false
    @State private var placeName = ""
    @State private var namingRoute = false
    @State private var routeName = ""

    var body: some View {
        VStack(spacing: 10) {
            BigSegment(selection: $state.mode, options: Mode.allCases.map { ($0, Text($0.rawValue)) })
                .disabled(state.isPlaying)

            // Teleport sits to the left of Route: switching slides the forms sideways.
            ZStack {
                if state.mode == .teleport {
                    teleport.transition(.move(edge: .leading).combined(with: .opacity))
                } else {
                    route.transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
        }
        .padding(12)
        .clipped()
        .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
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
            Text(routeSettingsText)
        }
    }

    // MARK: Teleport

    private var teleport: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                chip("Drift", icon: "dot.radiowaves.left.and.right", on: $state.drift)
                Spacer(minLength: 0)
            }
            Text(targetText)
                .font(.subheadline.monospacedDigit())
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

    private var drive: Bool { state.routeStyle == .drive }

    private var route: some View {
        VStack(spacing: 10) {
            if !state.isPlaying {
                VStack(spacing: 0) {
                    endpoint(icon: "circle.fill", tint: .wpBlue,
                             text: state.routeFrom?.name ?? "Current location", placeholder: false) { search(.routeFrom) }
                    if !state.routeVia.isEmpty {
                        Text("+ \(state.routeVia.count) stop\(state.routeVia.count == 1 ? "" : "s")")
                            .font(.caption).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 34)
                    }
                    Divider().padding(.leading, 34)
                    endpoint(icon: "flag.checkered", tint: .wpIndigo,
                             text: state.routeTo?.name ?? "Choose destination", placeholder: state.routeTo == nil) { search(.routeTo) }
                }
                .padding(.horizontal, 12)
                .background(Color(.secondarySystemBackground).opacity(0.7), in: RoundedRectangle(cornerRadius: 12))

                HStack(spacing: 8) {
                    BigSegment(selection: $state.routeStyle,
                               options: RouteStyle.allCases.map { ($0, Text(Image(systemName: $0.icon))) })
                        .frame(width: 104)
                    if drive {
                        chip("Limits", icon: "speedometer", on: $state.followLimits)
                        chip("Lights", icon: "light.beacon.max", on: $state.trafficLights)
                    }
                    Spacer(minLength: 0)
                }
            }

            if !(drive && state.followLimits) {
                HStack(spacing: 10) {
                    Image(systemName: state.routeStyle.icon).foregroundStyle(.secondary)
                    Slider(value: $state.speedKmh, in: 1...150, step: 1)
                    Text("\(Int(state.speedKmh)) km/h").font(.subheadline.monospacedDigit())
                        .frame(width: 74, alignment: .trailing)
                }
            }

            if state.isPlaying {
                ProgressView(value: state.progress).tint(.wpBlue)
            }
            Text(routeSummary).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 8) {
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
            HStack(spacing: 12) {
                Image(systemName: icon).font(.subheadline).foregroundStyle(tint).frame(width: 22)
                Text(text).font(.body).lineLimit(1)
                    .foregroundStyle(placeholder ? Color.secondary : Color.primary)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .frame(height: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// An on/off capsule for drive options.
    private func chip(_ title: String, icon: String, on: Binding<Bool>) -> some View {
        Button { on.wrappedValue.toggle() } label: {
            HStack(spacing: 5) {
                Image(systemName: icon)
                Text(title).lineLimit(1)
            }
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 11).frame(height: 38)
            .foregroundStyle(on.wrappedValue ? Color.white : Color.primary)
            .background(on.wrappedValue ? AnyShapeStyle(Color.wpBlue) : AnyShapeStyle(Color(.tertiarySystemFill)),
                        in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private var routeSettingsText: String {
        var parts = [state.routeStyle.rawValue]
        parts.append(drive && state.followLimits ? "speed limits" : "\(Int(state.speedKmh)) km/h")
        if drive && state.trafficLights { parts.append("traffic lights") }
        return parts.joined(separator: " · ")
    }

    private var routeSummary: String {
        if state.isPlaying {
            if state.preparing { return "Loading speed limits and traffic lights…" }
            let left = max(state.routeTotal - state.travelled, 0)
            let secs = state.secondsLeft
            let arrive = Date().addingTimeInterval(secs).formatted(date: .omitted, time: .shortened)
            let dist = left < 1000 ? "\(Int(left)) m" : String(format: "%.1f km", left / 1000)
            let speed = state.isPaused || state.linkLost ? 0 : Int(state.currentKmh.rounded())
            return "\(dist) left · \(Self.duration(secs)) · \(speed) km/h · arrive \(arrive)"
        }
        guard state.routeTo != nil else { return "Pick a destination, or long‑press the map" }
        let km = state.routeLength / 1000
        let kind = state.path.count >= 2 ? "" : "≈ "
        var secs = km / max(state.speedKmh, 0.5) * 3600
        if drive && state.followLimits { secs = state.routeETA ?? km / 45 * 3600 }
        return "\(kind)" + String(format: "%.1f km", km) + " · ~\(Self.duration(secs)) \(drive ? "driving" : "walking")"
    }

    static func duration(_ secs: Double) -> String {
        if secs < 60 { return "<1 min" }
        if secs < 3600 { return "\(Int(secs / 60)) min" }
        return String(format: "%d h %02d min", Int(secs) / 3600, Int(secs) % 3600 / 60)
    }
}

/// A taller segmented control than UISegmentedControl allows (easier to hit on a small phone).
struct BigSegment<T: Hashable>: View {
    @Binding var selection: T
    let options: [(T, Text)]
    @Environment(\.isEnabled) private var isEnabled
    @Namespace private var highlight

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options.indices, id: \.self) { i in
                let (value, label) = options[i]
                let on = value == selection
                Button {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) { selection = value }
                } label: {
                    label.font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity).frame(height: 36)
                        .foregroundStyle(on ? Color.white : Color.primary)
                        .background {
                            // One highlight that slides between segments.
                            if on {
                                RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.wpBlue)
                                    .matchedGeometryEffect(id: "selected", in: highlight)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .opacity(isEnabled ? 1 : 0.5)
    }
}
