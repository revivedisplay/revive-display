import AppKit
import IOKit
import Network
import ReviveStream

/// "Display only" (the iMac as this Mac's plain Thunderbolt screen): nothing on the Thunderbolt cable shows the iMac that
/// this Mac woke up or went to sleep. So this Mac says it: "revive-mac awake" / "revive-mac asleep" by UDP to the iMac's
/// port 47811. The iMac then brings the picture back the moment the Mac wakes, makes no tries while it sleeps, and shows
/// its lock screen only while the Mac really sleeps.
/// Told is only the iMac that is (or last was) this Mac's Thunderbolt screen (ThunderboltScreen), and only while that
/// iMac has display only switched on: it announces _revivewake._udp then (revive-tb-option).
/// Same messages (plus this Mac's Thunderbolt ids, ThunderboltID) and timing as the test helper "Revive Wake"
/// (software/revive-thunderbolt-display/mac-wake): a change
/// at once and 5 more times over 4 s (the network may not be up yet right at the wake), the state again every 30 s.
/// A key or the mouse used while it says asleep also means awake: with the iMac as the only screen, dark, no wake
/// notification came (2026-12-24). Nothing is sent when the Mac shuts down: the iMac takes the silence as "it starts".
final class MacAwake {
    static let shared = MacAwake()
    private var browser: NWBrowser?
    private var results = Set<NWBrowser.Result>()
    private var state = "awake", since = Date(), gen = 0
    private var conn: NWConnection?, connName = "", connMade = Date.distantPast
    private var told = ""
    private var ids = "", idsRead = Date.distantPast

    func start() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjour(type: "_revivewake._udp", domain: nil), using: NWParameters())
        b.browseResultsChangedHandler = { [weak self] r, _ in
            guard let self else { return }
            self.results = r; self.conn?.cancel(); self.conn = nil        // the iMac's address may have changed
            self.send()
        }
        b.start(queue: .main)
        browser = b
        let nc = NSWorkspace.shared.notificationCenter
        for (n, s) in [(NSWorkspace.screensDidWakeNotification, "awake"), (NSWorkspace.didWakeNotification, "awake"),
                       (NSWorkspace.screensDidSleepNotification, "asleep"), (NSWorkspace.willSleepNotification, "asleep")] {
            nc.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in self?.change(s, n.rawValue) }
        }
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.send() }
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            // only a key or mouse use AFTER "asleep" counts (the key press that started the sleep made it say awake at once)
            guard let self, self.state == "asleep", let i = Self.idleSeconds(), i < 3, i < Date().timeIntervalSince(self.since) - 1 else { return }
            self.change("awake", "key or mouse used")
        }
        change("awake", "start")
    }

    private func change(_ s: String, _ why: String) {
        if s != state { since = Date() }                       // a repeat (did wake after a wake) is sent again too
        state = s; gen += 1
        let g = gen
        if !target().isEmpty { log("display only: this Mac is \(s) (\(why))") }
        send()                                                 // at once: at "will sleep" there may be no next turn
        for d in [0.3, 0.8, 1.5, 2.5, 4.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in if g == self?.gen { self?.send() } }
        }
    }

    /// The iMac to tell: the one that is this Mac's Thunderbolt screen now, else the one that last was.
    private func target() -> String {
        let names = results.compactMap { IMacBrowser.name($0) }
        guard !names.isEmpty else { return "" }
        let t = ThunderboltScreen.onCable(among: names) ?? ThunderboltScreen.remembered
        return names.contains(t) ? t : ""
    }

    private func send() {
        let t = target()
        guard !t.isEmpty, let r = results.first(where: { IMacBrowser.name($0) == t }) else { return }
        if t != told { log("display only: telling \(t) when this Mac wakes and sleeps"); told = t }
        if conn == nil || connName != t || Date().timeIntervalSince(connMade) > 300 {      // a fresh look-up every 5 minutes
            conn?.cancel()
            let c = NWConnection(to: r.endpoint, using: .udp)
            c.stateUpdateHandler = { [weak self, weak c] s in
                if case .failed = s { DispatchQueue.main.async { if self?.conn === c { self?.conn = nil } } }
            }
            c.start(queue: .main)
            conn = c; connName = t; connMade = Date()
        }
        // with this Mac's Thunderbolt ids (hashed, shortened): the iMac takes the word only from the Mac on its cable
        // (2026-12-25: a Mac no longer on the cable kept telling the iMac it was awake or asleep)
        if ids.isEmpty || Date().timeIntervalSince(idsRead) > 300 { ids = ThunderboltID.short; idsRead = Date() }
        conn?.send(content: Data("revive-mac \(state) \(ids)\n".utf8), completion: .contentProcessed { _ in })
    }

    /// Seconds since the last key or mouse use.
    private static func idleSeconds() -> Double? {
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        defer { IOObjectRelease(svc) }
        guard svc != 0, let v = IORegistryEntryCreateCFProperty(svc, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber else { return nil }
        return v.doubleValue / 1e9
    }
}
