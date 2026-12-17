import SwiftUI

/// Asks for the Apple ID 2-factor code when a signing refresh needs one.
struct TwoFactorPrompt: ViewModifier {
    @ObservedObject var signing: SigningManager
    @State private var code = ""

    func body(content: Content) -> some View {
        content.alert("Apple ID verification", isPresented: Binding(
            get: { signing.codeRequest != nil },
            set: { _ in }   // answered only by the buttons
        )) {
            TextField("6-digit code", text: $code).keyboardType(.numberPad)
            Button("Submit") { signing.answerCode(code); code = "" }
            Button("Cancel", role: .cancel) { signing.answerCode(nil); code = "" }
        } message: {
            Text((signing.codeRequest?.lastError.map { $0 + "\n" } ?? "")
                 + (signing.codeRequest?.sms == true
                    ? "Enter the code Apple sent by text message."
                    : "Enter the code shown on your trusted Apple device."))
        }
    }
}

/// Settings → Signing: how long WanderPort stays signed, the Apple ID, and Refresh signing now.
struct SigningPage: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var signing: SigningManager
    @State private var appleID = ""
    @State private var password = ""

    var body: some View {
        Form {
            Section {
                HStack {
                    Text("Signed until")
                    Spacer()
                    Text(signing.signedUntil?.formatted(date: .abbreviated, time: .shortened) ?? "Unknown")
                        .foregroundStyle(signing.isDue ? Color.orange : Color.secondary)
                }
                Button {
                    Task { await state.refreshSigning() }
                } label: {
                    HStack {
                        Label("Refresh signing now", systemImage: "arrow.clockwise")
                        Spacer()
                        if signing.busy { ProgressView() }
                    }
                }
                .disabled(signing.busy || !signing.hasCredentials)
                if let s = signing.status {
                    Text(s).font(.footnote).foregroundStyle(.secondary)
                }
            } footer: {
                Text("After 6.5 days WanderPort renews its 7‑day signing by itself whenever it runs with LocalDevVPN on, and notifies you only if that fails. Nothing is reinstalled.")
            }

            Section {
                if signing.hasCredentials {
                    HStack {
                        Text("Apple ID")
                        Spacer()
                        Text(signing.appleID).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    if signing.verifiedOnPC {
                        HStack {
                            Text("Sign-in")
                            Spacer()
                            Label("Verified on WanderPort PC", systemImage: "checkmark.seal.fill")
                                .foregroundStyle(.secondary).labelStyle(.titleAndIcon)
                        }
                    }
                    if let team = signing.appIdentifier?.split(separator: ".").first {
                        HStack {
                            Text("Team")
                            Spacer()
                            Text(String(team)).foregroundStyle(.secondary).font(.body.monospaced())
                        }
                    }
                    Button(role: .destructive) { signing.removeAccount() } label: {
                        Label("Remove Apple ID", systemImage: "person.crop.circle.badge.minus")
                    }
                    .disabled(signing.busy)
                } else {
                    TextField("Apple ID (email)", text: $appleID)
                        .textContentType(.username).keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("Password", text: $password).textContentType(.password)
                    Button("Sign in") {
                        signing.saveAccount(appleID: appleID, password: password)
                        password = ""
                    }
                    .disabled(appleID.isEmpty || password.isEmpty)
                }
            } header: {
                Text("Apple ID")
            } footer: {
                Text("Use the Apple ID WanderPort was installed with. The password stays in this iPhone's keychain and is only used to sign in to Apple; sign-in uses iLoader's anisette server (ani.iloader.app), like iLoader does.")
            }
        }
        .navigationTitle("Signing")
        .navigationBarTitleDisplayMode(.inline)
    }
}
