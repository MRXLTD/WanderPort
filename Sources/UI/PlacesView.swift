import SwiftUI

/// Favourites: saved places (teleport targets) and saved routes (with Drive/Walk and speed).
struct PlacesView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var tab = 0

    var body: some View {
        NavigationStack {
            List {
                Picker("Show", selection: $tab) {
                    Text("Places").tag(0)
                    Text("Routes").tag(1)
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())

                if tab == 0 { places } else { routes }
            }
            .navigationTitle("Favourites")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .primaryAction) { EditButton() }
            }
        }
    }

    @ViewBuilder private var places: some View {
        if state.places.isEmpty {
            Text("Drop a pin in Teleport, then tap ★ to save it here.").foregroundStyle(.secondary)
        }
        ForEach(state.places) { p in
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(p.name)
                    Text(String(format: "%.5f, %.5f", p.latitude, p.longitude))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer()
                HStack(spacing: 6) {
                    placeButton(Symbol.carSide, "Drive") {
                        Task { await state.travel(to: p, style: .drive) }
                    }
                    placeButton("figure.walk", "Walk") {
                        Task { await state.travel(to: p, style: .walk) }
                    }
                    placeButton("mappin.and.ellipse", "Teleport") {
                        state.mode = .teleport
                        state.target = p.coordinate
                        Task { await state.teleport(to: p.coordinate) }
                    }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                state.mode = .teleport
                state.target = p.coordinate
                state.show(p.coordinate)
                dismiss()
            }
        }
        .onDelete { state.deletePlaces(at: $0) }
    }

    /// One of a place's Drive / Walk / Teleport buttons.
    private func placeButton(_ icon: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button {
            action()
            dismiss()
        } label: {
            VStack(spacing: 2) {
                Image(systemName: icon).font(.system(size: 16, weight: .semibold))
                Text(label).font(.system(size: 10, weight: .semibold))
            }
            .frame(width: 58, height: 44)
            .foregroundStyle(.white)
            .background(Color.wpBlue, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.borderless)   // keeps the three taps separate inside the list row
    }

    private func routeDetail(_ r: SavedRoute) -> String {
        var parts = [r.style.rawValue]
        parts.append(r.style == .drive && r.followLimits == true ? "speed limits" : state.units.speed(r.speedKmh))
        if !r.via.isEmpty { parts.append("\(r.via.count) stop\(r.via.count == 1 ? "" : "s")") }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var routes: some View {
        if state.routes.isEmpty {
            Text("Set up a route, then tap ★ to save it here.").foregroundStyle(.secondary)
        }
        ForEach(state.routes) { r in
            HStack {
                Image(systemName: r.style.icon).foregroundStyle(Color.wpBlue).frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(r.name).lineLimit(1)
                    Text(routeDetail(r)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                placeButton(r.style.icon, r.style.rawValue) {
                    state.load(r)
                    Task { await state.playRoute() }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { state.load(r); dismiss() }
        }
        .onDelete { state.deleteRoutes(at: $0) }
    }
}
