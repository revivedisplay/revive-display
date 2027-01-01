// Type-ahead for the iMac's own lock screen (2026-12-17). While the Mac wakes, its password can already be typed on
// the iMac's keyboard (revive-lockscreen). The iMac keeps only the key presses, encrypted to this Mac's key: an X25519
// key pair whose private half never leaves this Mac's Keychain. When the Mac is awake and still locked, Revive
// Display fetches them, decrypts and plays them into the lock screen as if typed now: one unlock, not two.
//   payload = ephemeral public key (32) | tag (32) | ciphertext
//   keys    = HKDF-SHA256(X25519(eph, mac), salt: eph pub | mac pub, info "revive-typeahead") → 32 enc | 32 mac
//   cipher  = plaintext XOR HMAC-SHA256(enc, counter as 8 bytes big endian) blocks
//   tag     = HMAC-SHA256(mac, eph pub | ciphertext)
//   plaintext = "code value,code value,…" (Linux key codes; value 1 pressed, 0 released)
import CoreGraphics
import CryptoKit
import Foundation
import Security

enum TypeAhead {
    private static let service = Handover.isBridge ? "Revive Display type-ahead" : "Revive Display typed keys"

    /// This Mac's key (made once, kept in the login Keychain).
    static func privateKey() -> Curve25519.KeyAgreement.PrivateKey? {
        if previewMode { return nil }
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: "key", kSecReturnData as String: true]
        var out: AnyObject?
        if SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data,
           let k = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: d) { return k }
        let k = Curve25519.KeyAgreement.PrivateKey()
        let add: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                  kSecAttrAccount as String: "key", kSecValueData as String: k.rawRepresentation,
                                  kSecAttrLabel as String: "Revive Display: key for passwords typed on the iMac"]
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess ? k : nil
    }

    static func publicKeyHex() -> String? {
        privateKey()?.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()
    }

    /// The key presses typed on the iMac, or nil if the payload isn't for this Mac or was changed.
    static func open(_ payload: Data) -> [(UInt16, Int32)]? {
        guard payload.count > 64, let me = privateKey(),
              let eph = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: payload.prefix(32)),
              let shared = try? me.sharedSecretFromKeyAgreement(with: eph) else { return nil }
        let ephRaw = Data(payload.prefix(32)), tag = Data(payload[32..<64]), ct = Data(payload.dropFirst(64))
        let keys = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: ephRaw + me.publicKey.rawRepresentation,
                                                  sharedInfo: Data("revive-typeahead".utf8), outputByteCount: 64)
        let kb = keys.withUnsafeBytes { Data($0) }
        let enc = SymmetricKey(data: kb.prefix(32)), mac = SymmetricKey(data: kb.suffix(32))
        guard HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: ephRaw + ct, using: mac) else { return nil }
        var pt = Data(capacity: ct.count)
        var block = 0
        while pt.count < ct.count {
            var be = UInt64(block).bigEndian
            let ks = Data(HMAC<SHA256>.authenticationCode(for: Data(bytes: &be, count: 8), using: enc))
            for (i, b) in ks.enumerated() where pt.count < ct.count { pt.append(ct[ct.startIndex + block * 32 + i] ^ b) }
            block += 1
        }
        guard let text = String(data: pt, encoding: .utf8) else { return nil }
        return text.split(separator: ",").compactMap { e in
            let p = e.split(separator: " ")
            guard p.count == 2, let c = UInt16(p[0]), let v = Int32(p[1]) else { return nil }
            return (c, v)
        }
    }

    /// Is the Mac's screen locked right now (asked fresh, not from notifications)?
    static func screenIsLocked() -> Bool {
        guard let d = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (d["CGSSessionScreenIsLocked"] as? Bool) == true || (d["CGSSessionScreenIsLocked"] as? Int) == 1
    }
}
