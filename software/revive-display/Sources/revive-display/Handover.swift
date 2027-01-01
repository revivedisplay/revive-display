import AppKit
import ReviveStream

/// The switch from versions up to 0.59 to this one, without the iMac ever losing its picture:
/// for some people it is the only screen (docs/rename-migration.md).
///
/// To macOS the new name is a new app, which needs its own permissions. So for a moment there are two:
///   - the version before keeps showing the picture. After an update from the menu that is this same program under the
///     old ID ("bridge" build, with the finished installer inside); after the installer from the website it is 0.59 or
///     older itself. The installer moves it aside instead of quitting it;
///   - the new app opens next to it, goes through the permissions and the iMac's password, and only then takes over.
/// If it can't connect, the version before comes back.
enum Handover {
    /// The ID of the version before: this build's own if it is the bridge, else the one of the app that was moved aside.
    static var oldID: String { isBridge ? (Bundle.main.bundleIdentifier ?? "") : (Bundle(path: aside)?.bundleIdentifier ?? "") }
    static let aside = "/Applications/Revive Display (before 0.60).app"
    /// This is the build under the old ID.
    static let isBridge = Bundle.main.bundleIdentifier?.hasSuffix(".wolfdisplay") == true

    private static var oldApp: NSRunningApplication? {
        oldID.isEmpty ? nil : NSRunningApplication.runningApplications(withBundleIdentifier: oldID).first { !$0.isTerminated }
    }
    /// The new app, with the version before still running next to it.
    static var pending: Bool { !previewMode && !isBridge && FileManager.default.fileExists(atPath: aside) && oldApp != nil }

    /// At the start of the new app: true while the switch isn't finished. If the version before isn't running (the Mac was
    /// restarted half way) and this one can't show a picture yet, it is opened again: it may be all the user can see.
    static func unfinished() -> Bool {
        guard !previewMode, !isBridge, FileManager.default.fileExists(atPath: aside) else { return false }
        if oldApp != nil { return true }
        guard !FirstSetup.done else { return false }
        log("handover: opening the version before again until this one is allowed everything")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open"); p.arguments = ["-g", "-n", aside]
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        for _ in 0..<50 where oldApp == nil { usleep(100_000) }
        return oldApp != nil
    }

    // MARK: the build under the old ID: offers the last step, never forces it

    private static var window: NSWindow?
    private static let text = NSTextField(wrappingLabelWithString: "")
    private static let bar = NSProgressIndicator()
    private static var go: NSButton?, later: NSButton?
    private static var installing = false

    static func offer() {
        guard isBridge, !previewMode, !installing, Bundle.main.path(forResource: "install", ofType: "pkg") != nil else { return }
        if window == nil { window = makeWindow() }
        show(L("One more step to finish the update. Your Mac asks for its password, then for three permissions. The picture stays on the iMac while you do it."), busy: false)
        window?.center(); window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        say(L("One more step to finish the update. Press Return to continue."))
    }

    private static func show(_ s: String, busy: Bool) {
        text.stringValue = s
        bar.isHidden = !busy; busy ? bar.startAnimation(nil) : bar.stopAnimation(nil)
        go?.isHidden = busy; later?.isHidden = busy
        if let w = window, let v = w.contentView { v.layoutSubtreeIfNeeded(); w.setContentSize(v.fittingSize) }
    }

    private static func makeWindow() -> NSWindow {
        let g = NSButton(title: L("Continue"), target: Target.shared, action: #selector(Target.install)); g.keyEquivalent = "\r"
        let l = NSButton(title: L("Later"), target: Target.shared, action: #selector(Target.later))
        go = g; later = l
        bar.style = .bar; bar.isIndeterminate = true
        text.preferredMaxLayoutWidth = 380
        text.widthAnchor.constraint(equalToConstant: 380).isActive = true
        bar.widthAnchor.constraint(equalToConstant: 380).isActive = true
        let buttons = NSStackView(views: [l, g])
        let all = NSStackView(views: [text, bar, buttons])
        all.orientation = .vertical; all.alignment = .leading; all.spacing = 16
        all.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 20, right: 24)
        let w = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        w.title = "Revive Display"; w.isReleasedWhenClosed = false; w.level = .floating
        w.contentView = all
        return w
    }

    final class Target: NSObject {
        static let shared = Target()
        @objc func later() { log("handover: later"); Handover.window?.orderOut(nil) }
        @objc func install() { Handover.install() }
    }

    static func install() {
        guard isBridge, !installing, let pkg = Bundle.main.path(forResource: "install", ofType: "pkg") else { return }
        installing = true
        if window == nil { window = makeWindow(); window?.center() }
        window?.makeKeyAndOrderFront(nil)
        show(L("Installing… (your Mac asks for your password)"), busy: true)
        // the new app can't ask macOS whether the old one was set to open at login: it is told
        UserDefaults.standard.set(!LoginItem.isOn, forKey: "OpenAtLoginWasOff")
        log("handover: installing the new version next to this one")
        Task {
            let q = "'" + pkg.replacingOccurrences(of: "'", with: "'\\''") + "'"
            // a copy: the installer moves this app aside while it runs
            let ok = await runAsAdmin("d=$(/usr/bin/mktemp -d /private/var/tmp/revive.XXXXXX) && /bin/cp \(q) \"$d/install.pkg\" && "
                + "/usr/sbin/installer -pkg \"$d/install.pkg\" -target / >/dev/null 2>&1; r=$?; /bin/rm -rf \"$d\"; exit $r")
            await MainActor.run {
                installing = false
                log("handover: installer \(ok ? "done, the new app takes it from here" : "stopped (no password?)")")
                if ok { window?.orderOut(nil) }
                else { show(L("Couldn't update. %@", L("The update needs your Mac's password to replace the app.")), busy: false) }
            }
        }
    }

    // MARK: the new app: permissions, password, take over

    private static var running = false
    /// Called at the start and by everything that would connect while the version before is still there.
    static func begin() {
        guard pending else { finish(); return }
        guard FirstSetup.done else { FirstSetup.show { begin() }; return }
        guard !running else { return }
        running = true
        // was it showing a picture (its display is there), and was everything on it?
        var ids = [CGDirectDisplayID](repeating: 0, count: 16); var n: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &n)
        let theirs = ids.prefix(Int(n)).first { CGDisplayVendorNumber($0) == 0x5746 }
        let mirrored = theirs.map { CGDisplayIsInMirrorSet($0) != 0 } ?? false
        log("handover: allowed everything; the version before \(theirs == nil ? "shows no picture" : "shows the picture\(mirrored ? " (mirrored)" : "")")")
        guard theirs != nil else { quitOld { finish() }; return }
        // the iMac's password, if it has one, while the picture is still there to type it
        askingPassword = true
        menuBar.askPasswordIfNeeded()
        waitForIMac(tries: 240) { ok in
            askingPassword = false
            guard ok else {          // not reachable, or the password wasn't given: everything stays as it was
                running = false
                log("handover: the iMac didn't let this app in yet; the version before goes on")
                DispatchQueue.main.asyncAfter(deadline: .now() + 60) { begin() }
                return
            }
            quitOld {
                if mirrored { hotkeyConnect() } else { startReviveDisplay() }
                waitForPicture(tries: 60) { ok in ok ? finish() : bringBack() }
            }
        }
    }
    /// The control connection may ask for the iMac's password although nothing is connected yet (MenuBar).
    static var askingPassword = false

    private static func waitForIMac(tries: Int, _ then: @escaping (Bool) -> Void) {
        if menuBar.isAuthed { then(true); return }
        guard tries > 0 else { then(false); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { waitForIMac(tries: tries - 1, then) }
    }
    private static func waitForPicture(tries: Int, _ then: @escaping (Bool) -> Void) {
        if sender.isConnected { then(true); return }
        guard tries > 0 else { then(false); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { waitForPicture(tries: tries - 1, then) }
    }
    private static func quitOld(_ then: @escaping () -> Void) {
        leaving = true
        guard let a = oldApp else { then(); return }
        log("handover: the version before quits")
        a.terminate()
        wait(for: a, tries: 40, then)
    }
    private static func wait(for a: NSRunningApplication, tries: Int, _ then: @escaping () -> Void) {
        if a.isTerminated { then(); return }
        if tries == 0 { a.forceTerminate() }
        if tries < -6 { then(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { wait(for: a, tries: tries - 1, then) }
    }
    /// The switch is on: startReviveDisplay may connect now.
    static var leaving = false

    /// No picture within 30 s: the version before again, this one quits. The next start tries once more.
    private static func bringBack() {
        log("handover: no picture; the version before comes back")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 3; open -n \"$0\"", aside]
        try? p.run()
        NSApp.terminate(nil)
    }

    /// The new app is on its own: what the version before left goes.
    static func finish() {
        guard !isBridge, !previewMode else { return }
        running = false
        OldName.clean()
        HotkeyHelper.install()
        if sender.isConnected { menuBar.hello() }
        log("handover: done")
    }
}
