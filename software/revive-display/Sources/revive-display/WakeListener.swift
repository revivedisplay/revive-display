import AppKit
import IOKit.pwr_mgt
import Network
import ReviveStream

/// A key pressed on the iMac's keyboard (its lock screen or a sleeping screen) also asks a Mac in standby to connect
/// (Mike, 2026-12-18): revive-wake-mac sends "revive-wake <iMac name>" to UDP 47850 on every network, next to the
/// Wake-on-LAN packet. Only the iMac this Mac uses (its name) counts, and only while nothing is connected and the
/// picture isn't HDMI; then it is the same as Connect Now. At most once per 15 s.
final class WakeListener {
    static let shared = WakeListener()
    private var listener: NWListener?
    private var lastStart = Date.distantPast

    func start() {
        guard listener == nil, let port = NWEndpoint.Port(rawValue: 47850) else { return }
        let params = NWParameters.udp
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params, on: port) else { log("wake listener: UDP 47850 not available"); return }
        l.newConnectionHandler = { [weak self] c in
            c.start(queue: .main)
            c.receiveMessage { data, _, _, _ in
                defer { c.cancel() }
                // "revive-eject <iMac name>": the iMac is about to shut down (power button): eject its drives now
                if let data, let text = String(data: data, encoding: .utf8), text.hasPrefix("revive-eject ") {
                    let name = String(text.dropFirst("revive-eject ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    let known = UserDefaults.standard.string(forKey: "IMacName") ?? ""
                    if !known.isEmpty, name.caseInsensitiveCompare(known) == .orderedSame {
                        log("\(name) is shutting down: ejecting its drives")
                        DispatchQueue.global().async { disks.closeBeforeIMacGoesAway() }
                    }
                    return
                }
                guard let data, let text = String(data: data, encoding: .utf8), text.hasPrefix("revive-wake ") else { return }
                let parts = text.dropFirst("revive-wake ".count).split(separator: " ", maxSplits: 1).map(String.init)
                self?.heard(parts.first ?? "", lastMac: parts.count > 1 ? parts[1] : "")
            }
        }
        // macOS can stop a listener (network changes, sleep): log it and start a new one, or the iMac's "eject the
        // drives" before a shutdown goes unheard (2026-12-18)
        l.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed(let e), .waiting(let e):
                log("wake listener: \(e): starting it again")
                l.cancel()
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self?.listener = nil; self?.start() }
            default: break
            }
        }
        l.start(queue: .main)
        listener = l
    }

    private func heard(_ name: String, lastMac: String) {
        let known = UserDefaults.standard.string(forKey: "IMacName") ?? ""
        // every reason for doing nothing is written down: a key on the iMac that "does nothing" must be findable in the log
        guard !known.isEmpty, name.caseInsensitiveCompare(known) == .orderedSame else {
            log("a key on \(name) asks for a Mac, but this Mac uses \(known.isEmpty ? "no iMac yet" : known): ignored"); return
        }
        // only the Mac that used this iMac last (its network cards come with the message): another Mac that also
        // knows the iMac stays out of it (both connected and fought over the screen, 2026-12-18)
        if !lastMac.isEmpty {
            let mine = Set(MenuBar.networkCards().compactMap { MenuBar.hardwareAddress($0)?.lowercased() })
            let theirs = Set(lastMac.lowercased().split(separator: ",").map(String.init))
            guard !mine.isDisjoint(with: theirs) else { log("\(name): a key on the iMac, but another Mac used it last: staying in standby"); return }
        }
        guard !started else { return }                      // connected or connecting already
        guard PictureSource.current != .hdmi else { log("\(name): a key on the iMac, but the picture is set to HDMI: staying"); return }
        guard Date() >= autoConnectPausedUntil else { log("\(name): a key on the iMac, but connecting by itself is paused (a password was cancelled): staying"); return }
        guard Date().timeIntervalSince(lastStart) > 15 else { return }
        lastStart = Date()
        // The Mac's screens asleep (it locked and went dark): macOS adds no display then. Wake them first, like a key on
        // the Mac itself would, then connect (2026-12-24 23:02: the display was refused and the app ended).
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 {
            var activity: IOPMAssertionID = 0
            let r = IOPMAssertionDeclareUserActivity("Revive Display: a key on the iMac" as CFString, kIOPMUserActiveLocal, &activity)
            log("\(name): a key on the iMac asks for this Mac, its screens are asleep: waking them (\(r == kIOReturnSuccess ? "ok" : "refused")), then connecting")
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if !started { startReviveDisplay() } }
            return
        }
        log("\(name): a key on the iMac asks for this Mac: connecting (like Connect Now)")
        startReviveDisplay()
    }
}
