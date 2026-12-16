// Test driver for the loopback WireGuard peer (macOS, compiled with swiftc in CI).
//   peer-test selftest              crypto vectors + an in-process handshake/transport round trip
//   peer-test serve <conf> <secs>   run the peer, write a client config for wireguard-go, then print stats
import Foundation
import CryptoKit

func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }
var failures = 0
func expect(_ name: String, _ got: [UInt8], _ want: String) {
    if hex(got) == want { print("ok   \(name)") } else { print("FAIL \(name)\n  got  \(hex(got))\n  want \(want)"); failures += 1 }
}
func expect(_ name: String, _ cond: Bool) {
    if cond { print("ok   \(name)") } else { print("FAIL \(name)"); failures += 1 }
}

func selftest() {
    // Reference values from Python's hashlib / hmac.
    let m = (0..<200).map { UInt8($0) }
    let k = (0..<32).map { UInt8($0) }
    expect("blake2s(abc)", BLAKE2s.hash(Array("abc".utf8)), "508c5e8c327c14e2e1a72ba34eeb452f37458b209ed63a294d999b4c86675982")
    expect("blake2s(empty)", BLAKE2s.hash([]), "69217a3079908094e11121d042354a7c1f55b6482ca1a51e1b250dfd1ed0eef9")
    expect("blake2s(200 bytes)", BLAKE2s.hash(m), "6d244e1a06ce4ef578dd0f63aff0936706735119ca9c8d22d86c801414ab9741")
    expect("mac16", Noise.mac(key: k, m), "42a6f8ff590af21b512e9e088257aa34")
    expect("hmac", Noise.hmac(key: k, m), "543eec9b22646365ef782d72dae137cc761d018005f8d33d0f20bfbd01e62974")
    expect("hmac(empty)", Noise.hmac(key: k, []), "e2641d24dfa8dd89e8cb77f1cdc77d8c006e5bebdfc4d6a3a3a6f8d5b7586fb0")
    expect("Ci", Noise.hash(Noise.construction), "60e26daef327efc02ec335e2a025d2d016eb4206f87277f52d38d1988b78cd36")
    expect("Hi", Noise.hash(Noise.hash(Noise.construction), Noise.identifier), "2211b361081ac566691243db458ad5322d9c6c662293e8b70ee19c65ba079ef3")

    // In-process round trip with a test initiator (§5.4.2, initiator side).
    do {
        let keys = PeerKeys.fresh()
        let peer = LoopbackPeer(staticKey: keys.peerKey, allowedClient: keys.clientPublic)
        let clientS = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: keys.clientPrivate)
        let clientSPub = Array(clientS.publicKey.rawRepresentation)
        let peerPub = Array(keys.peerKey.publicKey.rawRepresentation)

        var c = Noise.hash(Noise.construction)
        var h = Noise.hash(Noise.hash(c, Noise.identifier), peerPub)
        let e = Curve25519.KeyAgreement.PrivateKey()
        let ePub = Array(e.publicKey.rawRepresentation)
        c = Noise.kdf1(c, ePub); h = Noise.hash(h, ePub)
        var key: [UInt8]
        (c, key) = Noise.kdf2(c, try Noise.dh(e, peerPub))
        let encS = try Noise.seal(key: key, counter: 0, clientSPub, ad: h); h = Noise.hash(h, encS)
        (c, key) = Noise.kdf2(c, try Noise.dh(clientS, peerPub))
        let encT = try Noise.seal(key: key, counter: 0, [UInt8](repeating: 7, count: 12), ad: h); h = Noise.hash(h, encT)
        var initMsg: [UInt8] = [1, 0, 0, 0]
        initMsg.appendLE(UInt32(0xABCD))
        initMsg += ePub + encS + encT
        initMsg += Noise.mac(key: Noise.hash(Noise.labelMAC1, peerPub), initMsg)
        initMsg += [UInt8](repeating: 0, count: 16)
        expect("initiation is 148 bytes", initMsg.count == 148)

        guard let resp = peer.handle(initMsg) else { expect("peer answered initiation", false); return }
        expect("response is 92 bytes", resp.count == 92 && resp[0] == 2)
        expect("response mac1", Noise.mac(key: Noise.hash(Noise.labelMAC1, clientSPub), Array(resp[0..<60])) == Array(resp[60..<76]))
        expect("response receiver index", resp.le32(at: 8) == 0xABCD)
        let peerIndex = resp.le32(at: 4)
        let eR = Array(resp[12..<44])
        c = Noise.kdf1(c, eR); h = Noise.hash(h, eR)
        c = Noise.kdf1(c, try Noise.dh(e, eR))
        c = Noise.kdf1(c, try Noise.dh(clientS, eR))
        let (c3, tau, k3) = Noise.kdf3(c, [UInt8](repeating: 0, count: 32)); c = c3
        h = Noise.hash(h, tau)
        let opened = try? Noise.open(key: k3, counter: 0, Array(resp[44..<60]), ad: h)
        expect("response empty payload authenticates", opened == [])
        let (sendKey, recvKey) = Noise.kdf2(c, [])

        // A TCP SYN 10.7.0.0:50000 -> 10.7.0.1:62078 (checksums don't matter for the mirror).
        var ip: [UInt8] = [0x45, 0, 0, 40, 0, 1, 0, 0, 64, 6, 0, 0, 10, 7, 0, 0, 10, 7, 0, 1]
        ip += [0xC3, 0x50, 0xF2, 0x7E] + [UInt8](repeating: 0, count: 16)
        var data: [UInt8] = [4, 0, 0, 0]
        data.appendLE(peerIndex)
        data.appendLE(UInt64(0))
        data += try Noise.seal(key: sendKey, counter: 0, ip, ad: [])
        guard let back = peer.handle(data) else { expect("peer mirrored a packet", false); return }
        expect("mirror goes to our index", back[0] == 4 && back.le32(at: 4) == 0xABCD)
        let plain = try Noise.open(key: recvKey, counter: back.le64(at: 8), Array(back[16...]), ad: [])
        expect("addresses swapped", Array(plain[12..<16]) == [10, 7, 0, 1] && Array(plain[16..<20]) == [10, 7, 0, 0])
        expect("rest of packet unchanged", Array(plain[20...]) == Array(ip[20...]))

        let stranger = PeerKeys.fresh()
        let strict = LoopbackPeer(staticKey: stranger.peerKey, allowedClient: stranger.clientPublic)
        expect("other peer rejects message for wrong key", strict.handle(initMsg) == nil)
    } catch {
        expect("round trip threw \(error)", false)
    }
}

let args = CommandLine.arguments
if args.count >= 2, args[1] == "selftest" {
    selftest()
    print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
    exit(failures == 0 ? 0 : 1)
} else if args.count >= 4, args[1] == "serve" {
    let keys = PeerKeys.fresh()
    let peer = LoopbackPeer(staticKey: keys.peerKey, allowedClient: keys.clientPublic)
    do { try peer.start() } catch { print("start failed: \(error.localizedDescription)"); exit(1) }
    try! keys.wireGuardConfig(port: peer.port).write(toFile: args[2], atomically: true, encoding: .utf8)
    print("serving on 127.0.0.1:\(peer.port)"); fflush(stdout)
    let secs = Int(args[3]) ?? 60
    for _ in 0..<secs {
        sleep(1)
        let s = peer.stats
        print("listening=\(s.listening) handshakes=\(s.handshakes) packets=\(s.packets)"); fflush(stdout)
    }
    peer.stop()
} else {
    print("usage: peer-test selftest | serve <conf> <seconds>")
    exit(2)
}
