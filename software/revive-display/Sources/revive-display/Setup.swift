import AppKit
import ApplicationServices
import Network
import ScreenCaptureKit
import ReviveStream

/// First start (Mike, 2026-12-18): nothing connects and the picture stays where it is (on HDMI, when a capture stick
/// carries it) until macOS allows everything Revive Display needs. Switching to the network picture before Screen
/// Recording was allowed left the iMac black or frozen, and the user couldn't see macOS's questions any more.
///
/// The installer opens the app at its end; the app then walks through the permissions by itself, one at a time,
/// opening System Settings at the right place each time (no installer may allow them itself):
///   1. Local Network   macOS's own question comes up (a short Bonjour search); ticked once the search runs
///   2. Screen & System Audio Recording   System Settings opens there
///   3. Accessibility   System Settings opens there
/// A window shows the three with a tick each. When all three are ticked it closes and the app connects by itself (from
/// HDMI to the faster link). "Later" keeps it in standby; Connect Now, ⌘⌥F1 or the automatic switch bring the window
/// back. A Mac that already allows everything (an update) never sees it.
enum FirstSetup {
    static var done: Bool {
        if UserDefaults.standard.bool(forKey: "SetupDone") { return true }
        if screenOK && accessOK {          // an update: it ran before, so the local network was allowed too
            UserDefaults.standard.set(true, forKey: "SetupDone"); return true
        }
        return false
    }
    /// --preview --setup: shows the window as on a new Mac (nothing allowed, System Settings not opened)
    static let pretend = previewMode && CommandLine.arguments.contains("--setup")
    static var screenOK: Bool { !pretend && CGPreflightScreenCaptureAccess() }
    static var accessOK: Bool { !pretend && AXIsProcessTrusted() }
    /// Local Network permission exists from macOS 15 on; it has no status an app can read, but a Bonjour search only
    /// runs (.ready) once it's allowed (refused: .waiting with "policy denied").
    static var localOK = false
    static let needsLocalNetwork = ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 15, minorVersion: 0, patchVersion: 0))
    static var showing: Bool { window?.isVisible == true }

    private static var window: NSWindow?
    private static var timer: Timer?
    private static var browser: IMacBrowser?
    private static var onDone: (() -> Void)?
    private static var opened = Set<String>()          // System Settings pages already opened (each once by itself)
    private static let localMark = NSTextField(labelWithString: "")
    private static let screenMark = NSTextField(labelWithString: "")
    private static let accessMark = NSTextField(labelWithString: "")
    private static var localButton: NSButton?
    private static var screenButton: NSButton?
    private static var accessButton: NSButton?
    private static let status = NSTextField(labelWithString: "")

    static func show(then: @escaping () -> Void) {
        onDone = then
        if showing { NSApp.activate(ignoringOtherApps: true); window?.makeKeyAndOrderFront(nil); return }
        log("first start: setup (Local Network \(localOK), Screen Recording \(screenOK), Accessibility \(accessOK)); the picture stays as it is")
        startBrowser()
        if window == nil { window = makeWindow() }
        refresh()
        NSApp.activate(ignoringOtherApps: true)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in refresh() }
    }

    private static func startBrowser() {
        guard browser == nil else { return }
        let b = IMacBrowser(.display, using: .tcp)
        b.onState = { state in
            if case .ready = state, !pretend { localOK = true }
            if case .waiting(let e) = state { log("setup: local network search waiting (\(e))") }
        }
        b.start(queue: .main)
        browser = b
    }

    private static func mark(_ m: NSTextField, _ ok: Bool, current: Bool) {
        m.stringValue = ok ? "✓" : (current ? "→" : "–")
        m.textColor = ok ? .systemGreen : (current ? .controlAccentColor : .secondaryLabelColor)
    }

    /// Ticks, and the next step by itself: System Settings opens at the first permission still missing.
    private static func refresh() {
        let local = localOK || !needsLocalNetwork
        let next = !local ? "local" : !screenOK ? "screen" : !accessOK ? "access" : "done"
        mark(localMark, local, current: next == "local")
        mark(screenMark, screenOK, current: next == "screen")
        mark(accessMark, accessOK, current: next == "access")
        localButton?.isHidden = local
        screenButton?.isHidden = screenOK
        accessButton?.isHidden = accessOK
        switch next {
        case "local":
            status.stringValue = L("Step 1 of 3: Your Mac asks if Revive Display may find devices on your network. Click Allow.")
            // asked a while ago and still nothing: refused, or the question was missed: open its page
            if opened.isEmpty, let t = askedLocalAt, Date().timeIntervalSince(t) > 20 { openOnce("local") }
            if askedLocalAt == nil { askedLocalAt = Date() }
        case "screen":
            status.stringValue = L("Step 2 of 3: Your Mac asks about screen recording. Click Open System Settings, then turn on the switch next to Revive Display.")
            requestOnce("screen")
        case "access":
            status.stringValue = L("Step 3 of 3: Your Mac asks about Accessibility (for the iMac's keyboard and mouse). Click Open System Settings, then turn on the switch next to Revive Display.")
            requestOnce("access")
        default:
            status.stringValue = L("Done. Connecting to your iMac…")
            UserDefaults.standard.set(true, forKey: "SetupDone")
            timer?.invalidate(); timer = nil
            log("setup: everything allowed, connecting")
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKeyAndOrderFront(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                finish()
                onDone?()
            }
        }
    }
    private static var askedLocalAt: Date?

    private static let pages = [
        "local": "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork",
        "screen": "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
        "access": "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
    ]
    private static func openOnce(_ key: String) {
        guard !opened.contains(key) else { return }
        opened.insert(key)
        open(key)
    }
    /// Like OBS: only macOS's own question ("Revive Display would like to…"); its Open System Settings button opens
    /// the right page with Revive Display already in the list. We don't open the page ourselves on top of that
    /// (two windows, and sometimes the app wasn't listed yet: you had to find it with +; Mike 2026-12-21).
    private static var requested = Set<String>()
    private static func requestOnce(_ key: String) {
        guard !requested.contains(key), !pretend else { return }
        requested.insert(key)
        log("setup: asking macOS (\(key))")
        switch key {
        case "screen":
            _ = CGRequestScreenCaptureAccess()
            SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { _, _ in }
        case "access":
            _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
        default: break
        }
    }
    /// macOS lists an app under Screen Recording / Accessibility only once it has asked for it; a page opened before
    /// that shows "No Items" and doesn't refresh (2026-12-18, MacBook Air). So: register first, open the page a moment
    /// later, with the switch there to turn on.
    /// A step's button: the settings page itself (macOS asks only once per app; after that, only the page helps).
    fileprivate static func openPage(_ key: String) {
        if !requested.contains(key) { requestOnce(key); return }
        log("setup: opening System Settings (\(key)) by the button")
        if pretend { return }
        if let s = pages[key], let u = URL(string: s) { NSWorkspace.shared.open(u) }
    }
    fileprivate static func open(_ key: String) {
        log("setup: opening System Settings (\(key))")
        if pretend { return }
        switch key {
        case "screen":
            _ = CGRequestScreenCaptureAccess()
            // a real capture request always puts the app in the list (CGRequest… alone may not, after a reset)
            SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { _, _ in }
        case "access":
            _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
        default: break
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + (key == "local" ? 0 : 2)) {
            if let s = pages[key], let u = URL(string: s) { NSWorkspace.shared.open(u) }
        }
    }

    private static let W: CGFloat = 440          // width of the text column of the window

    private static func label(_ text: String, bold: Bool = false, size: CGFloat = 13, width: CGFloat) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: text)
        l.font = bold ? .boldSystemFont(ofSize: size) : .systemFont(ofSize: size)
        l.preferredMaxLayoutWidth = width
        l.translatesAutoresizingMaskIntoConstraints = false
        l.widthAnchor.constraint(equalToConstant: width).isActive = true
        return l
    }

    private static func row(_ mark: NSTextField, _ title: String, _ detail: String, _ action: Selector) -> (NSView, NSButton) {
        mark.font = .systemFont(ofSize: 20, weight: .bold)
        mark.alignment = .center
        mark.translatesAutoresizingMaskIntoConstraints = false
        mark.widthAnchor.constraint(equalToConstant: 26).isActive = true
        let textW = W - 26 - 90 - 24
        let d = label(detail, width: textW); d.textColor = .secondaryLabelColor
        let text = NSStackView(views: [label(title, bold: true, width: textW), d])
        text.orientation = .vertical; text.alignment = .leading; text.spacing = 2
        let b = NSButton(title: L("Open…"), target: Handler.shared, action: action)
        b.translatesAutoresizingMaskIntoConstraints = false
        b.widthAnchor.constraint(equalToConstant: 90).isActive = true
        let r = NSStackView(views: [mark, text, b]); r.alignment = .centerY; r.spacing = 12
        return (r, b)
    }

    private static func makeWindow() -> NSWindow {
        let head = label(L("Set up Revive Display"), bold: true, size: 17, width: W)
        let intro = label(L("Your Mac has to say yes to three things first. Just follow the line at the bottom."), width: W)
        let (local, lb) = row(localMark, L("Local Network"), L("So it can find your iMac."), #selector(Handler.openLocal))
        let (screen, sb) = row(screenMark, L("Screen Recording"), L("So your screen can show on the iMac."), #selector(Handler.openScreen))
        let (access, ab) = row(accessMark, L("Accessibility"), L("So the iMac's keyboard and mouse work."), #selector(Handler.openAccess))
        localButton = lb; screenButton = sb; accessButton = ab
        status.font = .boldSystemFont(ofSize: 13)
        status.lineBreakMode = .byWordWrapping
        status.maximumNumberOfLines = 0
        status.preferredMaxLayoutWidth = W
        status.translatesAutoresizingMaskIntoConstraints = false
        status.widthAnchor.constraint(equalToConstant: W).isActive = true
        status.heightAnchor.constraint(greaterThanOrEqualToConstant: 72).isActive = true
        let later = NSButton(title: L("Later"), target: Handler.shared, action: #selector(Handler.later))
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [spacer, later]); buttons.spacing = 8
        buttons.translatesAutoresizingMaskIntoConstraints = false
        buttons.widthAnchor.constraint(equalToConstant: W).isActive = true
        let all = NSStackView(views: [head, intro, local, screen, access, status, buttons])
        all.orientation = .vertical; all.alignment = .leading; all.spacing = 16
        all.setCustomSpacing(10, after: head)
        all.setCustomSpacing(22, after: access)
        all.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(all)
        NSLayoutConstraint.activate([
            all.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            all.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            all.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            all.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
        ])
        let w = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Revive Display"
        w.isReleasedWhenClosed = false
        w.level = .floating                     // stays in sight next to System Settings
        w.contentView = content
        w.delegate = Handler.shared
        w.setContentSize(content.fittingSize)
        return w
    }

    private static func finish() {
        timer?.invalidate(); timer = nil
        browser?.cancel(); browser = nil
        window?.orderOut(nil)
    }

    final class Handler: NSObject, NSWindowDelegate {
        static let shared = Handler()
        @objc func openLocal() { FirstSetup.open("local") }
        @objc func openScreen() { FirstSetup.openPage("screen") }
        @objc func openAccess() { FirstSetup.openPage("access") }
        /// Later / the close button: stays in standby, the picture where it is.
        @objc func later() {
            log("setup: put off (standby)")
            FirstSetup.finish()
        }
        func windowWillClose(_ notification: Notification) {
            FirstSetup.timer?.invalidate(); FirstSetup.timer = nil
            FirstSetup.browser?.cancel(); FirstSetup.browser = nil
        }
    }
}
