import Foundation
import Network
// The camera part (software/revive-camera, its own Xcode target) compiles this file too, without ReviveStream: it only
// looks for the camera service, which has no encrypted twin. Everything about encryption is left out there.
#if canImport(ReviveStream)
import ReviveStream
#endif

/// Looks for iMacs with Revive Display by Bonjour. An iMac that hasn't had the 0.68 update yet still announces itself
/// under the service names of 0.67 and older: both are searched, so this app can show its picture there and update it
/// (docs/rename-migration.md). An iMac announcing both is listed twice: both lead to the same place. (Leaving out the old
/// one by its name hid another iMac that only had the same name, two unnamed ones for example.)
/// An iMac with encryption (0.73 and later) also announces the encrypted twins of the picture and settings services
/// (_revivedisplays._tcp, _revivecontrols._tcp; docs/plan-encryption.md). They come in the same results; choose() takes the
/// encrypted one of an iMac or the plain one, and an iMac that announces only the plain ones is an older iMac.
final class IMacBrowser {
    enum Service: String { case display, control, camera }
    private let new: NWBrowser, old: NWBrowser, secure: NWBrowser?
    private var newResults = Set<NWBrowser.Result>(), oldResults = Set<NWBrowser.Result>(), secureResults = Set<NWBrowser.Result>()
    var onResults: ((Set<NWBrowser.Result>) -> Void)?
    var onState: ((NWBrowser.State) -> Void)?

    init(_ s: Service, using p: @autoclosure () -> NWParameters = NWParameters()) {
        new = NWBrowser(for: .bonjourWithTXTRecord(type: "_revive\(s.rawValue)._tcp", domain: nil), using: p())
        old = NWBrowser(for: .bonjourWithTXTRecord(type: "_wolf\(s.rawValue)._tcp", domain: nil), using: p())
        #if canImport(ReviveStream)
        secure = s == .camera ? nil : NWBrowser(for: .bonjourWithTXTRecord(type: ReviveTLS.secureBonjourType(plain: "_revive\(s.rawValue)._tcp"), domain: nil), using: p())
        #else
        secure = nil
        #endif
    }

    func start(queue: DispatchQueue) {
        new.stateUpdateHandler = { [weak self] in self?.onState?($0) }
        new.browseResultsChangedHandler = { [weak self] r, _ in self?.newResults = r; self?.report() }
        old.browseResultsChangedHandler = { [weak self] r, _ in self?.oldResults = r; self?.report() }
        secure?.browseResultsChangedHandler = { [weak self] r, _ in self?.secureResults = r; self?.report() }
        new.start(queue: queue); old.start(queue: queue); secure?.start(queue: queue)
    }
    func cancel() { new.cancel(); old.cancel(); secure?.cancel() }

    static func name(_ r: NWBrowser.Result) -> String? {
        if case let .service(n, _, _, _) = r.endpoint { return n }
        return nil
    }
    private func report() {
        onResults?(newResults.union(oldResults).union(secureResults))
    }

    #if canImport(ReviveStream)
    // MARK: encryption

    /// Is this the encrypted twin of a service?
    static func isSecure(_ r: NWBrowser.Result) -> Bool {
        if case let .service(_, type, _, _) = r.endpoint { return ReviveTLS.isSecureBonjourType(type) }
        return false
    }
    /// The iMac's id from its Bonjour record (revive-announce; only the encrypted twin carries it).
    static func id(_ r: NWBrowser.Result) -> String? {
        if case let .bonjour(txt) = r.metadata, let v = txt["id"], !v.isEmpty { return v }
        return nil
    }
    /// What a search found, boiled down to what the connection needs: for each iMac name, whether it offers encryption at
    /// all and its id (taken from the encrypted twin even when the plain one is used).
    static func encryptionOffers(_ results: [NWBrowser.Result]) -> (offered: Set<String>, ids: [String: String]) {
        var offered = Set<String>(), ids: [String: String] = [:]
        for r in results where isSecure(r) {
            guard let n = name(r) else { continue }
            offered.insert(n)
            if let id = id(r) { ids[n] = id }
        }
        return (offered, ids)
    }
    /// One kind of result per iMac: the encrypted one when the policy says to use encryption for it (an iMac that was
    /// encrypted before always), the plain one otherwise (an older iMac, or one that did not answer encryption lately).
    static func choose(_ results: [NWBrowser.Result]) -> [NWBrowser.Result] {
        let (offered, ids) = encryptionOffers(results)
        var out: [NWBrowser.Result] = []
        for r in results {
            guard let n = name(r), offered.contains(n) else { out.append(r); continue }       // no encrypted twin: as before
            let useSecure = SecureLinks.shared.shouldUseTLS(id: ids[n], name: n)
            let hasPlain = results.contains { name($0) == n && !isSecure($0) }
            if isSecure(r) == useSecure || (!hasPlain && isSecure(r)) { out.append(r) }
        }
        return out
    }
    #endif
}
