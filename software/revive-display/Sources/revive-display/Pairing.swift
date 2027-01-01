// Optional pairing (2026-12-24, docs/plan-pairing.md): the iMac keeps a list of trusted computers and, if its owner
// switches "only paired computers" on, talks only to those. The identity of this Mac is the X25519 key pair that
// TypeAhead.swift already keeps in the Keychain: one key per computer, no second key system.
//
// Proof (the iMac sends "pair <E>", E = a fresh X25519 public key, 32 bytes as hex):
//   answer  = "pairproof <M> <HMAC-SHA256(key: X25519(my private key, E), message: "revive-pair-v1" | E | M)>"
//   M       = this Mac's public key (32 bytes as hex). Nothing secret travels.
import CryptoKit
import Foundation

enum ReviveIdentity {
    /// This Mac's public key (hex), made on first use. The same key TypeAhead uses.
    static func publicKeyHex() -> String? { TypeAhead.publicKeyHex() }

    /// The answer to the iMac's challenge, or nil if this Mac has no key (preview, Keychain not available).
    static func proof(challengeHex: String) -> String? {
        guard let me = TypeAhead.privateKey(), let e = Data(hexString: challengeHex), e.count == 32,
              let ePub = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: e),
              let shared = try? me.sharedSecretFromKeyAgreement(with: ePub) else { return nil }
        let m = me.publicKey.rawRepresentation
        let key = shared.withUnsafeBytes { SymmetricKey(data: Data($0)) }
        let tag = HMAC<SHA256>.authenticationCode(for: Data("revive-pair-v1".utf8) + e + m, using: key)
        return "\(hex(m)) \(hex(Data(tag)))"
    }

    /// First 16 hex digits of SHA-256(public key), as the iMac shows it: "0148 9180 f5a7 5972".
    static func fingerprint(publicKeyHex: String) -> String? {
        guard let d = Data(hexString: publicKeyHex) else { return nil }
        return fingerprint(Data(SHA256.hash(data: d)).prefix(8))
    }
    static func fingerprintHex(publicKeyHex: String) -> String? {
        guard let d = Data(hexString: publicKeyHex) else { return nil }
        return hex(Data(SHA256.hash(data: d)).prefix(8))
    }
    private static func fingerprint(_ d: Data) -> String {
        let h = hex(d); return stride(from: 0, to: h.count, by: 4).map { i in
            String(h[h.index(h.startIndex, offsetBy: i)..<h.index(h.startIndex, offsetBy: min(i + 4, h.count))])
        }.joined(separator: " ")
    }
    private static func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

    /// What this Mac calls itself on the iMac's list.
    static var computerName: String { Host.current().localizedName ?? "Mac" }
}

/// The iMac's "pairs <yes|no> <this Mac's fingerprint|-> <fingerprint,hexname>…" line (tab separated).
struct PairedList {
    struct Computer { let fingerprint: String; let name: String }
    var onlyPaired = false
    var thisMac: String?              // fingerprint of this Mac as the iMac knows it (it proved its key on this connection)
    var computers: [Computer] = []

    init?(line: String) {
        let parts = line.split(separator: "\t", omittingEmptySubsequences: true).map(String.init)
        guard let head = parts.first, head.hasPrefix("pairs ") else { return nil }
        let h = head.split(separator: " ").map(String.init)
        guard h.count >= 3 else { return nil }
        onlyPaired = h[1] == "yes"
        thisMac = h[2] == "-" ? nil : h[2]
        for e in parts.dropFirst() {
            let c = e.split(separator: ",", maxSplits: 1).map(String.init)
            guard c.count == 2, let d = Data(hexString: c[1]), let n = String(data: d, encoding: .utf8) else { continue }
            computers.append(Computer(fingerprint: c[0], name: n))
        }
    }
}
