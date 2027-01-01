import AppKit
import CoreGraphics
import ReviveStream

/// Remembered for each iMac (by its name), so a reconnect or a restart puts things back as they were (Mike, 2026-12-25:
/// "My MacBook Air should be the main screen on this one, the iMac the second", and "I use the Air's microphone"):
///   - the layout: the iMac as the main screen, as the second screen (and where it sits), or everything mirrored onto it
///   - the sound: whether the speakers and the microphone were the iMac's or the Mac's own, each by itself
/// A change counts only while this iMac is connected and after the remembered state has been put back (`applied`), so what
/// macOS does while the iMac's screen comes and goes is never taken for the user's choice. Sound: only changes the app did
/// not make itself count (SoundOutput.ownChange), so ⌘F1's own switching to the iMac and back is not remembered as a wish.
/// Nothing remembered for an iMac: everything as before this file.
enum LayoutMemory {
    enum Layout: String { case main, second, mirrored }
    private static let key = "IMacLayouts"                 // [iMac name: ["layout": …, "x": …, "y": …, "out": …, "mic": …]]
    private(set) static var imac = ""                      // the connected iMac ("" = none)
    private(set) static var applied = false
    private static var layoutWork: DispatchWorkItem?
    private static var soundWork: DispatchWorkItem?

    private static func all() -> [String: [String: Any]] {
        UserDefaults.standard.dictionary(forKey: key) as? [String: [String: Any]] ?? [:]
    }
    static func remembered(_ name: String) -> [String: Any] { all()[name] ?? [:] }
    private static func store(_ name: String, _ change: [String: Any]) {
        var a = all(); var m = a[name] ?? [:]
        for (k, v) in change { m[k] = v }
        a[name] = m
        UserDefaults.standard.set(a, forKey: key)
    }

    private static func online() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16); var n: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &n)
        return Array(ids.prefix(Int(n)))
    }
    /// The layout as macOS has it now. nil: the iMac's screen isn't there, or the Mac has no other screen in use (lid closed,
    /// Mac mini): then there is nothing to choose and nothing to remember.
    static func current() -> (Layout, CGPoint)? {
        guard virtualDisplay != nil else { return nil }
        let ids = online()
        guard ids.contains(displayID) else { return nil }
        let others = ids.filter { $0 != displayID && $0 != HDMIOutput.display() }
        guard !others.isEmpty else { return nil }
        if CGDisplayMirrorsDisplay(displayID) != kCGNullDirectDisplay || others.contains(where: { CGDisplayMirrorsDisplay($0) == displayID }) {
            return (.mirrored, .zero)
        }
        guard others.contains(where: { CGDisplayIsActive($0) != 0 }) else { return nil }
        if CGMainDisplayID() == displayID { return (.main, .zero) }
        return (.second, CGDisplayBounds(displayID).origin)
    }

    /// The picture's link to this iMac is up. `byKey`: ⌘⌥F1 / ⌘⌥F2 / ⌘F1 asked for a layout just now, that one wins (and is
    /// remembered). Otherwise the remembered layout is put back, then the remembered sound.
    static func connected(_ name: String, byKey: Bool) {
        imac = name; applied = false
        layoutWork?.cancel(); soundWork?.cancel()
        let m = remembered(name)
        let layout = Layout(rawValue: m["layout"] as? String ?? "")
        if !byKey, let layout {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                guard started, sender.isConnected, imac == name else { return }
                log("layout: \(name) was \(describe(layout, m)) last time: putting that back")
                switch layout {
                case .second: asSecondDisplay = true; makeSecondDisplay()
                case .mirrored: forceOntoIMac(onlyOn: true)
                case .main: makeIMacMain()
                }
            }
            if layout == .second, let x = m["x"] as? Int, let y = m["y"] as? Int {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) {
                    guard started, sender.isConnected, imac == name, let (now, at) = current(), now == .second,
                          Int(at.x) != x || Int(at.y) != y else { return }
                    var cfg: CGDisplayConfigRef?
                    CGBeginDisplayConfiguration(&cfg)
                    CGConfigureDisplayOrigin(cfg, displayID, Int32(x), Int32(y))
                    let ok = CGCompleteDisplayConfiguration(cfg, .forSession) == .success
                    log("layout: the iMac's screen \(ok ? "is back at" : "couldn't be moved to") \(x),\(y)")
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            guard started, sender.isConnected, imac == name else { return }
            SoundOutput.applyRemembered(out: m["out"] as? String, mic: m["mic"] as? String)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                guard started, sender.isConnected, imac == name else { return }
                applied = true
                layoutChanged()          // a layout chosen by key (or the first one ever) is remembered from here
            }
        }
    }
    static func disconnected() { applied = false; layoutWork?.cancel(); soundWork?.cancel() }

    private static func describe(_ l: Layout, _ m: [String: Any]) -> String {
        switch l {
        case .main: return "the main screen"
        case .mirrored: return "mirrored"
        case .second: return "the second screen" + ((m["x"] as? Int).map { " at \($0),\(m["y"] as? Int ?? 0)" } ?? "")
        }
    }

    /// The iMac's screen becomes the main one (the one at 0,0); the others keep their places beside it.
    private static func makeIMacMain() {
        guard let (now, _) = current(), now == .second else { return }
        let o = CGDisplayBounds(displayID).origin
        var cfg: CGDisplayConfigRef?
        CGBeginDisplayConfiguration(&cfg)
        for d in online() where CGDisplayMirrorsDisplay(d) == kCGNullDirectDisplay {
            let b = CGDisplayBounds(d).origin
            CGConfigureDisplayOrigin(cfg, d, Int32(b.x - o.x), Int32(b.y - o.y))
        }
        let ok = CGCompleteDisplayConfiguration(cfg, .forSession) == .success
        log("layout: \(ok ? "the iMac is the main screen again" : "couldn't make the iMac the main screen")")
    }

    /// macOS changed its displays, or the app did (⌘F1, ⌘⌥F2): 2 s later, when things have settled, remember the layout.
    static func layoutChanged() {
        guard applied else { return }
        layoutWork?.cancel()
        let name = imac
        let w = DispatchWorkItem {
            guard started, sender.isConnected, applied, imac == name, !name.isEmpty, !macLocked, !macScreensAsleep,
                  !menuBar.iMacScreenAsleep, let (layout, at) = current() else { return }
            let m = remembered(name)
            var change: [String: Any] = ["layout": layout.rawValue]
            if layout == .second { change["x"] = Int(at.x); change["y"] = Int(at.y) }
            let same = (m["layout"] as? String) == layout.rawValue &&
                (layout != .second || ((m["x"] as? Int) == Int(at.x) && (m["y"] as? Int) == Int(at.y)))
            guard !same else { return }
            store(name, change)
            log("layout: remembered for \(name): \(describe(layout, change))")
        }
        layoutWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: w)
    }

    /// The default speakers or microphone changed, and not by the app: remember which side each is on for this iMac.
    static func soundChanged() {
        guard applied else { return }
        soundWork?.cancel()
        let name = imac
        let w = DispatchWorkItem {
            guard started, sender.isConnected, applied, imac == name, !name.isEmpty,
                  let now = SoundOutput.sides() else { return }      // nil: the iMac's sound device is gone (it left: not a choice)
            let m = remembered(name)
            let out = now.out ? "imac" : "mac", mic = now.mic ? "imac" : "mac"
            guard (m["out"] as? String) != out || (m["mic"] as? String) != mic else { return }
            store(name, ["out": out, "mic": mic])
            log("sound: remembered for \(name): speakers \(now.out ? "the iMac's" : "the Mac's own"), microphone \(now.mic ? "the iMac's" : "the Mac's own")")
        }
        soundWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: w)
    }

    /// ⌘F1 moves the sound to the iMac. The microphone stays where it is when the user chose the Mac's own for this iMac.
    static var microphoneStaysOnMac: Bool { !imac.isEmpty && (remembered(imac)["mic"] as? String) == "mac" }
}
