import Foundation
import CryptoKit

/// The cryptographic building blocks of the WireGuard protocol (whitepaper §5.4).
enum Noise {
    static let construction = Array("Noise_IKpsk2_25519_ChaChaPoly_BLAKE2s".utf8)
    static let identifier = Array("WireGuard v1 zx2c4 Jason@zx2c4.com".utf8)
    static let labelMAC1 = Array("mac1----".utf8)

    static func hash(_ parts: [UInt8]...) -> [UInt8] {
        var b = BLAKE2s()
        for p in parts { b.update(p) }
        return b.finalize()
    }

    /// Keyed BLAKE2s, 16-byte output.
    static func mac(key: [UInt8], _ data: [UInt8]) -> [UInt8] {
        var b = BLAKE2s(outLength: 16, key: key)
        b.update(data)
        return b.finalize()
    }

    /// HMAC-BLAKE2s (RFC 2104 with a 64-byte block).
    static func hmac(key: [UInt8], _ data: [UInt8]) -> [UInt8] {
        var k = key.count > 64 ? hash(key) : key
        k += [UInt8](repeating: 0, count: 64 - k.count)
        var inner = BLAKE2s()
        inner.update(k.map { $0 ^ 0x36 })
        inner.update(data)
        var outer = BLAKE2s()
        outer.update(k.map { $0 ^ 0x5C })
        outer.update(inner.finalize())
        return outer.finalize()
    }

    static func kdf1(_ key: [UInt8], _ input: [UInt8]) -> [UInt8] {
        let t0 = hmac(key: key, input)
        return hmac(key: t0, [0x01])
    }

    static func kdf2(_ key: [UInt8], _ input: [UInt8]) -> ([UInt8], [UInt8]) {
        let t0 = hmac(key: key, input)
        let t1 = hmac(key: t0, [0x01])
        let t2 = hmac(key: t0, t1 + [0x02])
        return (t1, t2)
    }

    static func kdf3(_ key: [UInt8], _ input: [UInt8]) -> ([UInt8], [UInt8], [UInt8]) {
        let t0 = hmac(key: key, input)
        let t1 = hmac(key: t0, [0x01])
        let t2 = hmac(key: t0, t1 + [0x02])
        let t3 = hmac(key: t0, t2 + [0x03])
        return (t1, t2, t3)
    }

    private static func nonce(_ counter: UInt64) throws -> ChaChaPoly.Nonce {
        var n = [UInt8](repeating: 0, count: 4)
        withUnsafeBytes(of: counter.littleEndian) { n += $0 }
        return try ChaChaPoly.Nonce(data: n)
    }

    static func seal(key: [UInt8], counter: UInt64, _ plain: [UInt8], ad: [UInt8]) throws -> [UInt8] {
        let box = try ChaChaPoly.seal(plain, using: SymmetricKey(data: key), nonce: nonce(counter), authenticating: ad)
        return Array(box.ciphertext) + Array(box.tag)
    }

    static func open(key: [UInt8], counter: UInt64, _ sealed: [UInt8], ad: [UInt8]) throws -> [UInt8] {
        guard sealed.count >= 16 else { throw CryptoKitError.incorrectParameterSize }
        let box = try ChaChaPoly.SealedBox(nonce: nonce(counter),
                                           ciphertext: sealed.dropLast(16),
                                           tag: sealed.suffix(16))
        return Array(try ChaChaPoly.open(box, using: SymmetricKey(data: key), authenticating: ad))
    }

    static func dh(_ priv: Curve25519.KeyAgreement.PrivateKey, _ pub: [UInt8]) throws -> [UInt8] {
        let p = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: pub)
        return try priv.sharedSecretFromKeyAgreement(with: p).withUnsafeBytes { Array($0) }
    }
}

extension Array where Element == UInt8 {
    func le32(at i: Int) -> UInt32 {
        UInt32(self[i]) | UInt32(self[i + 1]) << 8 | UInt32(self[i + 2]) << 16 | UInt32(self[i + 3]) << 24
    }
    func le64(at i: Int) -> UInt64 {
        UInt64(le32(at: i)) | UInt64(le32(at: i + 4)) << 32
    }
    mutating func appendLE<T: FixedWidthInteger>(_ v: T) {
        Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) }
    }
}
