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
        case .noPairingFile: return "Import a pairing file first (Setup)."
        case .badAddress(let a): return "“\(a)” is not a valid IP address."
        case .needsDeveloperImage: return "The Developer Disk Image is not mounted. Import DeveloperDiskImage.dmg and its .signature in Setup."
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

    func connect(pairing: Data, host: String, image: Data?, signature: Data?) async throws -> ConnectResult {
        try await run { [self] in
            teardown()
            guard !pairing.isEmpty else { throw LinkError.noPairingFile }
            pairingData = pairing
            self.host = host

            let prov = try makeProvider()
            provider = prov

            let version = (try? readProductVersion(prov)) ?? "?"
            if let major = Int(version.split(separator: ".").first ?? ""), major >= 17 {
                throw LinkError.unsupportedVersion(version)
            }

            let already = try ensureDeveloperImage(prov, image: image, signature: signature)
            simulator = try openSimulator(prov)
            return ConnectResult(iosVersion: version, imageWasAlreadyMounted: already)
        }
    }

    /// Diagnostics: opens a lockdown session at `address` and returns the iOS version.
    /// Doesn't touch the current connection.
    func probe(pairing: Data, address: String) async throws -> String {
        try await run { [self] in
            guard !pairing.isEmpty else { throw LinkError.noPairingFile }
            pairingData = pairing
            let prov = try makeProvider(host: address)
            defer { idevice_provider_free(prov) }
            return try readProductVersion(prov)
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
            do {
                try sendClear()
            } catch {
                try reopenSimulator()
                try sendClear()
            }
        }
    }

    func disconnect() async {
        _ = try? await run { [self] in teardown() }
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
        if provider == nil {
            guard !pairingData.isEmpty else { throw LinkError.notConnected }
            provider = try makeProvider()
        }
        do {
            simulator = try openSimulator(provider!)
        } catch {
            // Provider itself may be stale; rebuild it from scratch.
            if let p = provider { idevice_provider_free(p); provider = nil }
            let p = try makeProvider()
            provider = p
            simulator = try openSimulator(p)
        }
    }

    private func teardown() {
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

    private func readProductVersion(_ prov: OpaquePointer) throws -> String {
        var client: OpaquePointer?
        try check(lockdownd_connect(prov, &client), "Connect to lockdownd")
        defer { if let client { lockdownd_client_free(client) } }

        let pf = try makePairingHandle()
        defer { idevice_pairing_file_free(pf) }
        try check(lockdownd_start_session(client, pf), "Start lockdown session (is the pairing file for this iPhone?)")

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
    private func ensureDeveloperImage(_ prov: OpaquePointer, image: Data?, signature: Data?) throws -> Bool {
        var mounter: OpaquePointer?
        try check(image_mounter_connect(prov, &mounter), "Connect to image mounter")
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

    private func openSimulator(_ prov: OpaquePointer) throws -> OpaquePointer {
        var sim: OpaquePointer?
        try check(lockdown_location_simulation_connect(prov, &sim), "Start location service")
        guard let sim else { throw LinkError.notConnected }
        return sim
    }
}
