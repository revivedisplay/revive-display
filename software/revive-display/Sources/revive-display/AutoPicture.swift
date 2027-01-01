import AppKit
import ReviveStream

/// Picture ▸ Automatic: the app picks the best connection to the iMac by itself and moves between them as links come
/// and go. Best to worst: Thunderbolt, Ethernet cable (the network picture over a wired link, ranked by the picture's
/// own link choice), Wi-Fi (the network picture, while its delay stays under 120 ms), HDMI capture card (always
/// there, also before the Mac has booted: the boot picker, FileVault, Recovery).
///
///  - HDMI and the iMac shows up on a usable link (seen 6 s in a row): switch to the network picture.
///  - Network over Wi-Fi with a delay above 120 ms for 15 s: HDMI is better; Wi-Fi is left alone for 5 minutes.
///  - Network and the link is gone: HDMI (HDMIFallback in main.swift); back when the iMac is seen again.
///  - A connection that failed (no iMac answered): not tried again for 15 s (was 90 s: the way back from HDMI took
///    up to a minute and a half, 2026-12-18).
///
/// Opt out: Picture ▸ Automatic off. Choosing Network or HDMI by hand (menu, ⌘⌥F1 back to HDMI) switches it off too.
/// Only with an HDMI capture card plugged in: without one there is nothing to fall back to.
final class AutoPicture {
    static let shared = AutoPicture()
    private var timer: Timer?
    private var seenTicks = 0
    private var slowTicks = 0
    private var wifiBlockedUntil = Date.distantPast

    /// A connection that failed: the next try waits 15 s (saved: the app restarts into standby after a failure).
    func noteFailure() { UserDefaults.standard.set(Date().addingTimeInterval(15).timeIntervalSince1970, forKey: "AutoRetryAfter") }
    private var retryAfter: Date { Date(timeIntervalSince1970: UserDefaults.standard.double(forKey: "AutoRetryAfter")) }

    func start() {
        guard timer == nil else { return }
        CableWatcher.shared.start()                    // the Bonjour sightings of the iMac
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.tick() }
    }

    private func tick() {
        guard PictureSource.automatic || PictureSource.byFallback, HDMIOutput.display() != nil else { seenTicks = 0; slowTicks = 0; return }
        if !started {
            guard FirstSetup.done else { seenTicks = 0; return }   // first start: HDMI until everything is allowed
            let watcher = CableWatcher.shared
            let usable = watcher.seenWired || (Date() >= wifiBlockedUntil && watcher.seenAny)
            seenTicks = usable ? seenTicks + 1 : 0
            guard seenTicks >= 2, Date() >= retryAfter, Date() >= autoConnectPausedUntil else { return }
            seenTicks = 0
            log("automatic: the iMac is reachable (\(watcher.seenWired ? "wired" : "Wi-Fi")): switching to the network picture")
            say(L("The iMac is reachable. Switching to the network picture."))
            cue("Tink")
            switchToNetwork()
        } else {
            // Wi-Fi only and slow: HDMI is the better picture then
            guard menuBar.currentLinkKind == "Wi-Fi", let ms = menuBar.currentDelayMs else { slowTicks = 0; return }
            slowTicks = ms > 120 ? slowTicks + 1 : 0
            if slowTicks >= 5 {
                slowTicks = 0
                wifiBlockedUntil = Date().addingTimeInterval(300)
                log("automatic: Wi-Fi is slow (\(Int(ms)) ms): HDMI, Wi-Fi left alone for 5 minutes")
                say(L("The Wi-Fi picture is slow. Switching to HDMI."))
                cue("Pop")
                switchToHDMI()
            }
        }
    }
}
