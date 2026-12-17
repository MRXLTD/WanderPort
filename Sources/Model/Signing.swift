import Foundation
import Security
import UserNotifications
import BackgroundTasks

/// Keeps WanderPort's free-account signing alive.
///
/// The development certificate WanderPort was signed with lasts a year; what expires after 7 days
/// is the provisioning profile. Refreshing downloads a new profile from Apple and installs it on
/// the phone through the device connection. WanderPort itself is not re-signed or reinstalled.
@MainActor
final class SigningManager: ObservableObject {
    /// Refresh automatically once this little time is left (7-day profile → after 6.5 days).
    static let refreshWindow: TimeInterval = 12 * 3600
    /// Safety-net notification this long before expiry, if no refresh has succeeded by then.
    static let lastCallWindow: TimeInterval = 6 * 3600
    static let backgroundTaskID = "com.local.wanderport.signing-refresh"

    @Published var appleID = UserDefaults.standard.string(forKey: "signingAppleID") ?? ""
    @Published private(set) var hasPassword = Keychain.read() != nil
    @Published private(set) var signedUntil: Date?
    @Published private(set) var busy = false
    @Published private(set) var status: String?
    /// The sign-in identity came from WanderPort PC, where Apple verified it with a code.
    @Published private(set) var verifiedOnPC = UserDefaults.standard.bool(forKey: "signingVerifiedOnPC")
    @Published var codeRequest: CodeRequest?

    struct CodeRequest: Identifiable {
        let id = UUID()
        let sms: Bool
        let lastError: String?
    }

    private let bridge = CodeBridge()
    private var lastAutoAttempt = Date.distantPast

    var hasCredentials: Bool { !appleID.isEmpty && hasPassword }

    /// "TEAMID.bundle.id", as written in profiles.
    var appIdentifier: String? { Self.embedded?.appIdentifier }

    init() {
        let stored = UserDefaults.standard.object(forKey: "signedUntil") as? Date
        signedUntil = [stored, Self.embedded?.expires].compactMap { $0 }.max()
        bridge.onRequest = { [weak self] sms, err in
            Task { @MainActor in self?.codeRequest = CodeRequest(sms: sms, lastError: err) }
        }
    }

    /// Screenshots: a plausible signing date (nothing is stored).
    func showDemo() { signedUntil = Date().addingTimeInterval(5.6 * 86_400) }

    // MARK: Account

    func saveAccount(appleID: String, password: String) {
        let id = appleID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.appleID = id
        UserDefaults.standard.set(id, forKey: "signingAppleID")
        Keychain.write(password)
        hasPassword = Keychain.read() != nil
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        scheduleSafetyNet()
        scheduleBackgroundRefresh()
    }

    /// Where the native sign-in keeps its state; the anisette identity (the "computer" Apple
    /// remembers after a 2-factor code) is the file anisette/ani_state.
    static var storage: URL { StoredFile.directory.appendingPathComponent("Signing", isDirectory: true) }

    /// Takes over the identity WanderPort PC signed in with. Apple already verified it with a code,
    /// so WanderPort's own sign-ins (the signing refresh) need none.
    func importVerifiedIdentity(_ state: Data) {
        let dir = Self.storage.appendingPathComponent("anisette", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard (try? state.write(to: dir.appendingPathComponent("ani_state"), options: .atomic)) != nil else { return }
        verifiedOnPC = true
        UserDefaults.standard.set(true, forKey: "signingVerifiedOnPC")
    }

    func removeAccount() {
        verifiedOnPC = false
        UserDefaults.standard.removeObject(forKey: "signingVerifiedOnPC")
        appleID = ""
        UserDefaults.standard.removeObject(forKey: "signingAppleID")
        Keychain.delete()
        hasPassword = false
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["wp.signing"])
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.backgroundTaskID)
    }

    func answerCode(_ code: String?) {
        codeRequest = nil
        bridge.answer(code)
    }

    // MARK: Status

    /// True once 6.5 of the 7 days have passed.
    var isDue: Bool {
        guard let until = signedUntil else { return false }
        return until.timeIntervalSinceNow < Self.refreshWindow
    }

    /// Reads the real expiry from the profiles installed on the phone.
    func readInstalledExpiry(from link: DeviceLink) async {
        guard let appId = appIdentifier, let blobs = try? await link.installedProfiles() else { return }
        let dates = blobs.compactMap { ProfileInfo(data: $0) }.filter { $0.appIdentifier == appId }.map(\.expires)
        if let latest = dates.max() { setSignedUntil(latest) }
    }

    private func setSignedUntil(_ d: Date) {
        signedUntil = d
        UserDefaults.standard.set(d, forKey: "signedUntil")
        scheduleSafetyNet()
        scheduleBackgroundRefresh()
    }

    /// Fires only if no refresh has succeeded 6 hours before expiry (each success moves it to the
    /// next cycle). iOS doesn't run WanderPort on a schedule, so this covers the case where the
    /// automatic refresh never got the chance to run.
    private func scheduleSafetyNet() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: ["wp.signing"])
        guard hasCredentials, let until = signedUntil else { return }
        let fire = until.addingTimeInterval(-Self.lastCallWindow).timeIntervalSinceNow
        guard fire > 60 else { return }
        notify(id: "wp.signing", title: "WanderPort couldn't renew its signing",
               body: "Open WanderPort with LocalDevVPN on to renew it. Otherwise it stops opening on "
                   + until.formatted(date: .abbreviated, time: .shortened) + ".",
               after: fire)
    }

    /// Tells the user right away that an automatic refresh failed.
    private func notifyFailure(_ reason: String) {
        guard let until = signedUntil else { return }
        notify(id: "wp.signing.failed", title: "WanderPort couldn't renew its signing",
               body: reason + " Open WanderPort with LocalDevVPN on before "
                   + until.formatted(date: .abbreviated, time: .shortened) + ".",
               after: nil)
    }

    private func notify(id: String, title: String, body: String, after: TimeInterval?) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let trigger = after.map { UNTimeIntervalNotificationTrigger(timeInterval: $0, repeats: false) }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
    }

    /// Asks iOS for background time once 6.5 days have passed. iOS decides when (or whether) to run it.
    func scheduleBackgroundRefresh() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.backgroundTaskID)
        guard hasCredentials, let until = signedUntil else { return }
        let req = BGAppRefreshTaskRequest(identifier: Self.backgroundTaskID)
        req.earliestBeginDate = max(until.addingTimeInterval(-Self.refreshWindow), Date().addingTimeInterval(60))
        try? BGTaskScheduler.shared.submit(req)
    }

    // MARK: Refresh

    /// Refreshes if 6.5 days have passed (at most once every 30 minutes). In the background there's
    /// nobody to type a 2-factor code, so a sign-in that needs one fails and notifies instead.
    /// Returns true if the signing is fine afterwards.
    @discardableResult
    func refreshIfDue(link: DeviceLink, interactive: Bool, log: @escaping (String) -> Void) async -> Bool {
        guard hasCredentials, isDue else { return true }
        guard !busy, Date().timeIntervalSince(lastAutoAttempt) > 1800 else { return false }
        lastAutoAttempt = Date()
        log("Signing ends soon; refreshing automatically.")
        let ok = await refresh(link: link, interactive: interactive, log: log)
        if !ok { notifyFailure(status ?? "The refresh failed.") }
        return ok
    }

    /// Manual or automatic refresh. Returns true on success.
    @discardableResult
    func refresh(link: DeviceLink, interactive: Bool = true, log: @escaping (String) -> Void) async -> Bool {
        guard !busy else { return false }
        bridge.interactive = interactive
        guard hasCredentials, let password = Keychain.read() else { status = "Enter your Apple ID first."; return false }
        guard let bundleID = Bundle.main.bundleIdentifier else { return false }
        busy = true
        defer { busy = false }
        status = "Signing in to Apple…"

        let storage = Self.storage
        try? FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        let id = appleID
        let bridge = self.bridge
        let result: Result<(Data, Date), Error> = await Task.detached(priority: .userInitiated) {
            Self.fetchProfile(appleID: id, password: password, bundleID: bundleID,
                              storage: storage.path, bridge: bridge)
        }.value

        switch result {
        case .failure(let e):
            status = e.localizedDescription
            log("Signing refresh failed: \(e.localizedDescription)")
            return false
        case .success(let (profile, expires)):
            status = "Installing the new profile…"
            do {
                try await link.installProfile(profile)
                setSignedUntil(expires)
                status = "Renewed. Signed until " + expires.formatted(date: .abbreviated, time: .shortened) + "."
                log("Signing renewed until \(expires).")
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["wp.signing", "wp.signing.failed"])
                return true
            } catch {
                status = "Downloaded, but installing failed: \(error.localizedDescription)"
                log("Profile install failed: \(error.localizedDescription)")
                return false
            }
        }
    }

    /// Blocking; runs off the main thread.
    nonisolated private static func fetchProfile(appleID: String, password: String, bundleID: String,
                                                 storage: String, bridge: CodeBridge) -> Result<(Data, Date), Error> {
        let ctx = Unmanaged.passUnretained(bridge).toOpaque()
        let callback: WpCodeCallback = { ctx, sms, lastError, buf, len in
            guard let ctx, let buf, len > 1 else { return false }
            let bridge = Unmanaged<CodeBridge>.fromOpaque(ctx).takeUnretainedValue()
            guard let code = bridge.ask(sms: sms, lastError: lastError.map { String(cString: $0) }) else { return false }
            let bytes = Array(code.utf8.prefix(len - 1))
            for (i, b) in bytes.enumerated() { buf[i] = CChar(bitPattern: b) }
            buf[bytes.count] = 0
            return true
        }
        var out: UnsafeMutablePointer<UInt8>?
        var outLen = 0
        var expires: Double = 0
        var err: UnsafeMutablePointer<CChar>?
        let rc = withExtendedLifetime(bridge) {
            wp_fetch_profile(appleID, password, bundleID, "WanderPort", storage, callback, ctx,
                             &out, &outLen, &expires, &err)
        }
        if rc != 0 {
            let msg = err.map { String(cString: $0) } ?? "Signing refresh failed."
            if let err { wp_free_string(err) }
            return .failure(SigningError(message: msg))
        }
        guard let out else { return .failure(SigningError(message: "Apple returned no profile.")) }
        let data = Data(bytes: out, count: outLen)
        wp_free_bytes(out, outLen)
        return .success((data, Date(timeIntervalSince1970: expires)))
    }

    // MARK: Embedded profile

    static let embedded: ProfileInfo? = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url) else { return nil }
        return ProfileInfo(data: data)
    }()
}

struct SigningError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// The parts of a provisioning profile WanderPort needs.
struct ProfileInfo {
    let appIdentifier: String
    let expires: Date

    init?(data: Data) {
        // A profile is a signed (CMS) wrapper around an XML plist.
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(from: data[start.lowerBound..<end.upperBound], format: nil) as? [String: Any],
              let expires = plist["ExpirationDate"] as? Date,
              let ent = plist["Entitlements"] as? [String: Any],
              let appId = ent["application-identifier"] as? String else { return nil }
        self.appIdentifier = appId
        self.expires = expires
    }
}

/// Hands 2-factor code requests from the signing thread to the UI and waits for the answer.
final class CodeBridge: @unchecked Sendable {
    var onRequest: ((Bool, String?) -> Void)?
    /// False in the background: nobody can answer, so give up at once.
    var interactive = true
    private let lock = NSLock()
    private var reply: String?
    private let semaphore = DispatchSemaphore(value: 0)

    /// Background thread only. Waits up to 10 minutes for the user.
    func ask(sms: Bool, lastError: String?) -> String? {
        guard interactive else { return nil }
        lock.lock(); reply = nil; lock.unlock()
        onRequest?(sms, lastError)
        guard semaphore.wait(timeout: .now() + 600) == .success else { return nil }
        lock.lock(); defer { lock.unlock() }
        return reply
    }

    func answer(_ code: String?) {
        lock.lock(); reply = code; lock.unlock()
        semaphore.signal()
    }
}

/// The Apple ID password, in this iPhone's keychain (this device only).
enum Keychain {
    private static let base: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "WanderPort.signing",
        kSecAttrAccount as String: "apple-id-password",
    ]

    static func read() -> String? {
        var q = base
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func write(_ password: String) {
        delete()
        var q = base
        q[kSecValueData as String] = Data(password.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }

    static func delete() { SecItemDelete(base as CFDictionary) }
}
