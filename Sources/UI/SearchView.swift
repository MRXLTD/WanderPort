import SwiftUI
import MapKit

/// Place search (Apple Maps) plus direct "lat, lon" entry.
struct SearchView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    @StateObject private var completer = Completer()
    @State private var query = ""

    var body: some View {
        NavigationStack {
            List {
                if let c = RouteMath.parseCoordinate(query) {
                    Button {
                        choose(c)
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
            .navigationTitle("Search")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
    }

    private func resolve(_ r: MKLocalSearchCompletion) async {
        let resp = try? await MKLocalSearch(request: MKLocalSearch.Request(completion: r)).start()
        if let c = resp?.mapItems.first?.placemark.coordinate { choose(c) }
    }

    private func choose(_ c: CLLocationCoordinate2D) {
        state.focus = c
        if state.mode == .route { state.mapLongPress(c) } else { state.target = c }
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
