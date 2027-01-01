import AppKit
import Network
import ReviveStream

/// HDMI is the picture source and the Ethernet or Thunderbolt cable to the iMac gets plugged in: switch to the
/// network picture (the way Picture ▸ Network does). Only a *new* wired sighting of the iMac counts: a cable that was
/// already there when HDMI was chosen (for the boot picker, say) doesn't bounce the picture back. Wi-Fi never switches
/// by itself: it adds lag, and the iMac is always on it.
///
/// The Bonjour sighting only starts a connection attempt; the connection itself still needs the iMac's password
/// proof, so an impostor advertising the same service name gets nothing but a refused attempt.
final class CableWatcher {
    static let shared = CableWatcher()

    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "AutoSwitchToNetwork") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "AutoSwitchToNetwork") }
    }

    private var browser: IMacBrowser?
    private var wired = false              // the iMac is advertising on a wired link right now
    /// The latest Bonjour sightings. seenWired / seenAny are worked out from them each time they are asked, against
    /// the iMac's name *now*: they used to be worked out only when the sightings changed, so after the iMac was renamed
    /// (TEST -> iMacTEST, 2026-12-18) the new name was learnt but never matched, and HDMI never went back to the
    /// network until the app was restarted.
    private var lastResults = Set<NWBrowser.Result>()
    var seenWired: Bool { lastResults.contains { r in isOurIMac(r) && r.interfaces.contains { $0.type != .wifi && $0.type != .loopback } } }
    var seenAny: Bool { lastResults.contains { isOurIMac($0) } }
    private var baselineDone = false
    private var pending: DispatchWorkItem?

    func start() {
        guard browser == nil else { return }
        let b = IMacBrowser(.display, using: .tcp)
        b.onResults = { [weak self] results in self?.update(results) }
        b.start(queue: .main)
        browser = b
        // what is there when the app starts is not "plugged in"
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in self?.baselineDone = true }
    }

    private func isOurIMac(_ r: NWBrowser.Result) -> Bool {
        guard case let .service(name, _, _, _) = r.endpoint else { return false }
        let known = UserDefaults.standard.string(forKey: "IMacName") ?? ""
        return known.isEmpty || name.caseInsensitiveCompare(known) == .orderedSame
    }

    private func update(_ results: Set<NWBrowser.Result>) {
        lastResults = results
        let now = seenWired
        let was = wired
        wired = now
        guard now, !was, baselineDone else { return }
        guard Self.enabled, !PictureSource.automatic, PictureSource.current == .hdmi, !started else { return }   // Automatic does this itself
        log("cable: the iMac appeared on a wired link while HDMI is the picture: switching to the network in 3 s")
        pending?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.wired, Self.enabled, PictureSource.current == .hdmi, !started else { return }
            say(L("The cable is plugged in. Switching to the network picture."))
            cue("Tink")
            switchToNetwork()
        }
        pending = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: w)   // the link must stay up
    }
}
