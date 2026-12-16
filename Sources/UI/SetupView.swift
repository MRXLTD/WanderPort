import SwiftUI
import UniformTypeIdentifiers

struct SetupView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var importing: StoredFile?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Text("Status")
                        Spacer()
                        Text(statusText).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                    }
                    if case .failed(let msg) = state.connection {
                        Text(msg).font(.footnote).foregroundStyle(.red)
                    }
                    Button(state.isConnected ? "Reconnect" : "Connect") { Task { await state.connect() } }
                        .disabled(state.connection == .connecting)
                    if state.isConnected {
                        Button("Disconnect", role: .destructive) { Task { await state.disconnect() } }
                    }
                } header: { Text("Device") }

                Section {
                    fileRow("Pairing file", .pairing)
                    HStack {
                        Text("Device address")
                        Spacer()
                        TextField("10.7.0.1", text: $state.host)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numbersAndPunctuation)
                            .autocorrectionDisabled()
                            .frame(maxWidth: 140)
                    }
                } header: { Text("1 · Pairing & loopback VPN") } footer: {
                    Text("Import the same .mobiledevicepairing / .plist file you use for SideStore. Keep the loopback VPN (LocalDevVPN, StosVPN or WireGuard loopback) turned on; it exposes this iPhone at 10.7.0.1.")
                }

                Section {
                    fileRow("DeveloperDiskImage.dmg", .image)
                    fileRow("…dmg.signature", .signature)
                } header: { Text("2 · Developer Disk Image (iOS 16)") } footer: {
                    Text("Needed once per reboot. Use the iOS 16.4 image, which also works on 16.5–16.7. If it's already mounted, the files are not needed.")
                }

                Section {
                    Toggle("Keep routes running in background", isOn: $state.keepAlive)
                } footer: {
                    Text("Uses background location updates so route playback continues while you're in another app.")
                }

                Section("Log") {
                    if state.log.isEmpty {
                        Text("Nothing yet").foregroundStyle(.secondary)
                    }
                    ForEach(state.log.reversed(), id: \.self) { line in
                        Text(line).font(.caption2.monospaced()).textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("Setup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .fileImporter(isPresented: Binding(get: { importing != nil }, set: { if !$0 { importing = nil } }),
                          allowedContentTypes: [.data, .item, .propertyList]) { result in
                guard let target = importing else { return }
                switch result {
                case .success(let url):
                    do {
                        try target.importFrom(url)
                        state.note("Imported \(url.lastPathComponent) as \(target.rawValue).")
                    } catch {
                        state.note("Import failed: \(error.localizedDescription)")
                    }
                case .failure(let e):
                    state.note("Import cancelled: \(e.localizedDescription)")
                }
                state.filesVersion += 1
                importing = nil
            }
        }
    }

    private func fileRow(_ title: String, _ file: StoredFile) -> some View {
        let _ = state.filesVersion // refresh after import
        return HStack {
            Image(systemName: file.exists ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(file.exists ? .green : .secondary)
            Text(title).lineLimit(1)
            Spacer()
            Button(file.exists ? "Replace" : "Import") { importing = file }
                .buttonStyle(.bordered).controlSize(.small)
        }
        .swipeActions {
            if file.exists {
                Button("Remove", role: .destructive) { file.remove(); state.filesVersion += 1 }
            }
        }
    }

    private var statusText: String {
        switch state.connection {
        case .connected(let v): return "Connected (iOS \(v))"
        case .connecting: return "Connecting…"
        case .failed: return "Failed"
        case .disconnected: return "Disconnected"
        }
    }
}
