import SwiftUI
import MapKit

/// What a search result is used for.
enum SearchPurpose: String {
    case place, routeFrom, routeTo
    var title: String {
        switch self {
        case .place: return "Search"
        case .routeFrom: return "Start"
        case .routeTo: return "Destination"
        }
    }
}

/// Place search (Apple Maps) plus direct "lat, lon" entry.
struct SearchView: View {
    var purpose: SearchPurpose = .place
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    @StateObject private var completer = Completer()
    @State private var query = ""

    var body: some View {
        NavigationStack {
            List {
                if purpose == .routeFrom {
                    Button {
                        state.routeFrom = nil; dismiss()
                    } label: {
                        Label("Current location", systemImage: "location.fill")
                    }
                }
                if query.isEmpty && !state.places.isEmpty {
                    Section("Saved places") {
                        ForEach(state.places) { p in
                            Button { choose(p.coordinate, name: p.name) } label: {
                                Label(p.name, systemImage: "star.fill").foregroundStyle(.primary)
                            }
                        }
                    }
                }
                if let c = RouteMath.parseCoordinate(query) {
                    Button {
                        choose(c, name: String(format: "%.5f, %.5f", c.latitude, c.longitude))
                    } label: {
                        Label(String(format: "Go to %.6f, %.6f", c.latitude, c.longitude), systemImage: "scope")
                    }
                }
                ForEach(completer.results, id: \.self) { r in
                    Button { Task { await resolve(r) } } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(r.title).foregroundStyle(.primary)
                            if !r.subtitle.isEmpty {
                                Text(r.subtitle).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .listStyle(.plain)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Place, address or lat, lon")
            .onChange(of: query) { completer.update($0) }
            .navigationTitle(purpose.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
    }

    private func resolve(_ r: MKLocalSearchCompletion) async {
        let resp = try? await MKLocalSearch(request: MKLocalSearch.Request(completion: r)).start()
        if let c = resp?.mapItems.first?.placemark.coordinate { choose(c, name: r.title) }
    }

    private func choose(_ c: CLLocationCoordinate2D, name: String) {
        switch purpose {
        case .place:
            if state.mode == .route {
                state.routeTo = RouteStop(name: name, c)
            } else {
                state.target = c
            }
            state.show(c)
        case .routeFrom:
            state.routeFrom = RouteStop(name: name, c)
        case .routeTo:
            state.routeTo = RouteStop(name: name, c)
        }
        if purpose != .place, state.routePoints.count >= 2 {
            state.camera = CameraCommand(fit: state.routePoints)
        }
        dismiss()
    }
}

final class Completer: NSObject, ObservableObject, MKLocalSearchCompleterDelegate {
    @Published var results: [MKLocalSearchCompletion] = []
    private let completer = MKLocalSearchCompleter()

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.address, .pointOfInterest]
    }

    func update(_ q: String) {
        if q.trimmingCharacters(in: .whitespaces).isEmpty { results = [] } else { completer.queryFragment = q }
    }

    func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        results = Array(completer.results.prefix(20))
    }

    func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {}
}
