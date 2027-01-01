import AppKit
import CoreGraphics
import ReviveStream

/// Where the iMac's picture comes from (menu: Picture ▸). Saved for the next start.
///  - network: this app streams the Mac's screen to the iMac (Thunderbolt, Ethernet cable or Wi-Fi).
///  - hdmi: the app sends nothing; the Mac's HDMI output goes through a capture card into the iMac, which shows
///    it whenever no stream is running. The only way to see the Mac before macOS and this app are up
///    (boot picker, FileVault login, Recovery).
enum PictureSource: String {
    case network, hdmi
    static var current: PictureSource {
        get { PictureSource(rawValue: UserDefaults.standard.string(forKey: "PictureSource") ?? "") ?? .network }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "PictureSource") }
    }
}

extension PictureSource {
    /// Picture ▸ Automatic (see AutoPicture): on by default when an HDMI capture card is plugged in; the user's choice
    /// (menu) is kept from then on.
    static var automatic: Bool {
        get { UserDefaults.standard.object(forKey: "PictureAutomatic") as? Bool ?? (HDMIOutput.display() != nil) }
        set { UserDefaults.standard.set(newValue, forKey: "PictureAutomatic") }
    }
    /// HDMI because the network picture failed (not chosen by hand): the way back to the network is automatic then,
    /// whatever Automatic says (2026-12-18: with Automatic off, a fallback stayed on HDMI for good).
    static var byFallback: Bool {
        get { UserDefaults.standard.bool(forKey: "HDMIByFallback") }
        set { UserDefaults.standard.set(newValue, forKey: "HDMIByFallback") }
    }
}

/// One output mode of the HDMI screen (the capture card shows up on the Mac as a display).
/// width × height are the real pixels; `hidpi`: macOS draws at half size (Retina), so the picture is as sharp as
/// the pixels allow ("looks like" half the size).
struct HDMIMode: Equatable {
    let width: Int, height: Int, hz: Int, hidpi: Bool
    var key: String { "\(width)x\(height)@\(hz)\(hidpi ? "h" : "")" }
    var title: String {
        hidpi ? L("%d × %d · %d Hz, sharp (looks like %d × %d)", width, height, hz, width / 2, height / 2)
              : "\(width) × \(height) · \(hz) Hz"
    }
    init(_ w: Int, _ h: Int, _ hz: Int, hidpi: Bool = false) { width = w; height = h; self.hz = hz; self.hidpi = hidpi }
    init?(key: String) {
        let h = key.hasSuffix("h")
        let p = key.dropLast(h ? 1 : 0).split(whereSeparator: { "x@".contains($0) }).compactMap { Int($0) }
        guard p.count == 3 else { return nil }
        self.init(p[0], p[1], p[2], hidpi: h)
    }
}

enum HDMIOutput {
    /// 1080p at 60 Hz: the least lag through a capture card (half the frame time of 30 Hz, a quarter of 4K's data),
    /// but soft on a 5K panel (the iMac scales it up 2.7×).
    static let lowLag = HDMIMode(1920, 1080, 60)
    /// 4K at 30 Hz drawn Retina: the sharpest picture a Cam Link 4K can carry.
    static let sharpest = HDMIMode(3840, 2160, 30, hidpi: true)
    /// 2560 × 1440 at 60 Hz: exactly half the 5K panel, so the iMac doubles every pixel (sharp, no blur) at full
    /// motion, the same size of everything as on a 5K iMac. The default when the stick takes it (Cam Link 4K does).
    static let recommended = HDMIMode(2560, 1440, 60)

    /// The mode chosen in the menu; none chosen: the best the stick offers (2560 × 1440 at 60 Hz, then 1080p60,
    /// then 4K at 30 Hz). The default used to be 4K at 30 Hz: sharp but jerky (Mike, 2026-12-18).
    static var saved: HDMIMode {
        get { HDMIMode(key: UserDefaults.standard.string(forKey: "HDMIMode") ?? "") ?? automaticDefault() }
        set { UserDefaults.standard.set(newValue.key, forKey: "HDMIMode") }
    }
    static func automaticDefault() -> HDMIMode {
        guard let id = display() else { return recommended }
        let offered = modes(of: id)
        for m in [recommended, lowLag, sharpest] where offered.contains(m) { return m }
        return offered.first ?? lowLag
    }

    /// The HDMI capture card, if one is plugged in. Only a screen that is known to be one: by its name, or because the
    /// user said so (HDMI (Capture Card) in the menu, `confirmCard`). Any other external screen is a normal monitor and is
    /// never touched: taking it for a capture card mirrored a Mac mini onto the iMac and kept changing the monitor's
    /// resolution (a user's report, 2026-12-22).
    static func display() -> CGDirectDisplayID? {
        let external = externalScreens()
        // a name first: a card the user once confirmed doesn't hide a Cam Link plugged in later
        if let id = external.first(where: { isCardName(names(of: $0)) }) { return id }
        let known = confirmedCards
        return external.first { known.contains(cardKey($0)) }
    }

    /// Screens that aren't built in and aren't the iMac's (this app's display, or one of the version before).
    static func externalScreens() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16); var n: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &n)
        let ours = virtualDisplay?.displayID
        return ids.prefix(Int(n)).filter { CGDisplayIsBuiltin($0) == 0 && $0 != ours && CGDisplayVendorNumber($0) != 0x5746 }
    }

    /// Names capture cards give themselves. "HDMI" alone isn't enough: some monitors and TVs have it in their name.
    static func isCardName(_ name: String) -> Bool {
        name.range(of: "cam ?link|capture|grabber|macro ?silicon|\\bms21\\d\\d|hdmi.*usb|usb.*hdmi",
                   options: [.caseInsensitive, .regularExpression]) != nil
    }

    /// The screen's name. NSScreen leaves out a screen that mirrors another one, and a capture card does that while the
    /// Mac is mirrored onto the iMac: then macOS's display information has it (looked up once per screen, it is slow).
    static func names(of id: CGDirectDisplayID) -> String {
        if let n = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id })?.localizedName { return n }
        let key = "\(id)/\(cardKey(id))"
        nameLock.lock(); defer { nameLock.unlock() }
        if let n = nameCache[key] { return n }
        typealias Info = @convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?
        guard let lib = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY),
              let f = dlsym(lib, "CoreDisplay_DisplayCreateInfoDictionary"),
              let info = unsafeBitCast(f, to: Info.self)(id)?.takeRetainedValue() as? [String: Any],
              let all = info["DisplayProductName"] as? [String: String], !all.isEmpty else { return "" }
        let n = all["en_US"] ?? all.values.sorted().joined(separator: " ")
        nameCache[key] = n
        return n
    }
    private static let nameLock = NSLock()
    nonisolated(unsafe) private static var nameCache: [String: String] = [:]

    /// Maker, model and serial number: the same screen again after a restart.
    static func cardKey(_ id: CGDirectDisplayID) -> String {
        "\(CGDisplayVendorNumber(id))-\(CGDisplayModelNumber(id))-\(CGDisplaySerialNumber(id))"
    }
    private static var confirmedCards: [String] {
        get { UserDefaults.standard.stringArray(forKey: "HDMICaptureCards") ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "HDMICaptureCards") }
    }

    /// HDMI (Capture Card) chosen in the menu, but no screen says it is one: ask which it is, and remember it.
    /// false = cancelled, nothing changes. No external screen at all: true, HDMI waits for the card as before.
    static func confirmCard() -> Bool {
        if display() != nil { return true }
        let screens = externalScreens()
        guard !screens.isEmpty else { return true }
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.icon = NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: nil)
        a.messageText = L("Which screen is the HDMI capture card?")
        a.informativeText = L("Choose Cancel if this is a normal monitor. Revive Display changes the resolution of the screen you choose here and shows the Mac's picture on it.")
        let list = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 280, height: 26))
        for id in screens { let n = names(of: id); list.menu?.addItem(NSMenuItem(title: n.isEmpty ? "\(id)" : n, action: nil, keyEquivalent: "")) }
        a.accessoryView = list
        a.addButton(withTitle: L("Cancel"))          // Return cancels: a monitor chosen by mistake is the bug above
        a.addButton(withTitle: L("Use This Screen"))
        guard a.runModal() == .alertSecondButtonReturn, screens.indices.contains(list.indexOfSelectedItem) else { return false }
        let id = screens[list.indexOfSelectedItem]
        confirmedCards.append(cardKey(id))
        log("HDMI: \(names(of: id)) is the capture card (chosen by hand)")
        return true
    }
    /// Any other connection chosen by hand: a screen confirmed before counts as a normal monitor again (one with a card's
    /// name stays a card), so a wrong answer is put right by choosing Automatic, Thunderbolt, Ethernet Cable or Wi-Fi.
    static func forgetConfirmedCards() {
        if !confirmedCards.isEmpty { confirmedCards = []; log("HDMI: the screen chosen by hand counts as a monitor again") }
    }

    /// Up to 0.64 a normal monitor could switch the picture to HDMI by itself. A Mac with an external screen that isn't a
    /// capture card goes back to the network picture. No external screen: the card may just be unplugged, nothing changes.
    static func repairSource() {
        guard !UserDefaults.standard.bool(forKey: "HDMISourceChecked") else { return }   // once, after the update
        UserDefaults.standard.set(true, forKey: "HDMISourceChecked")
        guard PictureSource.current == .hdmi, display() == nil, !externalScreens().isEmpty else { return }
        log("HDMI was the picture source, but the external screen isn't a capture card: back to the network")
        PictureSource.current = .network
        PictureSource.byFallback = false
    }

    /// The screen's modes: real pixel sizes, plus Retina ones from 2560 px up; biggest first.
    static func modes(of id: CGDirectDisplayID) -> [HDMIMode] {
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        var seen: [HDMIMode] = []
        for m in (CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode] ?? [])
        where m.isUsableForDesktopGUI() && m.pixelWidth >= 1280 && (m.width == m.pixelWidth || (m.pixelWidth >= 2560 && m.pixelWidth == 2 * m.width)) {
            let hz = m.refreshRate > 0 ? Int(m.refreshRate.rounded()) : 60
            let mode = HDMIMode(m.pixelWidth, m.pixelHeight, hz, hidpi: m.width != m.pixelWidth)
            if hz >= 24, !seen.contains(mode) { seen.append(mode) }
        }
        return seen.sorted { ($0.width * $0.height, $0.hz) > ($1.width * $1.height, $1.hz) }
    }

    private static func cgMode(_ mode: HDMIMode, on id: CGDirectDisplayID) -> CGDisplayMode? {
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        return (CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode] ?? []).first {
            ($0.width != $0.pixelWidth) == mode.hidpi && $0.pixelWidth == mode.width && $0.pixelHeight == mode.height &&
            abs($0.refreshRate - Double(mode.hz)) < 0.6 && $0.isUsableForDesktopGUI()
        }
    }

    /// .forSession: macOS doesn't remember it, the app sets it again whenever HDMI is the picture source.
    @discardableResult
    private static func set(_ m: CGDisplayMode, on id: CGDirectDisplayID) -> Bool {
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success else { return false }
        CGConfigureDisplayWithDisplayMode(cfg, id, m, nil)
        return CGCompleteDisplayConfiguration(cfg, .forSession) == .success
    }

    /// The saved mode, set again without asking (app start, switching to HDMI). A display that is mirroring
    /// another one follows it, so this only touches a screen of its own.
    static func applySaved() {
        guard let id = display() else { log("HDMI: no HDMI screen (capture card) found"); return }
        guard let want = cgMode(saved, on: id) else { log("HDMI: \(saved.title) isn't offered by the screen"); return }
        if let cur = CGDisplayCopyDisplayMode(id), cur.pixelWidth == want.pixelWidth, cur.pixelHeight == want.pixelHeight,
           (cur.width != cur.pixelWidth) == (want.width != want.pixelWidth), abs(cur.refreshRate - want.refreshRate) < 0.6 { return }
        log("HDMI: output \(set(want, on: id) ? "set to" : "couldn't be set to") \(saved.title)")
    }

    /// With HDMI as the picture source the iMac shows the HDMI screen, so the Mac's work must be on it: every other
    /// screen (the broken built-in one) mirrors it. When that screen comes back as a separate display (wake, plug
    /// events), the desktop and menu bar sit on a screen nobody sees and the iMac shows an empty extension
    /// (2026-12-17: both screens black).
    static func mirrorOthersOntoCapture() {
        guard let cap = display() else { return }
        var ids = [CGDirectDisplayID](repeating: 0, count: 16); var n: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &n)
        let need = ids.prefix(Int(n)).filter { $0 != cap && $0 != virtualDisplay?.displayID && CGDisplayMirrorsDisplay($0) != cap }
        guard !need.isEmpty else { return }
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success else { return }
        for d in need { CGConfigureDisplayMirrorOfDisplay(cfg, d, cap) }
        log("HDMI: \(need.count) other screen(s) mirror the HDMI screen: \(CGCompleteDisplayConfiguration(cfg, .forSession) == .success ? "done" : "failed")")
    }

    /// Everything HDMI mode needs, once: the other screens mirrored onto the HDMI screen, then its saved mode.
    static func settle() {
        mirrorOthersOntoCapture()
        applySaved()
    }

    private static var watching = false
    private static var pendingSettle: DispatchWorkItem?
    /// While HDMI is the picture source (and the app isn't streaming), any change of the screens is put right again.
    static func startWatching() {
        guard !watching else { return }
        watching = true
        CGDisplayRegisterReconfigurationCallback({ _, flags, _ in
            if flags.contains(.beginConfigurationFlag) { return }
            DispatchQueue.main.async {
                HDMIOutput.pendingSettle?.cancel()
                let w = DispatchWorkItem { if PictureSource.current == .hdmi && !started { HDMIOutput.settle() } }
                HDMIOutput.pendingSettle = w
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: w)
            }
        }, nil)
    }

    /// A mode picked in the menu. The picture may go black (the capture card or the iMac doesn't take it) and
    /// then nobody can click: after 15 s without an answer the old mode comes back.
    @MainActor static func choose(_ mode: HDMIMode) {
        guard let id = display() else {
            NSSound(named: "Basso")?.play()
            log("HDMI: no HDMI screen (capture card) found")
            return
        }
        guard let want = cgMode(mode, on: id) else { NSSound(named: "Basso")?.play(); return }
        let old = CGDisplayCopyDisplayMode(id)
        guard set(want, on: id) else { log("HDMI: couldn't set \(mode.title)"); NSSound(named: "Basso")?.play(); return }
        log("HDMI: trying \(mode.title)")
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = L("Keep this HDMI mode?")
        a.informativeText = L("%@. If you can't see this message, the mode doesn't work: the old one comes back after 15 seconds.", mode.title)
        a.addButton(withTitle: L("Keep"))
        a.addButton(withTitle: L("Go Back"))
        let timer = Timer(timeInterval: 15, repeats: false) { _ in NSApp.abortModal() }
        RunLoop.main.add(timer, forMode: .common)
        let answer = a.runModal()
        timer.invalidate()
        if answer == .alertFirstButtonReturn {
            saved = mode
            log("HDMI: kept \(mode.title)")
        } else {
            if let old { set(old, on: id) }
            log("HDMI: back to the old mode")
        }
    }
}

/// Picture ▸ HDMI Output Mode ▸ : filled with the modes the HDMI screen offers each time it opens.
final class HDMIModeMenu: NSObject, NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let id = HDMIOutput.display() else {
            let none = NSMenuItem(title: L("No HDMI screen found (capture card)"), action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
            return
        }
        let current = CGDisplayCopyDisplayMode(id)
        for (label, m) in [(L("Recommended"), HDMIOutput.recommended), (L("Sharpest"), HDMIOutput.sharpest), (L("Lowest Lag"), HDMIOutput.lowLag)] {
            let i = NSMenuItem(title: "\(label): \(m.title)", action: #selector(pick(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = m.key
            menu.addItem(i)
        }
        menu.addItem(.separator())
        for m in HDMIOutput.modes(of: id) {
            let i = NSMenuItem(title: m.title, action: #selector(pick(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = m.key
            if let c = current, c.pixelWidth == m.width, c.pixelHeight == m.height, Int(c.refreshRate.rounded()) == m.hz,
               (c.width != c.pixelWidth) == m.hidpi { i.state = .on }
            menu.addItem(i)
        }
    }

    @objc private func pick(_ item: NSMenuItem) {
        guard let key = item.representedObject as? String, let m = HDMIMode(key: key) else { return }
        DispatchQueue.main.async { HDMIOutput.choose(m) }
    }
}
