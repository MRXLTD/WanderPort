import Foundation
import CryptoKit

/// A minimal WireGuard *responder* on 127.0.0.1 that mirrors every packet back to the sender.
///
/// The official WireGuard app runs a tunnel whose only peer is this endpoint, with
/// interface address 10.7.0.0 and AllowedIPs 10.7.0.1/32. When an app on the iPhone opens a
/// connection to 10.7.0.1, the packet arrives here; swapping source and destination turns it
/// into an inbound packet from 10.7.0.1 to the phone's own tunnel address, so the phone's own
/// services (lockdownd) answer it, and the replies are mirrored the same way. The checksums
/// stay valid because a ones'-complement sum doesn't depend on the order of the addresses.
/// No traffic ever leaves the device.
final class LoopbackPeer: @unchecked Sendable {
    struct Stats {
        var listening = false
        var handshakes = 0
        var packets = 0
        var lastHandshake: Date?
        var lastPacket: Date?
        var error: String?
    }

    private struct Session {
        let localIndex: UInt32
        let remoteIndex: UInt32
        let receiveKey: [UInt8]
        let sendKey: [UInt8]
        var sendCounter: UInt64 = 0
        let created = Date()
    }

    let port: UInt16
    private let staticKey: Curve25519.KeyAgreement.PrivateKey
    private let staticPublic: [UInt8]
    private let allowedClient: [UInt8]?
    private let initialChain: [UInt8]
    private let initialHash: [UInt8]
    private let mac1Key: [UInt8]

    private let lock = NSLock()
    private var _stats = Stats()
    private var fd: Int32 = -1
    private var running = false
    private var thread: Thread?
    private var sessions: [UInt32: Session] = [:]   // socket thread only

    /// - Parameters:
    ///   - staticKey: this peer's private key (its public key goes in the client config).
    ///   - allowedClient: if set, only this client public key may connect.
    init(staticKey: Curve25519.KeyAgreement.PrivateKey, allowedClient: [UInt8]? = nil, port: UInt16 = 51821) {
        self.port = port
        self.staticKey = staticKey
        self.staticPublic = Array(staticKey.publicKey.rawRepresentation)
        self.allowedClient = allowedClient
        let c = Noise.hash(Noise.construction)
        initialChain = c
        initialHash = Noise.hash(Noise.hash(c, Noise.identifier), staticPublic)
        mac1Key = Noise.hash(Noise.labelMAC1, staticPublic)
    }

    var stats: Stats {
        lock.lock(); defer { lock.unlock() }
        return _stats
    }

    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    private func update(_ f: (inout Stats) -> Void) {
        lock.lock(); f(&_stats); lock.unlock()
    }

    // MARK: Lifecycle

    func start() throws {
        lock.lock()
        if running { lock.unlock(); return }
        lock.unlock()

        let s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard s >= 0 else { throw PeerError.socket(errno) }
        var yes: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else {
            let e = errno
            close(s)
            update { $0.error = PeerError.bind(e, port).localizedDescription; $0.listening = false }
            throw PeerError.bind(e, port)
        }

        lock.lock()
        fd = s
        running = true
        lock.unlock()
        update { $0.listening = true; $0.error = nil }

        let t = Thread { [weak self] in self?.loop(socket: s) }
        t.name = "LoopbackPeer"
        t.qualityOfService = .userInitiated
        thread = t
        t.start()
    }

    func stop() {
        lock.lock()
        let s = fd
        running = false
        fd = -1
        lock.unlock()
        if s >= 0 { close(s) }
        update { $0.listening = false }
    }

    // MARK: Socket loop

    private func loop(socket s: Int32) {
        var buf = [UInt8](repeating: 0, count: 65_536)
        while isRunning {
            var from = sockaddr_in()
            var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = buf.withUnsafeMutableBytes { raw in
                withUnsafeMutablePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(s, raw.baseAddress, raw.count, 0, $0, &fromLen)
                    }
                }
            }
            if n < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { continue }
                break // socket closed or dead
            }
            guard n >= 4 else { continue }
            let msg = Array(buf[0..<n])
            guard let reply = handle(msg) else { continue }
            _ = reply.withUnsafeBytes { raw in
                withUnsafePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(s, raw.baseAddress, raw.count, 0, $0, fromLen)
                    }
                }
            }
        }
        lock.lock()
        let stillOwned = fd == s
        if stillOwned { running = false; fd = -1 }
        lock.unlock()
        if stillOwned { close(s) }
        update { $0.listening = false }
    }

    /// Processes one datagram; returns the datagram to send back, if any.
    func handle(_ msg: [UInt8]) -> [UInt8]? {
        guard msg[1] == 0, msg[2] == 0, msg[3] == 0 else { return nil }
        switch msg[0] {
        case 1 where msg.count == 148: return try? handshake(msg)
        case 4 where msg.count >= 32: return try? transport(msg)
        default: return nil   // cookie replies and anything else are ignored
        }
    }

    // MARK: Handshake (responder side, whitepaper §5.4.2–5.4.3)

    private func handshake(_ msg: [UInt8]) throws -> [UInt8]? {
        guard Noise.mac(key: mac1Key, Array(msg[0..<116])) == Array(msg[116..<132]) else { return nil }

        let senderIndex = msg.le32(at: 4)
        let ephemeralI = Array(msg[8..<40])
        let encryptedStatic = Array(msg[40..<88])
        let encryptedTimestamp = Array(msg[88..<116])

        var c = Noise.kdf1(initialChain, ephemeralI)
        var h = Noise.hash(initialHash, ephemeralI)
        var k: [UInt8]
        (c, k) = Noise.kdf2(c, try Noise.dh(staticKey, ephemeralI))
        let staticI = try Noise.open(key: k, counter: 0, encryptedStatic, ad: h)
        h = Noise.hash(h, encryptedStatic)
        if let allowedClient, allowedClient != staticI { return nil }
        (c, k) = Noise.kdf2(c, try Noise.dh(staticKey, staticI))
        _ = try Noise.open(key: k, counter: 0, encryptedTimestamp, ad: h)
        h = Noise.hash(h, encryptedTimestamp)

        let ephemeralR = Curve25519.KeyAgreement.PrivateKey()
        let ephemeralRPub = Array(ephemeralR.publicKey.rawRepresentation)
        c = Noise.kdf1(c, ephemeralRPub)
        h = Noise.hash(h, ephemeralRPub)
        c = Noise.kdf1(c, try Noise.dh(ephemeralR, ephemeralI))
        c = Noise.kdf1(c, try Noise.dh(ephemeralR, staticI))
        let (c3, tau, k3) = Noise.kdf3(c, [UInt8](repeating: 0, count: 32)) // no preshared key
        c = c3
        h = Noise.hash(h, tau)
        let empty = try Noise.seal(key: k3, counter: 0, [], ad: h)

        var localIndex = UInt32.random(in: 1...UInt32.max)
        while sessions[localIndex] != nil { localIndex = UInt32.random(in: 1...UInt32.max) }

        var out: [UInt8] = [2, 0, 0, 0]
        out.appendLE(localIndex)
        out.appendLE(senderIndex)
        out += ephemeralRPub
        out += empty
        out += Noise.mac(key: Noise.hash(Noise.labelMAC1, staticI), out)
        out += [UInt8](repeating: 0, count: 16) // mac2: no cookie

        let (receiveKey, sendKey) = Noise.kdf2(c, [])
        prune()
        sessions[localIndex] = Session(localIndex: localIndex, remoteIndex: senderIndex,
                                       receiveKey: receiveKey, sendKey: sendKey)
        update { $0.handshakes += 1; $0.lastHandshake = Date() }
        return out
    }

    private func prune() {
        let cutoff = Date().addingTimeInterval(-300)
        sessions = sessions.filter { $0.value.created > cutoff }
        if sessions.count > 16, let oldest = sessions.min(by: { $0.value.created < $1.value.created }) {
            sessions[oldest.key] = nil
        }
    }

    // MARK: Transport data (§5.4.6)

    private func transport(_ msg: [UInt8]) throws -> [UInt8]? {
        let receiver = msg.le32(at: 4)
        let counter = msg.le64(at: 8)
        guard var session = sessions[receiver] else { return nil }
        var packet = try Noise.open(key: session.receiveKey, counter: counter, Array(msg[16...]), ad: [])
        guard !packet.isEmpty else { return nil }  // keepalive
        guard Self.mirror(&packet) else { return nil }

        let sealed = try Noise.seal(key: session.sendKey, counter: session.sendCounter, packet, ad: [])
        var out: [UInt8] = [4, 0, 0, 0]
        out.appendLE(session.remoteIndex)
        out.appendLE(session.sendCounter)
        out += sealed
        session.sendCounter += 1
        sessions[receiver] = session
        update { $0.packets += 1; $0.lastPacket = Date() }
        return out
    }

    /// Swaps source and destination addresses of an IPv4 or IPv6 packet in place.
    static func mirror(_ p: inout [UInt8]) -> Bool {
        guard let first = p.first else { return false }
        switch first >> 4 {
        case 4 where p.count >= 20:
            for i in 0..<4 { p.swapAt(12 + i, 16 + i) }
            return true
        case 6 where p.count >= 40:
            for i in 0..<16 { p.swapAt(8 + i, 24 + i) }
            return true
        default:
            return false
        }
    }
}

enum PeerError: LocalizedError {
    case socket(Int32)
    case bind(Int32, UInt16)

    var errorDescription: String? {
        switch self {
        case .socket(let e): return "Couldn't open a UDP socket (\(String(cString: strerror(e))))."
        case .bind(let e, let port):
            return "Port \(port) on 127.0.0.1 is busy or unavailable (\(String(cString: strerror(e))))."
        }
    }
}
