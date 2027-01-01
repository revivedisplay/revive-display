// Encryption between the Mac app and the iMac (docs/plan-encryption.md): TLS 1.3 with the iMac's own key.
//
// The iMac makes a P-256 key once (reviveos revive-tls-keys) and shows it in a self-signed certificate. This Mac does not
// check the certificate chain (there is none): it remembers the iMac's public key the first time it sees it, like SSH, and
// refuses an iMac whose key later is a different one. The key is named by the SHA-256 of its SubjectPublicKeyInfo.
// The Mac's own X25519 key (TypeAhead.swift, Pairing.swift) is not used here: X25519 cannot sign a certificate. The Mac
// proves itself as before (password, pairing proof) inside the encrypted connection.
//
// This file: the key name, the saved keys, and the TLS settings. The decisions (TLS or plain, refuse, notice) are in
// SecureLinks.swift.
import CryptoKit
import Foundation
import Network
import Security

public enum ReviveTLS {
    /// Application protocol name in the handshake. The iMac only serves clients that ask for it.
    public static let alpn = "revive/1"

    /// The encrypted twin of a plain port is the next one: picture 47811, input 47831, control 47841 (camera 47821 later).
    public static func tlsPort(plain: UInt16) -> UInt16 { plain + 1 }

    /// Bonjour type of the encrypted twin of a service ("_revivedisplay._tcp" has "_revivedisplays._tcp"). Only apps with
    /// encryption look for it: older apps and Windows never see it. (A Bonjour type may have 15 letters at most.)
    public static func secureBonjourType(plain type: String) -> String {
        type.replacingOccurrences(of: "._tcp", with: "s._tcp")
    }
    public static func isSecureBonjourType(_ type: String) -> Bool {
        type == "_revivedisplays._tcp" || type == "_revivecontrols._tcp"
    }
    /// Is this the encrypted twin of a service: a Bonjour service of an encrypted type, or one of the encrypted ports?
    public static func isEncryptedEndpoint(_ e: NWEndpoint) -> Bool {
        switch e {
        case .service(_, let type, _, _): return isSecureBonjourType(type)
        case .hostPort(_, let port): return [47811, 47821, 47831, 47841].contains(port.rawValue)
        default: return false
        }
    }

    // MARK: key names

    /// DER header of a P-256 SubjectPublicKeyInfo; the 65 byte uncompressed point follows it.
    private static let p256SPKIHeader: [UInt8] = [0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01,
                                                  0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00]

    /// SHA-256 of the SubjectPublicKeyInfo made from an uncompressed P-256 point (04 | X | Y), as 64 hex digits. This is what
    /// `openssl pkey -pubout -outform DER | openssl dgst -sha256` says on the iMac (file /etc/reviveos/tls/fingerprint).
    public static func fingerprint(p256Point point: Data) -> String? {
        guard point.count == 65, point.first == 0x04 else { return nil }
        return SHA256.hash(data: Data(p256SPKIHeader) + point).map { String(format: "%02x", $0) }.joined()
    }

    public static func fingerprint(certificate: SecCertificate) -> String? {
        guard let key = SecCertificateCopyKey(certificate),
              let raw = SecKeyCopyExternalRepresentation(key, nil) as Data? else { return nil }
        return fingerprint(p256Point: raw)
    }

    /// The key of the server the handshake just met.
    public static func fingerprint(trust: SecTrust) -> String? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else { return nil }
        return fingerprint(certificate: leaf)
    }

    /// What a person sees: the first 16 digits in groups of four, "e874 3371 308e c293" (as the pairing list shows keys).
    public static func shortFingerprint(_ full: String) -> String {
        let h = Array(full.prefix(16))
        return stride(from: 0, to: h.count, by: 4).map { String(h[$0..<min($0 + 4, h.count)]) }.joined(separator: " ")
    }
}

// MARK: - saved keys

/// One iMac whose key this Mac has seen.
public struct PinRecord: Codable, Equatable {
    public var key: String          // what names the iMac: "id:<16 hex digits>" from its Bonjour record
    public var name: String         // its name at the time (for the menu and the log)
    public var fingerprint: String  // 64 hex digits
    public var firstSeen: Date
}

/// Where the keys of known iMacs are kept. The app uses UserDefaults (DefaultsKeyStore), the offline test a file.
public protocol ReviveKeyStore: AnyObject {
    func pinned(forKey key: String) -> PinRecord?
    func hasFingerprint(_ fingerprint: String) -> Bool
    func pin(fingerprint: String, forKey key: String, name: String)
    func forget(key: String)
    func all() -> [PinRecord]
}

/// The keys in a dictionary that is loaded and saved by two closures (so the same logic serves a file and UserDefaults).
public class DictionaryKeyStore: ReviveKeyStore {
    private let lock = NSLock()
    private var records: [String: PinRecord]
    private let save: ([String: PinRecord]) -> Void

    init(load: () -> [String: PinRecord], save: @escaping ([String: PinRecord]) -> Void) {
        records = load(); self.save = save
    }
    public func pinned(forKey key: String) -> PinRecord? { lock.lock(); defer { lock.unlock() }; return records[key] }
    public func hasFingerprint(_ fingerprint: String) -> Bool {
        lock.lock(); defer { lock.unlock() }; return records.values.contains { $0.fingerprint == fingerprint }
    }
    public func pin(fingerprint: String, forKey key: String, name: String) {
        lock.lock(); defer { lock.unlock() }
        records[key] = PinRecord(key: key, name: name, fingerprint: fingerprint, firstSeen: records[key]?.firstSeen ?? Date())
        save(records)
    }
    public func forget(key: String) { lock.lock(); defer { lock.unlock() }; records[key] = nil; save(records) }
    public func all() -> [PinRecord] { lock.lock(); defer { lock.unlock() }; return records.values.sorted { $0.name < $1.name } }
}

public final class MemoryKeyStore: DictionaryKeyStore {
    public init() { super.init(load: { [:] }, save: { _ in }) }
}

/// A JSON file (the offline test; nothing in ~/Library).
public final class FileKeyStore: DictionaryKeyStore {
    public init(file: URL) {
        super.init(load: {
            guard let d = try? Data(contentsOf: file) else { return [:] }
            let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
            return (try? dec.decode([String: PinRecord].self, from: d)) ?? [:]
        }, save: { r in
            let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.sortedKeys, .prettyPrinted]
            if let d = try? enc.encode(r) { try? d.write(to: file, options: .atomic) }
        })
    }
}

/// UserDefaults (the app). Public keys only: nothing secret.
public final class DefaultsKeyStore: DictionaryKeyStore {
    public init(defaults: UserDefaults = .standard, name: String = "IMacTLSKeys") {
        super.init(load: {
            guard let d = defaults.data(forKey: name) else { return [:] }
            let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
            return (try? dec.decode([String: PinRecord].self, from: d)) ?? [:]
        }, save: { r in
            let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
            if let d = try? enc.encode(r) { defaults.set(d, forKey: name) }
        })
    }
}
