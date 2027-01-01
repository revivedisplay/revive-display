import AppKit
import Network
import ReviveStream

/// A start that found no iMac keeps trying for 5 minutes (Mike, 2026-12-24: the app opened at login, reached nothing in
/// its first 35 s, went to standby and stayed there, while a connection worked 10 s later). In standby, every 10 s: does
/// an iMac's settings port answer (Bonjour _revivecontrol._tcp, plain TCP)? Only then it connects, like Connect Now, so
/// no extra screen comes and goes while no iMac is there. The settings port and not the picture port: a connection to
/// the picture port takes over the iMac's screen.
/// "Stop Revive Display" in the menu ends the trying. New 5 minutes start at the earliest 10 minutes after the last
/// ones ended, so an iMac that is switched off doesn't keep this going for ever.
final class ConnectRetry {
    static let shared = ConnectRetry()
    private static let key = "ConnectRetryUntil"
    static var until: Date {
        get { UserDefaults.standard.object(forKey: key) as? Date ?? .distantPast }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
    /// Set by the start that gave up, so the stop that follows keeps the 5 minutes (a stop from the menu ends them).
    static var gaveUp = false
    static func noteGaveUp() {
        gaveUp = true
        if Date() > until.addingTimeInterval(600) { until = Date().addingTimeInterval(300) }
    }
    static func cancel() { if until > Date() { until = .distantPast } }

    private var browser: IMacBrowser?
    private var results = Set<NWBrowser.Result>()
    private var timer: Timer?
    private var probing = false
    private let q = DispatchQueue(label: "revive.display.retry")

    /// "Connect at Login" (Settings; off by default): opened at login, the app looks for its iMac for 5 minutes and
    /// connects when it answers. "Its iMac" is the one that is this Mac's Thunderbolt screen (display only), else the one
    /// the picture was on last; another iMac that happens to answer is not taken. With neither known, any iMac counts.
    func startAtLogin() {
        Self.until = Date().addingTimeInterval(300)
        atLogin = true
        startIfWanted()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.tick() }   // the first look after 3 s, not 10
    }
    private var atLogin = false

    /// Called when the app comes up in standby.
    func startIfWanted() {
        guard timer == nil, Date() < Self.until else { return }
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        log(atLogin ? "opened at login with Connect at Login on: looking for the iMac until \(f.string(from: Self.until))"
                    : "standby after a start that found no iMac: trying again by itself until \(f.string(from: Self.until))")
        let b = IMacBrowser(.control, using: .tcp)
        b.onResults = { [weak self] r in self?.results = r }
        b.start(queue: .main)
        browser = b
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in self?.tick() }
    }

    private func stop() { timer?.invalidate(); timer = nil; browser?.cancel(); browser = nil }

    private func tick() {
        guard timer != nil else { return }
        guard !started else { stop(); return }
        guard Date() < Self.until else {
            log("no iMac answered in 5 minutes: staying in standby (⌘⌥F1 or Connect Now connects)")
            stop(); return
        }
        guard PictureSource.current != .hdmi, Date() >= autoConnectPausedUntil, !probing, !results.isEmpty else { return }
        guard CGDisplayIsAsleep(CGMainDisplayID()) == 0 else { return }   // the Mac's screens are asleep: macOS adds no display then
        var wanted = Array(results)
        if atLogin {
            let names = wanted.compactMap { IMacBrowser.name($0) }
            let onCable = ThunderboltScreen.onCable(among: names)
            if onCable == nil, !ThunderboltScreen.attached().isEmpty { return }   // the iMac on the Thunderbolt cable has not answered yet
            let mine = onCable ?? UserDefaults.standard.string(forKey: "LastPictureIMac") ?? ""
            if !mine.isEmpty {
                wanted = wanted.filter { IMacBrowser.name($0)?.caseInsensitiveCompare(mine) == .orderedSame }
                guard !wanted.isEmpty else { return }           // its iMac has not answered yet
            }
        }
        probing = true
        let endpoints = wanted.map { $0.endpoint }
        q.async { [weak self] in
            let ok = endpoints.contains { Self.answers($0) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.probing = false
                guard ok, !started, self.timer != nil, Date() < Self.until else { return }
                log("an iMac answers now: connecting (like Connect Now)")
                self.stop()
                startReviveDisplay()
            }
        }
    }

    /// A plain TCP connection to the iMac's settings port comes up within `timeout` (nothing is sent).
    private static func answers(_ e: NWEndpoint, timeout: Double = 3) -> Bool {
        let c = NWConnection(to: e, using: .tcp)
        let sem = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var ok = false
        c.stateUpdateHandler = { s in
            switch s {
            case .ready: lock.lock(); ok = true; lock.unlock(); sem.signal()
            case .failed, .waiting: sem.signal()
            default: break
            }
        }
        c.start(queue: .global())
        _ = sem.wait(timeout: .now() + timeout)
        c.cancel()
        lock.lock(); defer { lock.unlock() }
        return ok
    }
}
