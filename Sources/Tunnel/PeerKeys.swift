import Foundation
import CryptoKit

/// The two key pairs of the loopback tunnel: one for this app's peer, one for the
/// WireGuard app (its private key goes into the exported config). Created once and stored.
struct PeerKeys: Codable {
    var peerPrivate: Data
    var clientPrivate: Data

    static let tunnelAddress = "10.7.0.0/32"
    static let deviceAddress = "10.7.0.1/32"

    var peerKey: Curve25519.KeyAgreement.PrivateKey {
        // Stored bytes always come from CryptoKit, so this can't fail.
        try! Curve25519.KeyAgreement.PrivateKey(rawRepresentation: peerPrivate)
    }

    var clientPublic: [UInt8] {
        Array((try! Curve25519.KeyAgreement.PrivateKey(rawRepresentation: clientPrivate)).publicKey.rawRepresentation)
    }

    static func fresh() -> PeerKeys {
        PeerKeys(peerPrivate: Curve25519.KeyAgreement.PrivateKey().rawRepresentation,
                 clientPrivate: Curve25519.KeyAgreement.PrivateKey().rawRepresentation)
    }

    /// Loads keys from `url`, creating and saving them on first use.
    static func loadOrCreate(at url: URL) -> PeerKeys {
        if let d = try? Data(contentsOf: url), let k = try? JSONDecoder().decode(PeerKeys.self, from: d),
           k.peerPrivate.count == 32, k.clientPrivate.count == 32 {
            return k
        }
        let k = fresh()
        if let d = try? JSONEncoder().encode(k) {
            try? d.write(to: url, options: .atomic)
        }
        return k
    }

    /// A WireGuard config for the official WireGuard app. Only 10.7.0.1 is routed into the
    /// tunnel, so normal internet traffic is never touched.
    func wireGuardConfig(port: UInt16) -> String {
        let peerPublic = peerKey.publicKey.rawRepresentation.base64EncodedString()
        return """
        [Interface]
        PrivateKey = \(clientPrivate.base64EncodedString())
        Address = \(Self.tunnelAddress)

        [Peer]
        PublicKey = \(peerPublic)
        AllowedIPs = \(Self.deviceAddress)
        Endpoint = 127.0.0.1:\(port)

        """
    }
}
