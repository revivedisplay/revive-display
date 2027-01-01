// The decisions about encryption (docs/plan-encryption.md), kept apart from the screens and the sockets so the offline test
// can drive them: does this connection use TLS or plain, is the iMac's key the one we know, what does the user get told.
//
// The rules (Mike, 2026-12-24):
//   - Old and new copies connect in both directions. A new app with an old iMac connects plain and says so. There is no
//     deadline and nothing is ever blocked for being old.
//   - First meeting of a Mac and an iMac: no code and no question. The key is remembered (like an AirPlay TV, like SSH).
//   - A key that CHANGES later is refused with a plain message. The owner can accept the new key.
//   - Once this Mac has talked encrypted to an iMac it does not go back to plain for that iMac (nobody can switch the
//     encryption off by blocking the encrypted port). The owner can make this Mac forget the iMac's key.
//   - An iMac that offers encryption but does not answer it, and was never encrypted before: after two tries the Mac
//     connects plain for 90 seconds, says so, and tries encryption again afterwards.
import Foundation
import Network

public final class SecureLinks {
    /// The app sets its own (saved keys, its UserDefaults) at launch; before that the keys live in memory.
    public static var shared = SecureLinks(store: MemoryKeyStore())

    public enum Notice: Equatable {
        /// TLS 1.3 is in use. The short fingerprint of the iMac's key, "e874 3371 308e c293".
        case encrypted(fingerprint: String)
        /// The iMac has no encryption yet (an older system). Plain, as before.
        case plainOldIMac
        /// The iMac offers encryption but did not answer it. Plain for now. It was never encrypted before.
        case plainNotAnswering
        /// This Mac talked encrypted to this iMac before and does not connect plain. Nothing is connected.
        case blockedNotEncrypted
        /// The iMac's key is not the one saved. Nothing is connected until the owner accepts the new key.
        case keyChanged(oldFingerprint: String, newFingerprint: String)
    }

    /// How one connection attempt is made. Made by plan...(), handed to parameters(for:), reported with opened/failed.
    public struct Plan {
        /// What names the iMac in the saved keys: "id:<16 hex digits>" from its Bonjour record. nil: not known.
        public let key: String?
        public let name: String
        public let useTLS: Bool
        public let plainPort: UInt16
        /// For a plain plan, what to tell the user.
        public let reason: Notice?
        let ticket: Int
        public var port: UInt16 { useTLS ? ReviveTLS.tlsPort(plain: plainPort) : plainPort }
    }

    public static let failuresBeforeFallback = 2
    public static let fallbackSeconds: TimeInterval = 90

    public var store: ReviveKeyStore
    /// The time (the test moves it).
    public var now: () -> Date = { Date() }
    /// A notice for the user, called when it changes (on whatever thread the connection reported from).
    public var onNotice: ((_ name: String, _ notice: Notice) -> Void)?
    /// The latest notice and the iMac it is about.
    public private(set) var current: (name: String, notice: Notice)?

    private let lock = NSLock()
    private struct Known { var key: String?; var name: String; var advertised: Bool }
    private var known: [String: Known] = [:]                 // by the iMac's address, noted by the picture's connection
    private var failures: [String: Int] = [:]                // TLS tries that failed in a row, by slot
    private var fallbackUntil: [String: Date] = [:]
    private var seen: [Int: (fingerprint: String, first: Bool)] = [:]   // what the handshake of a try showed
    private var refusedTries = Set<Int>()
    private var refusedKeys: [String: (old: String, new: String, name: String)] = [:]
    private var ticketCounter = 0
    private var reported: [Int] = []                          // attempts already reported (opened or failed): once each
    private let verifyQueue = DispatchQueue(label: "revive.display.tls.verify")

    public init(store: ReviveKeyStore) { self.store = store }

    public static func pinKey(id: String?) -> String? { id.flatMap { $0.isEmpty ? nil : "id:" + $0 } }

    // MARK: before a connection

    /// The picture's connection learned who the iMac at this address is (from its Bonjour record). The keyboard, the mouse
    /// and the settings connect by address and ask here.
    public func noteIMac(address: String, name: String, id: String?, advertised: Bool) {
        lock.lock(); defer { lock.unlock() }
        known[address] = Known(key: Self.pinKey(id: id), name: name, advertised: advertised)
    }

    /// Should a search that found both the plain and the encrypted twin of this iMac take the encrypted one?
    public func shouldUseTLS(id: String?, name: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return decide(key: Self.pinKey(id: id), name: name, advertised: true).useTLS
    }

    /// A connection found by Bonjour (the picture, the settings before an address is known). `secureEndpoint` is whether it
    /// is the encrypted twin; `secureOffered` whether the iMac announced one at all.
    public func planBonjour(name: String, id: String?, secureEndpoint: Bool, secureOffered: Bool, plainPort: UInt16) -> Plan {
        lock.lock(); defer { lock.unlock() }
        let reason: Notice? = secureEndpoint ? nil : (secureOffered ? .plainNotAnswering : .plainOldIMac)
        return makePlan(key: Self.pinKey(id: id), name: name, useTLS: secureEndpoint, plainPort: plainPort, reason: reason)
    }

    /// A connection by address (keyboard and mouse, settings, a host given on the command line). `fallbackKey` names the
    /// iMac when the picture has not noted it (tests, --host).
    public func planHost(_ address: String, plainPort: UInt16, fallbackName: String? = nil, fallbackKey: String? = nil) -> Plan {
        lock.lock(); defer { lock.unlock() }
        let k = known[address]
        let name = k?.name ?? fallbackName ?? address
        let key = k?.key ?? fallbackKey
        let d = decide(key: key, name: name, advertised: k?.advertised)
        return makePlan(key: key, name: name, useTLS: d.useTLS, plainPort: plainPort, reason: d.reason)
    }

    private func slot(_ key: String?, _ name: String) -> String { key ?? "name:" + name }

    /// TLS or plain? (lock held)
    private func decide(key: String?, name: String, advertised: Bool?) -> (useTLS: Bool, reason: Notice?) {
        if let key, store.pinned(forKey: key) != nil { return (true, nil) }               // encrypted before: never plain again
        if advertised == false { return (false, .plainOldIMac) }                           // an older iMac: plain, as before
        if let until = fallbackUntil[slot(key, name)], until > now() { return (false, .plainNotAnswering) }
        return (true, nil)                                                                 // offered, or not known yet: ask for it
    }

    private func makePlan(key: String?, name: String, useTLS: Bool, plainPort: UInt16, reason: Notice?) -> Plan {
        ticketCounter += 1
        return Plan(key: key, name: name, useTLS: useTLS, plainPort: plainPort, reason: reason, ticket: ticketCounter)
    }

    // MARK: the connection

    /// The TCP and TLS settings for a plan. A plain plan is the plain TCP of before; an encrypted one is TLS 1.3 only,
    /// with the Revive Display application name, and the key check below instead of a certificate chain.
    public func parameters(for plan: Plan, tcp: NWProtocolTCP.Options) -> NWParameters {
        guard plan.useTLS else { return NWParameters(tls: nil, tcp: tcp) }
        let tls = NWProtocolTLS.Options()
        let o = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(o, .TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(o, .TLSv13)
        sec_protocol_options_add_tls_application_protocol(o, ReviveTLS.alpn)
        sec_protocol_options_set_verify_block(o, { [weak self] _, trust, complete in
            let t = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let self, let fp = ReviveTLS.fingerprint(trust: t) else { complete(false); return }
            complete(self.verify(plan: plan, fingerprint: fp))
        }, verifyQueue)
        return NWParameters(tls: tls, tcp: tcp)
    }

    /// A connection made to an endpoint that was chosen somewhere else (the update's own connection to the iMac's control
    /// port): encrypted exactly when that endpoint is the encrypted one, with the same key check. Nothing is reported.
    public func parameters(forEndpoint e: NWEndpoint, name: String, tcp: NWProtocolTCP.Options) -> NWParameters {
        guard ReviveTLS.isEncryptedEndpoint(e) else { return NWParameters(tls: nil, tcp: tcp) }
        lock.lock()
        let key = known.values.first { $0.name == name && $0.key != nil }?.key
            ?? store.all().first { $0.name == name }?.key
        let plan = makePlan(key: key, name: name, useTLS: true, plainPort: 47840, reason: nil)
        lock.unlock()
        return parameters(for: plan, tcp: tcp)
    }

    /// The handshake showed the iMac's key. True = go on. (Also used directly by the test.)
    public func verify(plan: Plan, fingerprint fp: String) -> Bool {
        lock.lock()
        var notice: Notice?
        let ok: Bool
        if let key = plan.key, let pinned = store.pinned(forKey: key) {
            if pinned.fingerprint == fp {
                seen[plan.ticket] = (fp, false); ok = true
            } else {
                refusedTries.insert(plan.ticket)
                refusedKeys[key] = (pinned.fingerprint, fp, plan.name)
                notice = .keyChanged(oldFingerprint: ReviveTLS.shortFingerprint(pinned.fingerprint), newFingerprint: ReviveTLS.shortFingerprint(fp))
                ok = false
            }
        } else {
            // the first meeting (or an iMac whose key is known under another name): no code, no question
            seen[plan.ticket] = (fp, true); ok = true
        }
        lock.unlock()
        if let notice { notify(plan.name, notice) }
        return ok
    }

    /// An attempt is reported once, whatever the state handler says (it can say .waiting, then time out, then fail). (lock held)
    private func firstReport(_ plan: Plan) -> Bool {
        if reported.contains(plan.ticket) { return false }
        reported.append(plan.ticket)
        if reported.count > 64 { reported.removeFirst(reported.count - 64) }
        if seen.count > 64 { seen = seen.filter { $0.key > plan.ticket - 64 } }
        return true
    }

    /// The connection is up (call it from .ready).
    public func opened(_ plan: Plan) {
        lock.lock()
        guard firstReport(plan) else { lock.unlock(); return }
        var notice: Notice
        if plan.useTLS {
            failures[slot(plan.key, plan.name)] = 0
            let s = seen.removeValue(forKey: plan.ticket)
            if let key = plan.key, let s { store.pin(fingerprint: s.fingerprint, forKey: key, name: plan.name) }
            notice = .encrypted(fingerprint: ReviveTLS.shortFingerprint(s?.fingerprint ?? ""))
        } else {
            notice = plan.reason ?? .plainOldIMac
        }
        lock.unlock()
        notify(plan.name, notice)
    }

    /// The connection did not come up, or hung (call it from .failed, .waiting and the timeout). Not for a refused key:
    /// that is told by verify, and counted here as nothing.
    public func failed(_ plan: Plan) {
        guard plan.useTLS else { return }
        lock.lock()
        guard firstReport(plan) else { lock.unlock(); return }
        seen[plan.ticket] = nil
        if refusedTries.remove(plan.ticket) != nil { lock.unlock(); return }
        let s = slot(plan.key, plan.name)
        let n = (failures[s] ?? 0) + 1
        failures[s] = n
        var notice: Notice?
        if let key = plan.key, store.pinned(forKey: key) != nil {
            if n >= Self.failuresBeforeFallback { notice = .blockedNotEncrypted }
        } else if n >= Self.failuresBeforeFallback {
            fallbackUntil[s] = now().addingTimeInterval(Self.fallbackSeconds)
            failures[s] = 0
        }
        lock.unlock()
        if let notice { notify(plan.name, notice) }
    }

    // MARK: the owner's choices

    /// "Trust the New Key": the key the iMac showed last time is saved in place of the old one.
    @discardableResult
    public func acceptNewKey(forKey key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let r = refusedKeys.removeValue(forKey: key) else { return false }
        store.pin(fingerprint: r.new, forKey: key, name: r.name)
        failures[key] = 0
        return true
    }

    /// The same, for the iMac with this name (the menu knows the name, not the key).
    @discardableResult
    public func acceptNewKey(forName name: String) -> Bool {
        lock.lock(); let key = refusedKeys.first { $0.value.name == name }?.key; lock.unlock()
        return key.map { acceptNewKey(forKey: $0) } ?? false
    }

    /// "Forget the saved key": every key saved for an iMac of this name goes; the next connection is a first meeting again.
    public func forgetKeys(named name: String) {
        for r in store.all() where r.name == name { forget(key: r.key) }
    }

    /// "Forget this iMac's key": the next connection is a first meeting again (and may be plain with an old iMac).
    public func forget(key: String) {
        lock.lock(); defer { lock.unlock() }
        store.forget(key: key); refusedKeys[key] = nil; failures[key] = nil; fallbackUntil[key] = nil
    }

    /// The key the iMac showed when it was refused (for the question "Trust the new key?").
    public func refusedKey(forKey key: String) -> (old: String, new: String, name: String)? {
        lock.lock(); defer { lock.unlock() }
        return refusedKeys[key]
    }

    private func notify(_ name: String, _ notice: Notice) {
        lock.lock()
        let changed = current == nil || current!.name != name || current!.notice != notice
        current = (name, notice)
        lock.unlock()
        if changed { onNotice?(name, notice) }
    }
}
