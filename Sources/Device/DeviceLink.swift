import Foundation

/// Error thrown by any idevice FFI call.
struct IdeviceError: LocalizedError {
    let code: Int32
    let message: String
    var errorDescription: String? { message }
}

enum LinkError: LocalizedError {
    case noPairingFile
    case badAddress(String)
    case needsDeveloperImage
    case unsupportedVersion(String)
    case notConnected

    var errorDescription: String? {
        switch self {
        case .noPairingFile: return "Add your pairing file in Setup first."
        case .badAddress(let a): return "“\(a)” is not a valid IP address."
        case .needsDeveloperImage: return "The developer image is not mounted and could not be downloaded. Check the internet connection and try again."
        case .unsupportedVersion(let v): return "iOS \(v) uses a different location service (iOS 17+). This build targets iOS 16."
        case .notConnected: return "Not connected to the device."
        }
    }
}

/// Converts a returned `IdeviceFfiError*` into a Swift error, freeing it.
@inline(__always)
private func check(_ err: UnsafeMutablePointer<IdeviceFfiError>?, _ what: String) throws {
    guard let err else { return }
    let msg = err.pointee.message.map { String(cString: $0) } ?? "unknown error"
    let code = err.pointee.code
    idevice_error_free(err)
    throw IdeviceError(code: code, message: "\(what) failed (\(code)): \(msg)")
}

/// Talks to the iPhone's own lockdownd through the loopback VPN (default 10.7.0.1),
/// the same way a computer would over Wi‑Fi. All FFI calls are blocking, so they
/// run on one private serial queue; the public API is async.
final class DeviceLink: @unchecked Sendable {
    private let queue = DispatchQueue(label: "wanderport.device", qos: .userInitiated)

    // Only touched on `queue`.
    private var provider: OpaquePointer?
    private var simulator: OpaquePointer?
    private var pairingData = Data()
    private var host = "10.7.0.1"
    /// When set, every socket is pinned to this VPN interface instead of following the routing
    /// table (works around iOS 16 sending 10.7.0.1 out over Wi‑Fi with some LocalDevVPN settings).
    private var boundIf: UInt32?

    init() {
        idevice_set_global_timeout(8) // never hang forever on an unreachable address
    }

    // MARK: Heartbeat
    // Over a network connection (the VPN), iOS kills every service a client opens unless that
    // client also answers the com.apple.mobile.heartbeat "Marco" pings with "Polo".
    // USB connections don't need it; without it the location service is reset at once.

    private let hbLock = NSLock()
    private var hbGeneration = 0       // guarded by hbLock; 0 = stopped
    private var hbAliveGeneration = 0  // guarded by hbLock

    private var heartbeatAlive: Bool {
        hbLock.lock(); defer { hbLock.unlock() }
        return hbGeneration != 0 && hbAliveGeneration == hbGeneration
    }

    /// Queue only. Opens the heartbeat service and answers it on a dedicated thread.
    private func startHeartbeat() throws {
        stopHeartbeat()
        var hb: OpaquePointer?
        if boundIf != nil {
            let dev = try boundService("com.apple.mobile.heartbeat")
            try check(heartbeat_new(dev, &hb), "Start heartbeat")
        } else {
            guard let provider else { throw LinkError.notConnected }
            try check(heartbeat_connect(provider, &hb), "Start heartbeat")
        }
        guard let hb else { throw LinkError.notConnected }

        hbLock.lock()
        hbGeneration += 1
        let gen = hbGeneration
        hbAliveGeneration = gen
        hbLock.unlock()

        let thread = Thread { [weak self] in
            var interval: UInt64 = 15
            while let self {
                self.hbLock.lock(); let current = self.hbGeneration; self.hbLock.unlock()
                guard current == gen else { break }
                var next: UInt64 = 0
                if let err = heartbeat_get_marco(hb, interval + 10, &next) { idevice_error_free(err); break }
                interval = next > 0 ? next : 15
                if let err = heartbeat_send_polo(hb) { idevice_error_free(err); break }
            }
            heartbeat_client_free(hb)
            if let self {
                self.hbLock.lock()
                if self.hbAliveGeneration == gen { self.hbAliveGeneration = 0 }
                self.hbLock.unlock()
            }
        }
        thread.name = "wanderport.heartbeat"
        thread.start()
    }

    private func stopHeartbeat() {
        hbLock.lock(); hbGeneration = 0; hbLock.unlock()   // the thread exits after its next ping
    }

    struct ConnectResult {
        let iosVersion: String
        let imageWasAlreadyMounted: Bool
    }

    private func run<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            queue.async { cont.resume(with: Result { try body() }) }
        }
    }

    // MARK: Public API

    func connect(pairing: Data, host: String, boundTo: UInt32? = nil,
                 image: Data?, signature: Data?) async throws -> ConnectResult {
        try await run { [self] in
            teardown()
            guard !pairing.isEmpty else { throw LinkError.noPairingFile }
            pairingData = pairing
            self.host = host
            self.boundIf = boundTo

            if boundIf == nil { provider = try makeProvider() }

            let version = try readProductVersion()
            try startHeartbeat()
            if let major = Int(version.split(separator: ".").first ?? ""), major >= 17 {
                throw LinkError.unsupportedVersion(version)
            }

            // If the location service starts, the developer image is already mounted
            // (e.g. mounted earlier from a PC): don't touch the image mounter at all.
            if let sim = try? openSimulator() {
                simulator = sim
                return ConnectResult(iosVersion: version, imageWasAlreadyMounted: true)
            }
            do {
                let already = try ensureDeveloperImage(image: image, signature: signature)
                simulator = try openSimulator()
                return ConnectResult(iosVersion: version, imageWasAlreadyMounted: already)
            } catch {
                // A mount attempt can fail even though an image ended up mounted; check once more.
                if let sim = try? openSimulator() {
                    simulator = sim
                    return ConnectResult(iosVersion: version, imageWasAlreadyMounted: true)
                }
                throw error
            }
        }
    }

    func setLocation(latitude: Double, longitude: Double) async throws {
        try await run { [self] in
            let lat = String(format: "%.7f", latitude)
            let lon = String(format: "%.7f", longitude)
            do {
                try sendSet(lat, lon)
            } catch {
                // The service socket may have been dropped (VPN toggled, app suspended). Reopen once.
                try reopenSimulator()
                try sendSet(lat, lon)
            }
        }
    }

    func clearLocation() async throws {
        try await run { [self] in
            // Always on a fresh connection: a socket that went stale while WanderPort was in the
            // background can accept the write without the iPhone ever receiving it, and the
            // virtual location would stay.
            do {
                try reopenSimulator()
                try sendClear()
            } catch {
                try reopenSimulator()
                try sendClear()
            }
        }
    }

    /// Restores the real GPS, then closes the connection.
    func disconnect() async {
        _ = try? await run { [self] in
            try? sendClear()
            teardown()
        }
    }

    /// For app termination: clears the simulated location, waiting at most `timeout` seconds.
    /// Safe to call from the main thread (the work runs on the device queue).
    @discardableResult
    func clearLocationBlocking(timeout: TimeInterval) -> Bool {
        let done = DispatchSemaphore(value: 0)
        var ok = false
        queue.async { [self] in
            ok = (try? sendClear()) != nil || ((try? reopenSimulator()) != nil && (try? sendClear()) != nil)
            done.signal()
        }
        return done.wait(timeout: .now() + timeout) == .success && ok
    }

    // MARK: Provisioning profiles (signing refresh)

    /// Installs a provisioning profile on the phone (misagent). Apps already signed with the same
    /// certificate pick it up at their next launch; nothing is reinstalled.
    func installProfile(_ data: Data) async throws {
        try await run { [self] in
            guard boundIf == nil, let provider else { throw LinkError.notConnected }
            var client: OpaquePointer?
            try check(misagent_connect(provider, &client), "Connect to profile service")
            guard let client else { throw LinkError.notConnected }
            defer { misagent_client_free(client) }
            try data.withUnsafeBytes { raw in
                let p = raw.bindMemory(to: UInt8.self).baseAddress
                try check(misagent_install(client, p, data.count), "Install profile")
            }
        }
    }

    /// All provisioning profiles installed on the phone (raw signed data).
    func installedProfiles() async throws -> [Data] {
        try await run { [self] in
            guard boundIf == nil, let provider else { throw LinkError.notConnected }
            var client: OpaquePointer?
            try check(misagent_connect(provider, &client), "Connect to profile service")
            guard let client else { throw LinkError.notConnected }
            defer { misagent_client_free(client) }
            var ptrs: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?
            var lens: UnsafeMutablePointer<Int>?
            var count = 0
            try check(misagent_copy_all(client, &ptrs, &lens, &count), "List profiles")
            defer { misagent_free_profiles(ptrs, lens, count) }
            var out: [Data] = []
            if let ptrs, let lens {
                for i in 0..<count { if let p = ptrs[i] { out.append(Data(bytes: p, count: lens[i])) } }
            }
            return out
        }
    }

    // MARK: Internals (queue only)

    private func sendSet(_ lat: String, _ lon: String) throws {
        guard let simulator else { throw LinkError.notConnected }
        try check(lockdown_location_simulation_set(simulator, lat, lon), "Set location")
    }

    private func sendClear() throws {
        guard let simulator else { throw LinkError.notConnected }
        try check(lockdown_location_simulation_clear(simulator), "Clear location")
    }

    private func reopenSimulator() throws {
        if let s = simulator { lockdown_location_simulation_free(s); simulator = nil }
        guard !pairingData.isEmpty else { throw LinkError.notConnected }
        if boundIf == nil && provider == nil { provider = try makeProvider() }
        if !heartbeatAlive { try startHeartbeat() }
        do {
            simulator = try openSimulator()
        } catch {
            guard boundIf == nil else { throw error }
            // Provider itself may be stale; rebuild it from scratch.
            if let p = provider { idevice_provider_free(p); provider = nil }
            provider = try makeProvider()
            try startHeartbeat()
            simulator = try openSimulator()
        }
    }

    private func teardown() {
        stopHeartbeat()
        if let s = simulator { lockdown_location_simulation_free(s); simulator = nil }
        if let p = provider { idevice_provider_free(p); provider = nil }
    }

    /// A fresh pairing-file handle. Each provider consumes one, and lockdown sessions borrow one.
    private func makePairingHandle() throws -> OpaquePointer {
        var pf: OpaquePointer?
        try pairingData.withUnsafeBytes { raw in
            let base = raw.bindMemory(to: UInt8.self).baseAddress
            try check(idevice_pairing_file_from_bytes(base, numericCast(raw.count), &pf), "Read pairing file")
        }
        guard let pf else { throw LinkError.noPairingFile }
        return pf
    }

    private func makeProvider(host target: String? = nil) throws -> OpaquePointer {
        let target = target ?? host
        guard let addr = SocketAddress(host: target, port: 62078) else { throw LinkError.badAddress(target) } // lockdownd

        let pf = try makePairingHandle() // consumed by the provider on success
        var prov: OpaquePointer?
        let err = addr.withSockaddr { sa in
            idevice_tcp_provider_new(sa, pf, "WanderPort", &prov)
        }
        try check(err, "Create device connection")
        guard let prov else { throw LinkError.notConnected }
        return prov
    }

    // MARK: Sockets pinned to the VPN interface (used when boundIf is set)

    /// An idevice handle over a fresh socket to `host:port`, pinned to the VPN interface.
    private func boundDevice(port: UInt16) throws -> OpaquePointer {
        guard let ifIndex = boundIf else { throw LinkError.notConnected }
        let fd: Int32
        switch DirectProbe.openSocket(host, port: port, timeoutMs: 5000, boundTo: ifIndex) {
        case .success(let s): fd = s
        case .failure(let r): throw IdeviceError(code: -1, message: "Connect to \(host):\(port) failed: \(r)")
        }
        defer { close(fd) } // idevice_from_fd keeps its own duplicate
        var dev: OpaquePointer?
        try check(idevice_from_fd(fd, "WanderPort", &dev), "Open device socket")
        guard let dev else { throw LinkError.notConnected }
        return dev
    }

    /// A lockdown client with a session already started.
    private func lockdownClient() throws -> OpaquePointer {
        var client: OpaquePointer?
        if boundIf != nil {
            let dev = try boundDevice(port: 62078)
            try check(lockdownd_new(dev, &client), "Connect to lockdownd") // consumes dev
        } else {
            guard let provider else { throw LinkError.notConnected }
            try check(lockdownd_connect(provider, &client), "Connect to lockdownd")
        }
        guard let client else { throw LinkError.notConnected }
        do {
            let pf = try makePairingHandle()
            defer { idevice_pairing_file_free(pf) }
            try check(lockdownd_start_session(client, pf), "Start lockdown session (is the pairing file for this iPhone?)")
        } catch {
            lockdownd_client_free(client); throw error
        }
        return client
    }

    /// Starts a lockdown service and returns a pinned, ready-to-use socket to it.
    private func boundService(_ name: String) throws -> OpaquePointer {
        let client = try lockdownClient()
        defer { lockdownd_client_free(client) }
        var port: UInt16 = 0
        var ssl = false
        try check(lockdownd_start_service(client, name, &port, &ssl), "Start \(name)")
        let dev = try boundDevice(port: port)
        if ssl {
            do {
                let pf = try makePairingHandle()
                defer { idevice_pairing_file_free(pf) }
                try check(idevice_start_session(dev, pf, false), "Secure \(name)")
            } catch {
                idevice_free(dev); throw error
            }
        }
        return dev
    }

    private func readProductVersion() throws -> String {
        let client = try lockdownClient()
        defer { lockdownd_client_free(client) }

        var node: plist_t?
        try check(lockdownd_get_value(client, "ProductVersion", nil, &node), "Read iOS version")
        guard let node else { return "?" }
        defer { plist_free(node) }
        var cstr: UnsafeMutablePointer<CChar>?
        plist_get_string_val(node, &cstr)
        guard let cstr else { return "?" }
        defer { free(cstr) }
        return String(cString: cstr)
    }

    /// Returns true if an image was already mounted (mounts persist until reboot).
    private func ensureDeveloperImage(image: Data?, signature: Data?) throws -> Bool {
        var mounter: OpaquePointer?
        if boundIf != nil {
            let dev = try boundService("com.apple.mobile.mobile_image_mounter")
            try check(image_mounter_new(dev, &mounter), "Connect to image mounter")
        } else {
            guard let provider else { throw LinkError.notConnected }
            try check(image_mounter_connect(provider, &mounter), "Connect to image mounter")
        }
        defer { if let mounter { image_mounter_free(mounter) } }

        var sig: UnsafeMutablePointer<UInt8>?
        var sigLen: size_t = 0
        if let err = image_mounter_lookup_image(mounter, "Developer", &sig, &sigLen) {
            idevice_error_free(err) // "not found" is reported as an error; treat as not mounted
        } else if let sig, sigLen > 0 {
            idevice_data_free(sig, numericCast(sigLen))
            return true
        }

        guard let image, let signature, !image.isEmpty, !signature.isEmpty else {
            throw LinkError.needsDeveloperImage
        }
        try image.withUnsafeBytes { ib in
            try signature.withUnsafeBytes { sb in
                try check(image_mounter_mount_developer(mounter,
                                                        ib.bindMemory(to: UInt8.self).baseAddress, numericCast(ib.count),
                                                        sb.bindMemory(to: UInt8.self).baseAddress, numericCast(sb.count)),
                          "Mount Developer Disk Image")
            }
        }
        return false
    }

    private func openSimulator() throws -> OpaquePointer {
        var sim: OpaquePointer?
        if boundIf != nil {
            let dev = try boundService("com.apple.dt.simulatelocation")
            try check(lockdown_location_simulation_new(dev, &sim), "Start location service")
        } else {
            guard let provider else { throw LinkError.notConnected }
            try check(lockdown_location_simulation_connect(provider, &sim), "Start location service")
        }
        guard let sim else { throw LinkError.notConnected }
        return sim
    }
}
