import SwiftUI
import UniformTypeIdentifiers

/// Setup is two things: LocalDevVPN running, and a pairing file. Everything else is automatic.
struct SetupView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var importing = false
    @State private var showAdvanced = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    step(1, "Turn on LocalDevVPN",
                         "Open LocalDevVPN and tap Connect. Leave it on while you use WanderPort.",
                         done: nil)
                    step(2, "Add your pairing file",
                         "The same file SideStore uses (.mobiledevicepairing or .plist).",
                         done: hasPairing)
                    Button {
                        importing = true
                    } label: {
                        Label(hasPairing ? "Replace pairing file" : "Choose pairing file", systemImage: "doc.badge.plus")
                    }
                    step(3, "Connect", statusDetail, done: state.isConnected)
                    Button {
                        Task { await state.connect() }
                    } label: {
                        HStack {
                            Label(state.isConnected ? "Reconnect" : "Connect", systemImage: "link")
                            Spacer()
                            if state.connection == .connecting { ProgressView() }
                        }
                    }
                    .disabled(state.connection == .connecting || !hasPairing)
                } footer: {
                    Text("The developer image is downloaded and mounted automatically the first time (about 7 MB). Routes keep running in the background on their own.")
                }

                SigningSection(signing: state.signing)

                Section {
                    Picker("When WanderPort closes", selection: $state.keepLocationOnClose) {
                        Text("Restore real GPS").tag(false)
                        Text("Keep simulated location").tag(true)
                    }
                } footer: {
                    Text(state.keepLocationOnClose
                         ? "The simulated location stays after you swipe WanderPort away, until you tap Stop or restart the phone."
                         : "Swiping WanderPort away restores your real location. WanderPort stays active in the background while a location is simulated so it can do this.")
                }

                if case .failed(let msg) = state.connection {
                    Section { Text(msg).font(.footnote).foregroundStyle(.red) }
                }

                Section {
                    DisclosureGroup("Advanced", isExpanded: $showAdvanced) {
                        HStack {
                            Text("Device address")
                            Spacer()
                            TextField("10.7.0.1", text: $state.host)
                                .multilineTextAlignment(.trailing)
                                .keyboardType(.numbersAndPunctuation)
                                .autocorrectionDisabled()
                                .frame(maxWidth: 140)
                        }
                        if state.isConnected {
                            Button("Disconnect", role: .destructive) { Task { await state.disconnect() } }
                        }
                        if hasPairing {
                            Button("Remove pairing file", role: .destructive) {
                                StoredFile.pairing.remove(); state.filesVersion += 1
                            }
                        }
                        if state.log.isEmpty {
                            Text("Log is empty").foregroundStyle(.secondary)
                        }
                        ForEach(state.log.reversed(), id: \.self) { line in
                            Text(line).font(.caption2.monospaced()).textSelection(.enabled)
                        }
                    }
                }
            }
            .modifier(TwoFactorPrompt(signing: state.signing))
            .safeAreaInset(edge: .bottom) {
                Text(Self.versionText).font(.caption2).foregroundStyle(.secondary).padding(.bottom, 4)
            }
            .navigationTitle("Setup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.data, .item, .propertyList]) { result in
                if case .success(let url) = result { Task { await state.importPairing(from: url) } }
            }
        }
    }

    static let versionText: String = {
        let i = Bundle.main.infoDictionary ?? [:]
        let v = i["CFBundleShortVersionString"] as? String ?? "?"
        let b = i["CFBundleVersion"] as? String ?? "?"
        let c = (i["WPCommit"] as? String).flatMap { $0.isEmpty ? nil : " · \($0)" } ?? ""
        return "WanderPort \(v) (build \(b)\(c))"
    }()

    private var hasPairing: Bool {
        let _ = state.filesVersion // refresh after import
        return StoredFile.pairing.exists
    }

    private var statusDetail: String {
        if let busy = state.busyText { return busy }
        switch state.connection {
        case .connected(let v): return "Connected to iOS \(v)."
        case .connecting: return "Connecting…"
        case .failed: return "Not connected yet. See the message below."
        case .disconnected: return "Tap Connect once steps 1 and 2 are done."
        }
    }

    private func step(_ n: Int, _ title: String, _ detail: String, done: Bool?) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle().fill(done == true ? Color.green : Color.wpBlue).frame(width: 26, height: 26)
                if done == true {
                    Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(.white)
                } else {
                    Text("\(n)").font(.caption.bold()).foregroundStyle(.white)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}
