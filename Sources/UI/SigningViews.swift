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

/// Setup → Signing: status, Apple ID, Refresh signing now.
struct SigningSection: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var signing: SigningManager
    @State private var appleID = ""
    @State private var password = ""

    var body: some View {
        Section {
            HStack {
                Text("Signed until")
                Spacer()
                Text(signing.signedUntil?.formatted(date: .abbreviated, time: .shortened) ?? "Unknown")
                    .foregroundStyle(signing.isDue ? Color.orange : Color.secondary)
            }
            if signing.hasCredentials {
                HStack {
                    Text("Apple ID")
                    Spacer()
                    Text(signing.appleID).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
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
                .disabled(signing.busy)
                Button("Remove Apple ID", role: .destructive) { signing.removeAccount() }
                    .disabled(signing.busy)
            } else {
                TextField("Apple ID (email)", text: $appleID)
                    .textContentType(.username).keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Password", text: $password).textContentType(.password)
                Button("Save") {
                    signing.saveAccount(appleID: appleID, password: password)
                    password = ""
                }
                .disabled(appleID.isEmpty || password.isEmpty)
            }
            if let s = signing.status {
                Text(s).font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("Signing")
        } footer: {
            Text("Use the Apple ID WanderPort was installed with. After 6.5 days WanderPort renews its 7‑day signing by itself, whenever it runs with LocalDevVPN on, and notifies you only if that fails. Nothing is reinstalled. The password stays in this iPhone's keychain and is used only to sign in to Apple; sign-in uses iLoader's anisette server (ani.iloader.app), like iLoader does.")
        }
    }
}
