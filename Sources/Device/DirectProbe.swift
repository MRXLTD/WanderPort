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

    /// A VPN tunnel interface (utun*) with an IPv4 address, e.g. LocalDevVPN's.
    struct VPNInterface: Hashable {
        let name: String
        let index: UInt32
        let address: String
    }

    static func vpnInterfaces() -> [VPNInterface] {
        var out: [VPNInterface] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return out }
        defer { freeifaddrs(list) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = p.pointee
            guard (ifa.ifa_flags & UInt32(IFF_UP)) != 0, let sa = ifa.ifa_addr,
                  sa.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let name = String(cString: ifa.ifa_name)
            guard name.hasPrefix("utun") else { continue }
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                var a = $0.pointee.sin_addr
                _ = inet_ntop(AF_INET, &a, &buf, socklen_t(INET_ADDRSTRLEN))
            }
            let v = VPNInterface(name: name, index: if_nametoindex(ifa.ifa_name), address: String(cString: buf))
            if !out.contains(v) { out.append(v) }
        }
        return out
    }

    /// Plain TCP connect with a timeout, off the main thread. With `boundTo`, the socket is
    /// pinned to that interface (IP_BOUND_IF), ignoring the routing table.
    static func tcp(_ host: String, port: UInt16 = 62078, timeoutMs: Int32 = 2000, boundTo: UInt32? = nil) async -> TCPResult {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                switch openSocket(host, port: port, timeoutMs: timeoutMs, boundTo: boundTo) {
                case .success(let fd): close(fd); cont.resume(returning: .open)
                case .failure(let r): cont.resume(returning: r)
                }
            }
        }
    }

    /// Connects and returns the socket (caller closes it), or why it failed.
    static func openSocket(_ host: String, port: UInt16, timeoutMs: Int32, boundTo: UInt32?) -> Result<Int32, TCPResult> {
        guard let addr = SocketAddress(host: host, port: port) else { return .failure(.failed("not an IP address")) }
        let fd = socket(addr.family, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return .failure(.failed("socket: \(String(cString: strerror(errno)))")) }
        var keep = false
        defer { if !keep { close(fd) } }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        if var idx = boundTo {
            let level = addr.family == AF_INET6 ? IPPROTO_IPV6 : IPPROTO_IP
            let opt: Int32 = addr.family == AF_INET6 ? 125 /* IPV6_BOUND_IF */ : 25 /* IP_BOUND_IF */
            if setsockopt(fd, level, opt, &idx, socklen_t(MemoryLayout<UInt32>.size)) != 0 {
                return .failure(.failed("bind to interface: \(String(cString: strerror(errno)))"))
            }
        }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        let rc = addr.withSockaddr { connect(fd, $0, addr.length) }
        if rc != 0 {
            if errno == ECONNREFUSED { return .failure(.refused) }
            guard errno == EINPROGRESS else { return .failure(.failed(String(cString: strerror(errno)))) }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let ready = poll(&pfd, 1, timeoutMs)
            if ready == 0 { return .failure(.timeout) }
            if ready < 0 { return .failure(.failed("poll: \(String(cString: strerror(errno)))")) }
            var err: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
            if err != 0 { return .failure(err == ECONNREFUSED ? .refused : .failed(String(cString: strerror(err)))) }
        }
        _ = fcntl(fd, F_SETFL, flags)   // back to blocking; idevice sets its own mode
        keep = true
        return .success(fd)
    }
}

extension DirectProbe.TCPResult: Error {}
