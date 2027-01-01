// Revive Display menu (macOS on the iMac): the revive in the menu bar.
//   Restart as Display        restart this iMac into Revive Display (it becomes a display for another Mac)
//   Check for Updates…        asks once; an update is only offered (Download), never installed by itself
//   Check for Updates Automatically   on/off; off = no checks at all
//   Remove Revive Display…           deletes Revive Display and gives macOS its space back (admin password)
//   About Revive Display
import AppKit

let supportDir = "/Library/Application Support/Revive Display"
let recordPath = supportDir + "/install-record.txt"
let uninstaller = supportDir + "/uninstall-reviveos"
let updateURL = URL(string: "https://github.com/revivedisplay/revive-display-releases/releases/latest/download/revive-display-update.json")!
let autoCheckKey = "CheckForUpdatesAutomatically"
let lastCheckKey = "LastUpdateCheck"

func appVersion() -> String {
    Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
}

/// "0.25" > "0.24.1" etc.
func isNewer(_ a: String, than b: String) -> Bool {
    let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
    for i in 0..<max(x.count, y.count) {
        let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
        if p != q { return p > q }
    }
    return false
}

// MARK: firmware start-up list (read only: macOS doesn't let apps change it)

/// Bytes of an EFI variable, read with nvram (it prints them %-encoded).
func efiVariable(_ name: String) -> [UInt8]? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/nvram")
    p.arguments = ["8BE4DF61-93CA-11D2-AA0D-00E098032B8C:\(name)"]
    let out = Pipe()
    p.standardOutput = out
    p.standardError = Pipe()
    guard (try? p.run()) != nil else { return nil }
    p.waitUntilExit()
    guard p.terminationStatus == 0,
          let s = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .isoLatin1),
          let tab = s.firstIndex(of: "\t") else { return nil }
    var bytes: [UInt8] = []
    var it = s[s.index(after: tab)...].trimmingCharacters(in: .newlines).makeIterator()
    while let c = it.next() {
        if c == "%", let h = it.next(), let l = it.next(), let v = UInt8(String([h, l]), radix: 16) { bytes.append(v) }
        else { bytes.append(UInt8(c.asciiValue ?? 0)) }
    }
    return bytes
}

/// true: Revive Display is first in the firmware's start-up list (a normal restart starts it).
/// nil: can't tell (then the user gets the Option-key hint).
func reviveOSStartsByDefault() -> Bool? {
    guard let order = efiVariable("BootOrder"), order.count >= 2 else { return nil }
    let first = String(format: "Boot%04X", Int(order[0]) | Int(order[1]) << 8)
    guard let entry = efiVariable(first), entry.count > 6 else { return nil }
    // EFI_LOAD_OPTION: attributes (4), path length (2), then the name in UTF-16LE
    var name = ""
    var i = 6
    while i + 1 < entry.count {
        let u = UInt16(entry[i]) | UInt16(entry[i + 1]) << 8
        if u == 0 { break }
        name.append(Character(UnicodeScalar(u) ?? " "))
        i += 2
    }
    return name == "Revive Display"
}

// MARK: the app

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let updateItem = NSMenuItem(title: L("Check for Updates…"), action: #selector(checkNow), keyEquivalent: "")
    let autoItem = NSMenuItem(title: L("Check for Updates Automatically"), action: #selector(toggleAuto), keyEquivalent: "")
    var timer: Timer?

    func applicationDidFinishLaunching(_ n: Notification) {
        UserDefaults.standard.register(defaults: [autoCheckKey: true])
        if let icon = Bundle.main.image(forResource: "MenuIcon") {
            icon.isTemplate = true
            icon.size = NSSize(width: 18, height: 18)
            item.button?.image = icon
        } else {
            item.button?.title = "Revive"
        }
        item.button?.toolTip = "Revive Display"
        let menu = NSMenu()
        menu.addItem(restartItem)
        menu.delegate = self
        menu.addItem(.separator())
        menu.addItem(updateItem)
        menu.addItem(autoItem)
        menu.addItem(.separator())
        menu.addItem(withTitle: L("Remove Revive Display…"), action: #selector(remove), keyEquivalent: "")
        menu.addItem(withTitle: L("About Revive Display"), action: #selector(about), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: L("Quit Revive Display Menu"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        for i in menu.items { i.target = i.action == #selector(NSApplication.terminate(_:)) ? nil : self }
        item.menu = menu
        refreshAutoItem()
        // Automatic check (if on): 8 s after start, then at most every 20 h. It only offers, never installs.
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in self?.autoCheck() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in self?.autoCheck() }
    }

    /// Says what will really happen: before Revive Display's first start macOS doesn't let us pick the next start-up
    /// disk (SIP), so the first time needs the Option key (Mike, 2026-12-18: a menu item that "doesn't work" is silly).
    let restartItem = NSMenuItem(title: L("Restart as Display"), action: #selector(restartAsDisplay), keyEquivalent: "")
    func menuWillOpen(_ menu: NSMenu) {
        restartItem.title = reviveOSStartsByDefault() == true ? L("Restart as Display")
                                                            : L("Restart as Display (hold Option once)")
    }

    func alert(_ title: String, _ text: String, _ buttons: [String] = [L("OK")]) -> NSApplication.ModalResponse {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        for b in buttons { a.addButton(withTitle: b) }
        return a.runModal()
    }

    // Restart as Display
    @objc func restartAsDisplay() {
        guard FileManager.default.fileExists(atPath: recordPath) else {
            _ = alert(L("Revive Display isn't installed"), L("Install it with “Install Revive Display OS”."))
            return
        }
        var text = L("This iMac restarts into Revive Display and becomes a display. Open apps are asked to quit first.\n\nTo come back to macOS: hold Option at start-up and pick macOS.")
        if reviveOSStartsByDefault() != true {
            text = L("This iMac restarts. Hold the Option key when it starts and pick “Revive Display” (needed once: from then on it starts Revive Display by itself).\n\nOpen apps are asked to quit first.")
        }
        guard alert(L("Restart as Display?"), text, [L("Restart"), L("Cancel")]) == .alertFirstButtonReturn else { return }
        var err: NSDictionary?
        NSAppleScript(source: "tell application \"loginwindow\" to «event aevtrrst»")?.executeAndReturnError(&err)
        if let err { _ = alert(L("Couldn't restart"), "\(err[NSAppleScript.errorMessage] ?? err)") }
    }

    // Updates
    func refreshAutoItem() {
        autoItem.state = UserDefaults.standard.bool(forKey: autoCheckKey) ? .on : .off
    }

    @objc func toggleAuto() {
        UserDefaults.standard.set(!UserDefaults.standard.bool(forKey: autoCheckKey), forKey: autoCheckKey)
        refreshAutoItem()
    }

    func autoCheck() {
        guard UserDefaults.standard.bool(forKey: autoCheckKey) else { return }
        let last = UserDefaults.standard.double(forKey: lastCheckKey)
        guard Date().timeIntervalSince1970 - last > 20 * 3600 else { return }
        check(quiet: true)
    }

    @objc func checkNow() { check(quiet: false) }

    /// Reads the release manifest (reviveos ▸ version) and offers the OS installer of that release. quiet: only speak up if
    /// there is an update (the menu item says so); never downloads or installs anything by itself.
    func check(quiet: Bool) {
        var req = URLRequest(url: updateURL)
        req.timeoutInterval = 15
        req.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: req) { data, resp, error in
            DispatchQueue.main.async {
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastCheckKey)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard error == nil, code == 200, let data,
                      let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let v = (j["reviveos"] as? [String: Any])?["version"] as? String else {
                    if !quiet {
                        let reason = error?.localizedDescription ?? (code == 404 ? L("No release published yet.") : L("The server answered %@.", String(code)))
                        _ = self.alert(L("Couldn't check for updates."), reason)
                    }
                    return
                }
                guard isNewer(v, than: appVersion()) else {
                    self.updateItem.title = L("Check for Updates…")
                    if !quiet { _ = self.alert(L("You have the latest version."), L("Revive Display %@", appVersion())) }
                    return
                }
                self.updateItem.title = L("Update Available: %@…", v)
                if quiet { return }
                let notes = (j["notes"] as? String).map { "\n\n\($0)" } ?? ""
                if self.alert(L("Update available: %@", v), L("You have %@. Nothing is installed unless you choose to.%@", appVersion(), notes),
                              [L("Download"), L("Not Now")]) == .alertFirstButtonReturn,
                   let u = URL(string: "https://github.com/revivedisplay/revive-display-releases/releases/latest/download/Revive-Display-OS.dmg") {
                    NSWorkspace.shared.open(u)
                }
            }
        }.resume()
    }

    // Remove
    @objc func remove() {
        guard FileManager.default.fileExists(atPath: recordPath) else {
            _ = alert(L("Revive Display isn't installed"), L("There is nothing to remove."))
            return
        }
        let external = (try? String(contentsOfFile: recordPath, encoding: .utf8))?.contains("TARGET=external") == true
        let text = external
            ? L("Revive Display is on an external drive: only this menu is removed from the Mac. The drive stays as it is (to use it for something else, erase it in Disk Utility).\n\nYou'll be asked for an administrator password.")
            : L("Revive Display and its start-up files are deleted from this iMac's disk, and macOS gets the space back. macOS and your files are not touched.\n\nYou'll be asked for an administrator password.")
        guard alert(L("Remove Revive Display?"), text,
                    [L("Remove"), L("Cancel")]) == .alertFirstButtonReturn else { return }
        let cmd = "'\(uninstaller)' 2>&1"
        var err: NSDictionary?
        let script = NSAppleScript(source: "do shell script \"\(cmd.replacingOccurrences(of: "\"", with: "\\\""))\" with administrator privileges")
        let out = script?.executeAndReturnError(&err).stringValue ?? ""
        if let err {
            if (err[NSAppleScript.errorNumber] as? Int) == -128 { return }       // cancelled
            _ = alert(L("Revive Display was not removed"), "\(err[NSAppleScript.errorMessage] ?? "")\n\n" + L("Details: %@", "/Library/Logs/Revive Display Installer.log"))
            return
        }
        _ = alert(L("Revive Display is removed"), out.split(separator: "\n").last.map(String.init) ?? "")
        NSApp.terminate(nil)
    }

    @objc func about() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "Revive Display",
            .applicationVersion: appVersion(),
            .version: "",
            .credits: NSAttributedString(string: L("Turns this iMac into a display for your Mac or PC.")),
        ])
    }
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

/// Every sentence the user sees goes through L(): English is the key and the fallback; the other languages are in
/// <lang>.lproj/Localizable.strings in the app (installer: build-installer.sh). The installer's language pick sets it.
func L(_ key: String, _ args: CVarArg...) -> String {
    let s = Bundle.main.localizedString(forKey: key, value: key, table: nil)
    return args.isEmpty ? s : String(format: s, arguments: args)
}
