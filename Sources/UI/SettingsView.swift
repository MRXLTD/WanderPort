import SwiftUI
import UniformTypeIdentifiers

enum SettingsPage: Hashable {
    case preferences, setup, signing, advanced
}

/// Settings: Preferences, Setup, Signing and Advanced, each on its own page.
struct SettingsView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var path: [SettingsPage]

    init(start: SettingsPage? = nil) {
        _path = State(initialValue: start.map { [$0] } ?? [])
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    row(.preferences, "Preferences", icon: "slider.horizontal.3", color: .wpBlue,
                        detail: "\(state.appearance.rawValue) · \(state.speedUnit.rawValue) · \(state.distanceUnit.rawValue)")
                    row(.setup, "Setup", icon: "link", color: connectionColor, detail: connectionText)
                    row(.signing, "Signing", icon: "checkmark.seal.fill", color: signingColor, detail: signingText)
                    row(.advanced, "Advanced", icon: "terminal.fill", color: .gray, detail: "Logs and export")
                }
            }
            .navigationDestination(for: SettingsPage.self) { page in
                switch page {
                case .preferences: PreferencesPage()
                case .setup: SetupPage()
                case .signing: SigningPage(signing: state.signing)
                case .advanced: AdvancedPage()
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .safeAreaInset(edge: .bottom) {
                Text(Self.versionText).font(.caption2).foregroundStyle(.secondary).padding(.bottom, 4)
            }
        }
        .modifier(TwoFactorPrompt(signing: state.signing))
    }

    static let versionText: String = {
        let i = Bundle.main.infoDictionary ?? [:]
        let v = i["CFBundleShortVersionString"] as? String ?? "?"
        let b = i["CFBundleVersion"] as? String ?? "?"
        let c = (i["WPCommit"] as? String).flatMap { $0.isEmpty ? nil : " · \($0)" } ?? ""
        return "WanderPort \(v) (build \(b)\(c))"
    }()

    private func row(_ page: SettingsPage, _ title: String, icon: String, color: Color, detail: String) -> some View {
        NavigationLink(value: page) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(color, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private var connectionColor: Color {
        switch state.connection {
        case .connected: return .green
        case .connecting: return .orange
        case .failed: return .red
        case .disconnected: return .gray
        }
    }

    private var connectionText: String {
        switch state.connection {
        case .connected(let v): return "Connected · iOS \(v)"
        case .connecting: return "Connecting…"
        case .failed: return "Not connected"
        case .disconnected: return StoredFile.pairing.exists ? "Disconnected" : "Pairing file needed"
        }
    }

    private var signingColor: Color {
        state.signing.isDue ? .orange : (state.signing.hasCredentials ? .green : .gray)
    }

    private var signingText: String {
        guard let d = state.signing.signedUntil else { return "Unknown" }
        return "Signed until \(d.formatted(date: .abbreviated, time: .shortened))"
    }
}

// MARK: - Preferences

struct PreferencesPage: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        Form {
            Section("Appearance") {
                Picker("Appearance", selection: $state.appearance) {
                    ForEach(Appearance.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            Section("Units") {
                Picker("Speed", selection: $state.speedUnit) {
                    ForEach(SpeedUnit.allCases) { Text($0.rawValue).tag($0) }
                }
                Picker("Distance", selection: $state.distanceUnit) {
                    ForEach(DistanceUnit.allCases) { Text($0.rawValue).tag($0) }
                }
            }
            Section {
                Picker("When WanderPort closes", selection: $state.keepLocationOnClose) {
                    Text("Restore real GPS").tag(false)
                    Text("Keep virtual location").tag(true)
                }
            } footer: {
                Text(state.keepLocationOnClose
                     ? "The virtual location stays after you swipe WanderPort away, until you tap Stop or restart the iPhone."
                     : "Swiping WanderPort away restores your real location. WanderPort stays active in the background while a location is virtual so it can do this.")
            }
        }
        .navigationTitle("Preferences")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Setup

/// LocalDevVPN, the pairing file and the connection.
struct SetupPage: View {
    @EnvironmentObject var state: AppState
    @State private var importing = false

    var body: some View {
        Form {
            Section {
                step(1, "Turn on LocalDevVPN",
                     "Open LocalDevVPN and tap Connect. Leave it on while you use WanderPort.", done: nil)
            }

            Section {
                step(2, "Pairing file",
                     hasPairing ? "Added. It stays valid until the iPhone is reset."
                                : "The same file SideStore uses (.mobiledevicepairing or .plist), or send it from WanderPort PC.",
                     done: hasPairing)
                Button {
                    importing = true
                } label: {
                    Label(hasPairing ? "Replace pairing file" : "Add pairing file", systemImage: "doc.badge.plus")
                }
                if hasPairing {
                    Button(role: .destructive) {
                        StoredFile.pairing.remove(); state.filesVersion += 1
                    } label: {
                        Label("Remove pairing file", systemImage: "trash")
                    }
                }
            }

            Section {
                step(3, "Connection", statusDetail, done: state.isConnected)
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
                if state.isConnected {
                    Button(role: .destructive) { Task { await state.disconnect() } } label: {
                        Label("Disconnect", systemImage: "xmark.circle")
                    }
                }
                if case .failed(let msg) = state.connection {
                    Text(msg).font(.footnote).foregroundStyle(.red)
                }
            } footer: {
                Text("The developer image is downloaded and mounted automatically the first time (about 7 MB).")
            }

            Section {
                HStack {
                    Text("Device address")
                    Spacer()
                    TextField("10.7.0.1", text: $state.host)
                        .multilineTextAlignment(.trailing)
                        .keyboardType(.numbersAndPunctuation)
                        .autocorrectionDisabled()
                        .frame(maxWidth: 140)
                }
            } footer: {
                Text("LocalDevVPN's Device IP. Leave it at 10.7.0.1 unless you changed it there.")
            }
        }
        .navigationTitle("Setup")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data, .item, .propertyList]) { result in
            if case .success(let url) = result { Task { await state.importPairing(from: url) } }
        }
    }

    private var hasPairing: Bool {
        let _ = state.filesVersion // refresh after import
        return StoredFile.pairing.exists
    }

    private var statusDetail: String {
        if let busy = state.busyText { return busy }
        switch state.connection {
        case .connected(let v): return "Connected to iOS \(v)."
        case .connecting: return "Connecting…"
        case .failed: return "Not connected. See the message below."
        case .disconnected: return "Tap Connect once LocalDevVPN is on and the pairing file is added."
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

// MARK: - Advanced

struct AdvancedPage: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        Form {
            Section {
                ShareLink(item: logText, preview: SharePreview("WanderPort log")) {
                    Label("Export log", systemImage: "square.and.arrow.up")
                }
                .disabled(state.log.isEmpty)
                Button {
                    UIPasteboard.general.string = logText
                    state.flash("Log copied", icon: "doc.on.doc.fill")
                } label: {
                    Label("Copy log", systemImage: "doc.on.doc")
                }
                .disabled(state.log.isEmpty)
                Button(role: .destructive) { state.log.removeAll() } label: {
                    Label("Clear log", systemImage: "trash")
                }
                .disabled(state.log.isEmpty)
            }
            Section("Log") {
                if state.log.isEmpty {
                    Text("Log is empty").foregroundStyle(.secondary)
                }
                ForEach(state.log.reversed(), id: \.self) { line in
                    Text(line).font(.caption2.monospaced()).textSelection(.enabled)
                }
            }
        }
        .navigationTitle("Advanced")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var logText: String {
        ([SettingsView.versionText] + state.log).joined(separator: "\n")
    }
}
