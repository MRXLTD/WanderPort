import SwiftUI

struct PlacesView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if state.places.isEmpty {
                    Text("Drop a pin, then tap ★ to save it here.").foregroundStyle(.secondary)
                }
                ForEach(state.places) { p in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(p.name)
                            Text(String(format: "%.5f, %.5f", p.latitude, p.longitude))
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Go") {
                            state.mode = .teleport
                            state.target = p.coordinate
                            state.focus = p.coordinate
                            Task { await state.teleport(to: p.coordinate) }
                            dismiss()
                        }
                        .buttonStyle(.borderedProminent).controlSize(.small)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        state.mode = .teleport
                        state.target = p.coordinate
                        state.focus = p.coordinate
                        dismiss()
                    }
                }
                .onDelete { state.deletePlaces(at: $0) }
            }
            .navigationTitle("Saved places")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .primaryAction) { EditButton() }
            }
        }
    }
}
