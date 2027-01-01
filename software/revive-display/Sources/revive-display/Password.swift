// The Revive Display password on the Mac side: kept in the login Keychain (one per iMac), answers to the iMac's
// challenge (HMAC-SHA256, so the password itself never travels), and the small password dialogs.
import AppKit
import CryptoKit
import Security
import ReviveStream

enum ReviveKeychain {
    static let service = Handover.isBridge ? "Wolf Display" : "Revive Display"

    static func get(_ imac: String) -> String? {
        if previewMode { return nil }               // the preview never touches the Keychain
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: imac, kSecReturnData as String: true]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func set(_ imac: String, _ password: String) {
        if previewMode { return }
        delete(imac)
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: imac, kSecValueData as String: Data(password.utf8),
                                kSecAttrLabel as String: "Revive Display password (\(imac))"]
        SecItemAdd(q as CFDictionary, nil)
    }

    /// Every saved password (one per iMac name ever used). Only for removing them all (Uninstall.swift): never to answer
    /// an iMac's challenge, which is answered with that iMac's own password only (check-auth-answers.sh looks for it).
    static func all() -> [(account: String, password: String)] {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecMatchLimit as String: kSecMatchLimitAll, kSecReturnAttributes as String: true,
                                kSecReturnData as String: true]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let items = out as? [[String: Any]] else { return [] }
        return items.compactMap { i in
            guard let a = i[kSecAttrAccount as String] as? String, let d = i[kSecValueData as String] as? Data,
                  let p = String(data: d, encoding: .utf8) else { return nil }
            return (a, p)
        }
    }

    static func delete(_ imac: String) {
        if previewMode { return }
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: imac]
        SecItemDelete(q as CFDictionary)
    }
}

/// The answer to the iMac's challenge: hex HMAC-SHA256(key: password, message: challenge).
func reviveAuthAnswer(password: String, challenge: String) -> String {
    let mac = HMAC<SHA256>.authenticationCode(for: Data(challenge.utf8), using: SymmetricKey(data: Data(password.utf8)))
    return mac.map { String(format: "%02x", $0) }.joined()
}

func hexUTF8(_ s: String) -> String { Data(s.utf8).map { String(format: "%02x", $0) }.joined() }

enum ReviveDialogs {
    /// Asks for the iMac's password (main thread). nil = cancelled.
    static func askPassword(imac: String, wrong: Bool) -> String? {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.icon = NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: nil)
        a.messageText = wrong ? L("Wrong password for %@", imac) : L("%@ has a Revive Display password", imac)
        a.informativeText = L("Enter it to use %@ as a display. It's kept in your Keychain, so this Mac asks only once.", imac)
        let f = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        a.accessoryView = f
        a.addButton(withTitle: L("Connect"))
        a.addButton(withTitle: L("Cancel"))
        // Quit is never out of reach, also while this dialog is open (Mike, 2026-12-18)
        a.addButton(withTitle: L("Quit Revive Display"))
        a.window.initialFirstResponder = f
        let r = a.runModal()
        if r == .alertThirdButtonReturn { DispatchQueue.main.async { NSApp.terminate(nil) }; return nil }
        guard r == .alertFirstButtonReturn, !f.stringValue.isEmpty else { return nil }
        return f.stringValue
    }

    /// New password, typed twice (main thread). "" = no password. nil = cancelled.
    static func newPassword(imac: String, hasOne: Bool) -> String? {
        NSApp.activate(ignoringOtherApps: true)
        while true {
            let a = NSAlert()
        a.icon = NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: nil)
            a.messageText = hasOne ? L("Change %@'s password", imac) : L("Set a password for %@", imac)
            a.informativeText = L("Only Macs that know it can use %@ as a display and open its drives. Leave both fields empty for no password.", imac)
            let f1 = NSSecureTextField(frame: NSRect(x: 0, y: 30, width: 240, height: 24))
            let f2 = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
            f1.placeholderString = L("New password")
            f2.placeholderString = L("Type it again")
            let v = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 54))
            v.addSubview(f1); v.addSubview(f2)
            a.accessoryView = v
            a.addButton(withTitle: hasOne ? L("Change") : L("Set"))
            a.addButton(withTitle: L("Cancel"))
            a.window.initialFirstResponder = f1
            guard a.runModal() == .alertFirstButtonReturn else { return nil }
            if f1.stringValue == f2.stringValue { return f1.stringValue }
            let e = NSAlert()
            e.messageText = L("The two passwords are different")
            e.runModal()
        }
    }

    /// AirPlay code: 4 digits, or "" for none (main thread). nil = cancelled.
    static func airPlayCode(imac: String) -> String? {
        NSApp.activate(ignoringOtherApps: true)
        while true {
            let a = NSAlert()
        a.icon = NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: nil)
            a.messageText = L("AirPlay code for %@", imac)
            a.informativeText = L("4 digits. An iPhone, iPad or Mac asks for it the first time it uses AirPlay to %@, then remembers it. Leave empty for no code.", imac)
            let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
            f.placeholderString = "1234"
            a.accessoryView = f
            a.addButton(withTitle: L("Set"))
            a.addButton(withTitle: L("Cancel"))
            a.window.initialFirstResponder = f
            guard a.runModal() == .alertFirstButtonReturn else { return nil }
            let s = f.stringValue.trimmingCharacters(in: .whitespaces)
            if s.isEmpty || (s.count == 4 && s.allSatisfy(\.isNumber)) { return s }
            let e = NSAlert()
            e.messageText = L("The AirPlay code must be 4 digits")
            e.runModal()
        }
    }

    /// One network the iMac can see (from its own scan).
    struct WifiNetwork { let name: String; let secured: Bool; let dBm: Int; let connected: Bool }

    /// Wi-Fi for the iMac: pick a network it can see (strongest first; the Mac's own preselected), type only
    /// the password; "Other…" for a hidden one (main thread). nil = cancelled.
    static func wifi(imac: String, networks: [WifiNetwork], macNetwork: String?) -> (ssid: String, password: String)? {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.icon = NSImage(systemSymbolName: "wifi", accessibilityDescription: nil)
        a.messageText = L("Wi-Fi for %@", imac)
        a.informativeText = L("%@ joins this network by itself from now on. The password is kept on %@ only.", imac, imac)
        let form = WifiForm(networks: networks, macNetwork: macNetwork)
        a.accessoryView = form.view
        a.addButton(withTitle: L("Join"))
        a.addButton(withTitle: L("Cancel"))
        a.window.initialFirstResponder = form.firstField
        guard a.runModal() == .alertFirstButtonReturn, let ssid = form.ssid, !ssid.isEmpty else { return nil }
        return (ssid, form.password.stringValue)
    }

    /// The network list + password field; the password only shows for networks that need one.
    final class WifiForm: NSObject {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 108))
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 82, width: 280, height: 26))
        let other = NSTextField(frame: NSRect(x: 0, y: 52, width: 280, height: 24))
        let secure = NSSecureTextField(frame: NSRect(x: 0, y: 22, width: 280, height: 24))
        let plain = NSTextField(frame: NSRect(x: 0, y: 22, width: 280, height: 24))
        let show = NSButton(checkboxWithTitle: L("Show password"), target: nil, action: nil)
        /// The password as typed (whichever field is showing).
        var password: NSTextField { plain.isHidden ? secure : plain }
        let networks: [WifiNetwork]
        var firstField: NSView { secure.isHidden && plain.isHidden ? popup : password }

        init(networks: [WifiNetwork], macNetwork: String?) {
            self.networks = networks
            super.init()
            for n in networks {
                let bars = n.dBm > -60 ? "▂▄▆█" : n.dBm > -70 ? "▂▄▆" : n.dBm > -80 ? "▂▄" : "▂"
                popup.addItem(withTitle: "\(n.name)   \(bars)\(n.secured ? "  🔒" : "")\(n.connected ? "  (now)" : "")")
            }
            if networks.isEmpty { popup.addItem(withTitle: L("No networks found")) ; popup.lastItem?.isEnabled = false }
            popup.menu?.addItem(.separator())
            popup.addItem(withTitle: L("Other…"))
            if let m = macNetwork, let i = networks.firstIndex(where: { $0.name == m }) { popup.selectItem(at: i) }
            popup.target = self
            popup.action = #selector(changed)
            other.placeholderString = L("Network name")
            plain.isHidden = true
            show.frame = NSRect(x: 0, y: 0, width: 280, height: 18)
            show.target = self
            show.action = #selector(toggleShow)
            view.addSubview(popup); view.addSubview(other); view.addSubview(secure); view.addSubview(plain); view.addSubview(show)
            changed()
        }

        var selected: WifiNetwork? {
            let i = popup.indexOfSelectedItem
            return i >= 0 && i < networks.count ? networks[i] : nil
        }
        var ssid: String? { selected?.name ?? other.stringValue.trimmingCharacters(in: .whitespaces) }

        @objc func changed() {
            let isOther = selected == nil
            other.isHidden = !isOther
            let needs = isOther || selected?.secured == true
            let showing = show.state == .on
            secure.isHidden = !needs || showing
            plain.isHidden = !needs || !showing
            show.isHidden = !needs
            for f in [secure, plain] as [NSTextField] {
                f.placeholderString = isOther ? L("Wi-Fi password (empty for an open network)") : L("Wi-Fi password")
            }
        }

        @objc func toggleShow() {
            if show.state == .on { plain.stringValue = secure.stringValue } else { secure.stringValue = plain.stringValue }
            changed()
            view.window?.makeFirstResponder(password)
        }
    }

    /// AirPlay password: any text, typed twice, with "Show password" (main thread). "" = none. nil = cancelled.
    static func airPlayPassword(imac: String) -> String? {
        NSApp.activate(ignoringOtherApps: true)
        while true {
            let a = NSAlert()
            a.icon = NSImage(systemSymbolName: "airplayvideo", accessibilityDescription: nil)
            a.messageText = L("AirPlay password for %@", imac)
            a.informativeText = L("iPhones, iPads and Macs ask for it the first time they use AirPlay to %@. Leave both fields empty for no password.", imac)
            let f1 = NSSecureTextField(frame: NSRect(x: 0, y: 52, width: 260, height: 24))
            let f2 = NSSecureTextField(frame: NSRect(x: 0, y: 22, width: 260, height: 24))
            let p1 = NSTextField(frame: f1.frame), p2 = NSTextField(frame: f2.frame)
            f1.placeholderString = L("Password"); f2.placeholderString = L("Type it again")
            p1.placeholderString = L("Password"); p2.placeholderString = L("Type it again")
            p1.isHidden = true; p2.isHidden = true
            let show = NSButton(checkboxWithTitle: L("Show password"), target: nil, action: nil)
            show.frame = NSRect(x: 0, y: 0, width: 260, height: 18)
            let toggler = ShowToggle(secure: [f1, f2], plain: [p1, p2], box: show)
            show.target = toggler; show.action = #selector(ShowToggle.toggle)
            let v = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 80))
            [f1, f2, p1, p2, show].forEach { v.addSubview($0) }
            a.accessoryView = v
            a.addButton(withTitle: L("Set")); a.addButton(withTitle: L("Cancel"))
            a.window.initialFirstResponder = f1
            guard a.runModal() == .alertFirstButtonReturn else { return nil }
            let (x, y) = toggler.values
            if x == y { _ = toggler; return x }
            let e = NSAlert(); e.messageText = L("The two passwords are different"); e.runModal()
        }
    }

    /// Show password: swaps secure and plain fields, keeping what was typed.
    final class ShowToggle: NSObject {
        let secure: [NSTextField], plain: [NSTextField], box: NSButton
        init(secure: [NSTextField], plain: [NSTextField], box: NSButton) { self.secure = secure; self.plain = plain; self.box = box }
        var values: (String, String) { box.state == .on ? (plain[0].stringValue, plain[1].stringValue) : (secure[0].stringValue, secure[1].stringValue) }
        @objc func toggle() {
            let on = box.state == .on
            for (s, p) in zip(secure, plain) {
                if on { p.stringValue = s.stringValue } else { s.stringValue = p.stringValue }
                s.isHidden = on; p.isHidden = !on
            }
        }
    }

    /// A question with OK and Cancel (main thread); true = OK.
    static func confirm(_ title: String, _ text: String = "", ok: String = L("OK")) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.icon = NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: nil)
        a.messageText = title
        a.informativeText = text
        a.addButton(withTitle: ok)
        a.addButton(withTitle: L("Cancel"))
        return a.runModal() == .alertFirstButtonReturn
    }

    /// A message the app shows by itself when a connection is refused ("only connects with a cable", "is being used by a
    /// Mac with a cable"), not an answer to something the user just chose. Mike, 2026-12-24: it popped up twice in a row, and
    /// it must be possible to switch it off. So: never the same one again within a minute or while one is open, a
    /// "Don't show this message again" box on it, and the switch Settings ▸ Show Connection Messages (default on).
    static let noticesKey = "ShowConnectionMessages"
    static var noticesOn: Bool { UserDefaults.standard.object(forKey: noticesKey) as? Bool ?? true }
    private static var noticeOpen = false
    private static var lastNotice: (String, Date)?
    static var onNoticesSwitched: (() -> Void)?
    static func notice(_ title: String, _ text: String = "") {
        guard noticesOn else { log("message not shown (Show Connection Messages is off): \(title)"); return }
        if noticeOpen { log("message not shown (one is open): \(title)"); return }
        if let l = lastNotice, l.0 == title, Date().timeIntervalSince(l.1) < 60 { log("message not shown again within a minute: \(title)"); return }
        noticeOpen = true; defer { noticeOpen = false }
        log("message shown: \(title)")
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.icon = NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: nil)
        a.messageText = title
        a.informativeText = text
        a.showsSuppressionButton = true            // macOS's own "Don't show this message again", in the user's language
        a.runModal()
        lastNotice = (title, Date())
        if a.suppressionButton?.state == .on {
            UserDefaults.standard.set(false, forKey: noticesKey)
            log("Show Connection Messages switched off from the message")
            onNoticesSwitched?()
        }
    }

    static func info(_ title: String, _ text: String = "") {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.icon = NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: nil)
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }
}
