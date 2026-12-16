import Foundation

/// A socket address built from an IPv4 or IPv6 string.
struct SocketAddress {
    var storage = sockaddr_storage()
    let length: socklen_t
    let family: Int32

    init?(host: String, port: UInt16) {
        var v4 = in_addr()
        var v6 = in6_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            var a = sockaddr_in()
            a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            a.sin_family = sa_family_t(AF_INET)
            a.sin_port = port.bigEndian
            a.sin_addr = v4
            withUnsafeMutablePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee = a }
            }
            length = socklen_t(MemoryLayout<sockaddr_in>.size)
            family = AF_INET
        } else if inet_pton(AF_INET6, host, &v6) == 1 {
            var a = sockaddr_in6()
            a.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            a.sin6_family = sa_family_t(AF_INET6)
            a.sin6_port = port.bigEndian
            a.sin6_addr = v6
            withUnsafeMutablePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee = a }
            }
            length = socklen_t(MemoryLayout<sockaddr_in6>.size)
            family = AF_INET6
        } else {
            return nil
        }
    }

    func withSockaddr<T>(_ body: (UnsafePointer<sockaddr>) throws -> T) rethrows -> T {
        var s = storage
        return try withUnsafePointer(to: &s) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { try body($0) }
        }
    }
}

/// Checks whether this iPhone's developer service (lockdownd, port 62078) can be reached
/// directly from inside an app, without any VPN.
enum DirectProbe {
    struct Candidate: Hashable {
        let label: String
        let address: String
    }

    enum TCPResult: Equatable, CustomStringConvertible {
        case open, refused, timeout, failed(String)
        var description: String {
            switch self {
            case .open: return "port open"
            case .refused: return "refused"
            case .timeout: return "no answer (timeout)"
            case .failed(let s): return s
            }
        }
    }

    /// Loopback addresses plus every IPv4 address the phone has right now (Wi‑Fi, cellular, hotspot…).
    static func candidates() -> [Candidate] {
        var out = [Candidate(label: "Loopback", address: "127.0.0.1"),
                   Candidate(label: "Loopback IPv6", address: "::1")]
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return out }
        defer { freeifaddrs(list) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = p.pointee
            guard (ifa.ifa_flags & UInt32(IFF_UP)) != 0, let sa = ifa.ifa_addr,
                  sa.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let name = String(cString: ifa.ifa_name)
            if name.hasPrefix("lo") || name.hasPrefix("utun") { continue } // loopback is above; utun = VPNs
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                var a = $0.pointee.sin_addr
                _ = inet_ntop(AF_INET, &a, &buf, socklen_t(INET_ADDRSTRLEN))
            }
            let label: String
            if name == "en0" { label = "Wi‑Fi (en0)" }
            else if name.hasPrefix("pdp_ip") { label = "Cellular (\(name))" }
            else if name.hasPrefix("bridge") { label = "Hotspot (\(name))" }
            else { label = name }
            let c = Candidate(label: label, address: String(cString: buf))
            if !out.contains(c) { out.append(c) }
        }
        return out
    }

    /// Plain TCP connect with a timeout, off the main thread.
    static func tcp(_ host: String, port: UInt16 = 62078, timeoutMs: Int32 = 2000) async -> TCPResult {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: tcpSync(host, port: port, timeoutMs: timeoutMs))
            }
        }
    }

    private static func tcpSync(_ host: String, port: UInt16, timeoutMs: Int32) -> TCPResult {
        guard let addr = SocketAddress(host: host, port: port) else { return .failed("not an IP address") }
        let fd = socket(addr.family, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return .failed("socket: \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)

        let rc = addr.withSockaddr { connect(fd, $0, addr.length) }
        if rc == 0 { return .open }
        if errno == ECONNREFUSED { return .refused }
        guard errno == EINPROGRESS else { return .failed(String(cString: strerror(errno))) }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let ready = poll(&pfd, 1, timeoutMs)
        if ready == 0 { return .timeout }
        if ready < 0 { return .failed("poll: \(String(cString: strerror(errno)))") }
        var err: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
        if err == 0 { return .open }
        return err == ECONNREFUSED ? .refused : .failed(String(cString: strerror(err)))
    }
}
