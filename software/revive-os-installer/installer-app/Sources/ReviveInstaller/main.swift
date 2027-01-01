// Install Revive Display: the installer app (macOS 10.15+, Intel iMacs; an external drive can be made on any Mac).
// Pages: Welcome (this iMac's model) → Where (this iMac's disk next to macOS, or an external drive: USB stick,
// SD card, external disk) → Settings (name, Wi-Fi, display password, AirPlay password; all optional, so a user
// without cables can set it up beforehand) → Confirm (a box that must be ticked: backup + own responsibility) →
// Installing → Done.
// The work is done by install-reviveos (Contents/Resources/Payload) as root, after one administrator password.
// The app first copies the payload to its own temporary folder (root may not read the Downloads folder or a disk
// image) and passes the scripts themselves inside the authorized command, so nothing in a user-writable folder
// is ever run as root. Languages: <lang>.lproj/Localizable.strings, picked from the system language.
import AppKit

let accent = NSColor(srgbRed: 0x6e / 255.0, green: 0, blue: 1, alpha: 1)
let soft = NSColor(white: 0.72, alpha: 1)
let warn = NSColor(srgbRed: 1, green: 0.42, blue: 0.42, alpha: 1)
let payloadDir = Bundle.main.resourcePath! + "/Payload"
let logPath = "/Library/Logs/Revive Display Installer.log"
/// Preview (REVIVE_PREVIEW=1, or the app opened with --preview): every page works, nothing is written.
/// --preview-failed: the preview's install stops half way, to see the page of a stopped install. Nothing is installed
/// there either, but Send the Log to the Developer… really sends (after the click on Send): the way to try that path.
let previewFailed = CommandLine.arguments.contains("--preview-failed")
let preview = ProcessInfo.processInfo.environment["REVIVE_PREVIEW"] != nil || CommandLine.arguments.contains("--preview") || previewFailed
let previewDrive = Drive(id: "preview", name: "USB stick (example)", size: 64_000_000_000, bus: "USB")

func appVersion() -> String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }

/// Every sentence the user sees goes through L(): English is the key and the fallback.
func L(_ key: String, _ args: CVarArg...) -> String {
    let s = Bundle.main.localizedString(forKey: key, value: key, table: nil)
    return args.isEmpty ? s : String(format: s, arguments: args)
}

// MARK: this Mac

func sysctlString(_ name: String) -> String {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "" }
    var buf = [CChar](repeating: 0, count: size)
    guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return "" }
    return String(cString: buf)
}

/// In the preview on a Mac that isn't an iMac, the pages show what a 27" 5K iMac (2017) would see.
let realModel = sysctlString("hw.model")
let model = preview && !realModel.hasPrefix("iMac") ? "iMac18,3" : realModel
let isIntel = sysctlString("machdep.cpu.brand_string").contains("Intel")

/// 27" 5K iMacs get the 5K start-up settings; every other iMac the normal ones (same list as revive-model).
enum IMacKind { case fiveK, standard, notIMac }
let fiveKModels: Set = ["iMac15,1", "iMac17,1", "iMac18,3", "iMac19,1", "iMac20,1", "iMac20,2"]
let imacKind: IMacKind = fiveKModels.contains(model) ? .fiveK : (model.hasPrefix("iMac") ? .standard : .notIMac)

func modelName(_ m: String) -> String {
    let names: [String: (String, String)] = [
        "iMac13,1": ("21.5\"", "Late 2012"), "iMac13,2": ("27\"", "Late 2012"),
        "iMac14,1": ("21.5\"", "Late 2013"), "iMac14,2": ("27\"", "Late 2013"), "iMac14,3": ("21.5\"", "Late 2013"),
        "iMac14,4": ("21.5\"", "Mid 2014"), "iMac15,1": ("27\" Retina 5K", "Late 2014 / Mid 2015"),
        "iMac16,1": ("21.5\"", "Late 2015"), "iMac16,2": ("21.5\" Retina 4K", "Late 2015"),
        "iMac17,1": ("27\" Retina 5K", "Late 2015"), "iMac18,1": ("21.5\"", "2017"),
        "iMac18,2": ("21.5\" Retina 4K", "2017"), "iMac18,3": ("27\" Retina 5K", "2017"),
        "iMac19,1": ("27\" Retina 5K", "2019"), "iMac19,2": ("21.5\" Retina 4K", "2019"),
        "iMac20,1": ("27\" Retina 5K", "2020"), "iMac20,2": ("27\" Retina 5K", "2020"),
        "iMacPro1,1": ("iMac Pro", "2017"),
    ]
    if let n = names[m] { return m == "iMacPro1,1" ? "iMac Pro (\(n.1))" : "iMac \(n.0) (\(n.1))" }
    return m
}

func run(_ path: String, _ args: [String]) -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let out = Pipe()
    p.standardOutput = out
    p.standardError = out
    guard (try? p.run()) != nil else { return (-1, "") }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
}

func plist(_ path: String, _ args: [String]) -> [String: Any]? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let out = Pipe()
    p.standardOutput = out
    p.standardError = Pipe()
    guard (try? p.run()) != nil else { return nil }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
}

struct Drive: Equatable {
    let id: String, name: String, size: Int64, bus: String
    var label: String {
        let gb = ByteCountFormatter.string(fromByteCount: size, countStyle: .decimal)
        return "\(name) — \(gb)\(bus.isEmpty ? "" : ", " + bus)"
    }
}

/// External drives (USB, SD card, Thunderbolt…), without the one macOS runs from. Disk images are not listed.
func externalDrives() -> [Drive] {
    guard let list = plist("/usr/sbin/diskutil", ["list", "-plist", "external", "physical"]),
          let whole = list["WholeDisks"] as? [String] else { return [] }
    let rootDisk: String? = {
        guard let i = plist("/usr/sbin/diskutil", ["info", "-plist", "/"]) else { return nil }
        if let stores = i["APFSPhysicalStores"] as? [[String: Any]], let s = stores.first?["APFSPhysicalStore"] as? String,
           let si = plist("/usr/sbin/diskutil", ["info", "-plist", s]) { return si["ParentWholeDisk"] as? String }
        return i["ParentWholeDisk"] as? String
    }()
    return whole.compactMap { id in
        guard id != rootDisk, let i = plist("/usr/sbin/diskutil", ["info", "-plist", id]) else { return nil }
        let size = (i["TotalSize"] as? NSNumber ?? i["Size"] as? NSNumber)?.int64Value ?? 0
        let name = (i["MediaName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
        return Drive(id: id, name: name, size: size, bus: i["BusProtocol"] as? String ?? "")
    }
}

/// The Wi-Fi network this Mac is on (pre-filled; may be empty).
func currentWiFi() -> String {
    let (_, ports) = run("/usr/sbin/networksetup", ["-listallhardwareports"])
    let lines = ports.components(separatedBy: "\n")
    guard let i = lines.firstIndex(where: { $0.contains("Wi-Fi") || $0.contains("AirPort") }), i + 1 < lines.count else { return "" }
    let dev = lines[i + 1].replacingOccurrences(of: "Device: ", with: "").trimmingCharacters(in: .whitespaces)
    let (rc, out) = run("/usr/sbin/networksetup", ["-getairportnetwork", dev])
    guard rc == 0, let r = out.range(of: ": ") else { return "" }
    let ssid = out[r.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
    return ssid.contains("not associated") ? "" : ssid
}

func hex(_ s: String) -> String { s.utf8.map { String(format: "%02x", $0) }.joined() }

// MARK: small views

func label(_ s: String, size: CGFloat = 13, bold: Bool = false, color: NSColor = .white) -> NSTextField {
    let t = NSTextField(wrappingLabelWithString: s)
    t.font = bold ? .boldSystemFont(ofSize: size) : .systemFont(ofSize: size)
    t.textColor = color
    t.isSelectable = false
    t.preferredMaxLayoutWidth = 660
    return t
}

func vstack(_ views: [NSView], spacing: CGFloat = 10) -> NSStackView {
    let s = NSStackView(views: views)
    s.orientation = .vertical
    s.alignment = .leading
    s.spacing = spacing
    return s
}

/// A password field with a plain twin for "Show passwords".
final class Secret {
    let hidden = NSSecureTextField(), shown = NSTextField()
    var view: NSView
    init(_ placeholder: String) {
        for f in [hidden, shown] as [NSTextField] { f.placeholderString = placeholder; f.widthAnchor.constraint(equalToConstant: 300).isActive = true }
        shown.isHidden = true
        let s = NSStackView(views: [hidden, shown])
        s.orientation = .vertical
        s.alignment = .leading
        s.spacing = 0
        view = s
    }
    var value: String { shown.isHidden ? hidden.stringValue : shown.stringValue }
    func show(_ on: Bool) {
        if on { shown.stringValue = hidden.stringValue } else { hidden.stringValue = shown.stringValue }
        shown.isHidden = !on; hidden.isHidden = on
    }
}

// MARK: the installer

final class Installer: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 590),
                          styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
    let body = NSView()
    let back = NSButton(title: "", target: nil, action: nil)
    let next = NSButton(title: "", target: nil, action: nil)
    var steps: [NSTextField] = []
    var page = 0

    // Where
    var drives: [Drive] = []
    var target: String? = nil              // "internal" or a disk id
    var internalOK = false
    var internalReason = ""
    var driveTimer: Timer?
    // Settings
    let nameField = NSTextField()
    let wifiField = NSTextField()
    let wifiPass = Secret(L("Wi-Fi password"))
    let displayPass = Secret(L("optional"))
    let airplayPass = Secret(L("optional"))
    // Confirm
    let agree = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    // Install
    let bar = NSProgressIndicator()
    let stepText = label("")
    var statusPath = ""
    var workDir: URL?
    var pollTimer: Timer?
    var installing = false
    var result: (ok: Bool, reason: String, autostart: Bool)?
    /// The script couldn't put macOS's disk back completely after a failed install ("UNDO failed").
    var undoFailed = false
    /// "Send the Log to the Developer…" on the page of a stopped install: the key, the moving wheel and the words
    /// beside it (every state is said right there: sending, sent, or why not)
    let sendLogButton = NSButton(title: "", target: nil, action: nil)
    let sendLogWheel = NSProgressIndicator()
    let sendLogText = label("", size: 12, color: soft)
    /// The script's requests this app has taken on ("ASK <n> …"), and whether it is writing the system itself right now.
    var asked = Set<Int>()
    var appWriting = false
    // Remove (pages 10 choose, 11 removing, 12 done)
    var removing = false
    var removeTarget: String?               // "internal" (this iMac's disk + clean-up) or an external drive to erase
    var removeChoices: [(id: String, title: String, note: String)] = []
    var stepNames: [String] = []

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        window.title = L("Install Revive Display OS") + (preview ? " (Preview: nothing is installed)" : "")
        window.delegate = self
        window.backgroundColor = NSColor(white: 0.07, alpha: 1)
        let root = NSView()
        window.contentView = root

        // header: the Revive Display logo (the purple monitor), name + version, the steps
        let icon = NSImageView(image: NSImage(named: "Logo") ?? NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        let title = label("Revive Display", size: 22, bold: true)
        let sub = label(L("Installer, version %@", appVersion()), size: 12, color: soft)
        stepNames = [L("Welcome"), L("Where"), L("Settings"), L("Confirm"), L("Install")]
        steps = stepNames.enumerated().map { label("\($0.offset + 1)  \($0.element)", size: 12, color: soft) }
        let stepRow = NSStackView(views: steps)
        stepRow.spacing = 18
        for v in [icon, title, sub, stepRow, body, back, next] { v.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(v) }
        let line = NSBox()
        line.boxType = .custom; line.borderWidth = 0; line.fillColor = accent
        line.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(line)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 28),
            icon.topAnchor.constraint(equalTo: root.topAnchor, constant: 22),
            icon.widthAnchor.constraint(equalToConstant: 60), icon.heightAnchor.constraint(equalToConstant: 60),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 14),
            title.topAnchor.constraint(equalTo: root.topAnchor, constant: 24),
            sub.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            sub.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 2),
            line.leadingAnchor.constraint(equalTo: root.leadingAnchor), line.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            line.topAnchor.constraint(equalTo: icon.bottomAnchor, constant: 18), line.heightAnchor.constraint(equalToConstant: 2),
            body.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 40),
            body.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -40),
            stepRow.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 40),
            stepRow.topAnchor.constraint(equalTo: line.bottomAnchor, constant: 14),
            body.topAnchor.constraint(equalTo: stepRow.bottomAnchor, constant: 22),
            body.bottomAnchor.constraint(equalTo: next.topAnchor, constant: -16),
            next.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -28),
            next.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -22),
            next.widthAnchor.constraint(greaterThanOrEqualToConstant: 110),
            back.trailingAnchor.constraint(equalTo: next.leadingAnchor, constant: -10),
            back.centerYAnchor.constraint(equalTo: next.centerYAnchor),
            back.widthAnchor.constraint(greaterThanOrEqualToConstant: 110),
        ])
        back.bezelStyle = .rounded; next.bezelStyle = .rounded
        back.target = self; back.action = #selector(goBack)
        next.target = self; next.action = #selector(goNext)
        next.keyEquivalent = "\r"

        // this iMac's own name; on another Mac that only makes a stick, not that Mac's name (the Air's stick made the
        // iMac show up as "Macbook's MacBook Air", 2026-12-23)
        nameField.stringValue = imacKind != .notIMac ? (Host.current().localizedName ?? "iMac") : "iMac"
        wifiField.stringValue = currentWiFi()
        for f in [nameField, wifiField] { f.widthAnchor.constraint(equalToConstant: 300).isActive = true }
        wifiField.placeholderString = L("Wi-Fi network name")
        agree.title = ""
        agree.target = self; agree.action = #selector(agreeChanged)
        bar.isIndeterminate = false; bar.minValue = 0; bar.maxValue = 100
        bar.widthAnchor.constraint(equalToConstant: 520).isActive = true

        next.bezelColor = accent
        // REVIVE_TEST_PAGE=n (tests only): open page n directly; 5 = the done page (REVIVE_TEST_TARGET=internal|external)
        let env = ProcessInfo.processInfo.environment
        if let t = env["REVIVE_TEST_PAGE"], let n = Int(t) {
            if n == 5 { target = env["REVIVE_TEST_TARGET"] ?? "internal"; result = (true, "", false) }
            if n >= 3 && target == nil { target = env["REVIVE_TEST_TARGET"] ?? "internal" }
            show(n)
            if env["REVIVE_TEST_ROOT"] != nil && n == 3 { agree.state = .on; startInstall() }
        } else {
            show(0)
        }
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ a: NSApplication) -> Bool { true }
    /// ⌘Q during an install: the root script would go on unseen, and a restart in the middle leaves the disk half done.
    func applicationShouldTerminate(_ a: NSApplication) -> NSApplication.TerminateReply {
        installing && !windowShouldClose(window) ? .terminateCancel : .terminateNow
    }
    func windowShouldClose(_ w: NSWindow) -> Bool {
        if installing {
            let a = NSAlert()
            a.messageText = L("Revive Display is being installed")
            a.informativeText = L("Please wait until it is finished. Stopping now could leave the disk half done.")
            a.runModal()
            return false
        }
        return true
    }

    // MARK: pages

    func show(_ n: Int) {
        page = n
        body.subviews.forEach { $0.removeFromSuperview() }
        driveTimer?.invalidate(); driveTimer = nil
        // the steps: Install has five, Remove three
        let names = n >= 10 ? [L("Welcome"), L("Remove"), L("Done")] : stepNames
        let current = n >= 10 ? n - 9 : min(n, 4)
        for (i, s) in steps.enumerated() {
            s.isHidden = i >= names.count
            if i < names.count { s.stringValue = "\(i + 1)  \(names[i])" }
            s.textColor = i == current ? .white : soft
            s.font = i == current ? .boldSystemFont(ofSize: 12) : .systemFont(ofSize: 12)
        }
        back.isHidden = n == 0 || (n >= 4 && n != 10)
        back.title = L("Back")
        next.isEnabled = true
        let content: NSView
        switch n {
        case 0: content = welcomePage(); next.title = L("Continue")
        case 1: content = wherePage(); next.title = L("Continue")
        case 2: content = settingsPage(); next.title = L("Continue")
        case 3: content = confirmPage(); next.title = L("Install"); next.isEnabled = agree.state == .on
        case 4: content = installPage(); next.title = L("Install"); next.isEnabled = false
        case 10: content = removePage(); next.title = L("Remove"); next.isEnabled = removeTarget != nil
        case 11: content = installPage(); next.title = L("Remove"); next.isEnabled = false
        case 12: content = removedPage(); next.title = L("Quit")
        default: content = donePage(); next.title = L("Quit")
        }
        content.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            content.trailingAnchor.constraint(lessThanOrEqualTo: body.trailingAnchor),
            content.topAnchor.constraint(equalTo: body.topAnchor),
        ])
        if n == 1 { updateNext() }
    }

    @objc func goBack() {
        if page == 10 { removing = false; show(0); return }
        if page > 0 && page < 4 { show(page - 1) }
    }

    @objc func goNext() {
        switch page {
        case 0: show(1)
        case 1: show(2)
        case 2: show(3)
        case 3: startInstall()
        case 10: confirmRemove()
        default: NSApp.terminate(nil)
        }
    }

    func welcomePage() -> NSView {
        var v: [NSView] = [label(L("Revive Display turns this iMac into a display for your Mac or PC."), size: 17, bold: true)]
        switch imacKind {
        case .fiveK:
            v.append(label(L("This iMac: %@. It gets the 5K settings.", modelName(model)), color: accent.blended(withFraction: 0.45, of: .white) ?? .white))
        case .standard:
            v.append(label(L("This iMac: %@. It gets the settings for its screen.", modelName(model)), color: accent.blended(withFraction: 0.45, of: .white) ?? .white))
        case .notIMac:
            v.append(label(L("This Mac (%@) is not an iMac. You can still put Revive Display onto an external drive here and start an iMac from it.", model), color: warn))
        }
        v.append(label(L("The installer puts Revive Display either on this iMac's own disk, next to macOS (15 GB; macOS, your apps and your files stay as they are), or on an external drive: a USB stick, an SD card or an external disk.")))
        v.append(label(L("You can type the Wi-Fi and the passwords in beforehand, so the iMac is ready without an Ethernet cable.")))
        v.append(label(L("The Revive Display menu (the monitor icon in the menu bar) is added: Restart as Display, Check for Updates, Remove Revive Display.")))
        v.append(label(L("Everything can be undone: Remove Revive Display… in the menu deletes it and gives macOS the space back."), color: soft))
        let removeButton = NSButton(title: L("Remove Revive Display…"), target: self, action: #selector(openRemove))
        removeButton.bezelStyle = .rounded
        v.append(removeButton)
        v.append(label(L("Takes Revive Display off this iMac or off a drive, and cleans up everything it added."), size: 12, color: soft))
        let resetButton = NSButton(title: L("Reset Password and Pairing…"), target: self, action: #selector(resetPairing))
        resetButton.bezelStyle = .rounded
        v.append(resetButton)
        v.append(label(L("If you forgot the iMac's password, or paired computers can't connect any more: removes the password and the list of paired computers."), size: 12, color: soft))
        return vstack(v, spacing: 14)
    }

    func wherePage() -> NSView {
        if imacKind != .notIMac && isIntel {
            let (code, out) = run("/bin/bash", [payloadDir + "/install-reviveos", "--check", "--target", "internal"])
            internalOK = out.contains("checks OK")
            let lines = out.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            // never blank: the STOP line, else the last thing the check printed, else its exit code
            internalReason = lines.first { $0.hasPrefix("STOP: ") }.map { String($0.dropFirst(6)) }
                ?? lines.last.map { L("the disk check stopped (%@)", $0) }
                ?? L("the disk check stopped (code %@)", String(code))
        } else {
            internalOK = false
            internalReason = L("This Mac is not an Intel iMac.")
        }
        if preview { internalOK = true }
        if target == "internal" && !internalOK { target = nil }
        if target == nil && internalOK { target = "internal" }
        drives = externalDrives() + (preview ? [previewDrive] : [])
        let list = vstack([], spacing: 8)
        fillWhere(list)
        driveTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            guard let self else { return }
            let now = externalDrives() + (preview ? [previewDrive] : [])
            if now != self.drives { self.drives = now; self.fillWhere(list) }
        }
        return vstack([label(L("Where should Revive Display go?"), size: 17, bold: true), list], spacing: 16)
    }

    func fillWhere(_ list: NSStackView) {
        list.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let internalButton = NSButton(radioButtonWithTitle: L("This iMac's disk, next to macOS"), target: self, action: #selector(pick(_:)))
        internalButton.identifier = NSUserInterfaceItemIdentifier("internal")
        internalButton.isEnabled = internalOK
        internalButton.state = target == "internal" ? .on : .off
        list.addArrangedSubview(internalButton)
        list.addArrangedSubview(indent(label(internalOK ? L("Uses 15 GB of macOS's free space. macOS, your apps and your files stay as they are.")
                                                        : L("Not possible: %@", internalReason), size: 12, color: internalOK ? soft : warn)))
        // An older Revive Display is already on this iMac (an update that can't go through the app, a broken
        // install): one click removes it first, then this installer carries on (Mike, 2026-12-18)
        if !internalOK && internalReason.contains("already on this iMac") {
            let menuOnly = NSButton(title: L("Update only the menu in macOS"), target: self, action: #selector(updateMenu))
            menuOnly.bezelStyle = .rounded
            list.addArrangedSubview(indent(menuOnly))
            list.addArrangedSubview(indent(label(L("Revive Display itself stays as it is: it gets its updates from the Revive Display app on your Mac."), size: 12, color: soft)))
            let replace = NSButton(title: L("Remove the current version first…"), target: self, action: #selector(replaceInstalled))
            replace.bezelStyle = .rounded
            list.addArrangedSubview(indent(replace))
            list.addArrangedSubview(indent(label(L("Removes the installed Revive Display, then you can install this version. Your settings are typed in again in the next step."), size: 12, color: soft)))
        }
        list.addArrangedSubview(label(L("External drive (USB stick, SD card, external disk):"), bold: true))
        if drives.isEmpty {
            list.addArrangedSubview(indent(label(L("None found. Plug one in: it shows up here."), size: 12, color: soft)))
        }
        if let t = target, t != "internal", !drives.contains(where: { $0.id == t }) { target = internalOK ? "internal" : nil }
        for d in drives {
            let b = NSButton(radioButtonWithTitle: d.label, target: self, action: #selector(pick(_:)))
            b.identifier = NSUserInterfaceItemIdentifier(d.id)
            // sold as 16 GB, often a little less inside; it needs the same 15 GB as on the iMac's own disk
            b.isEnabled = d.size >= 15_000_000_000
            b.state = target == d.id ? .on : .off
            list.addArrangedSubview(b)
            list.addArrangedSubview(indent(label(b.isEnabled ? L("Everything on this drive is erased.") : L("Too small: Revive Display needs at least 16 GB."),
                                                 size: 12, color: warn)))
        }
        updateNext()
    }

    func indent(_ v: NSView) -> NSView {
        let s = NSStackView(views: [v])
        s.edgeInsets = NSEdgeInsets(top: 0, left: 22, bottom: 4, right: 0)
        return s
    }

    @objc func pick(_ b: NSButton) {
        target = b.identifier?.rawValue
        // radio buttons in a stack are not grouped by themselves
        if let s = b.superview as? NSStackView {
            for case let o as NSButton in s.arrangedSubviews where o !== b { o.state = .off }
        }
        updateNext()
    }

    func updateNext() { if page == 1 { next.isEnabled = target != nil } }

    func row(_ title: String, _ field: NSView, _ note: String) -> NSView {
        let t = label(title, bold: true)
        t.widthAnchor.constraint(equalToConstant: 170).isActive = true
        let r = NSStackView(views: [t, vstack([field, label(note, size: 11, color: soft)], spacing: 3)])
        r.alignment = .top
        r.spacing = 12
        return r
    }

    func settingsPage() -> NSView {
        let showBox = NSButton(checkboxWithTitle: L("Show passwords"), target: self, action: #selector(togglePasswords(_:)))
        return vstack([
            label(L("Settings (all optional, can be changed later)"), size: 17, bold: true),
            row(L("Name"), nameField, L("How the display shows up on your Macs and for AirPlay.")),
            row(L("Wi-Fi network"), wifiField, L("Leave empty to connect with an Ethernet cable or a Thunderbolt cable.")),
            row(L("Wi-Fi password"), wifiPass.view, " "),
            row(L("Display password"), displayPass.view, L("Asked once on each Mac that connects. Empty: no password.")),
            row(L("AirPlay password"), airplayPass.view, L("iPhones, iPads and Macs ask for it once. Empty: no password.")),
            showBox,
        ], spacing: 12)
    }

    @objc func togglePasswords(_ b: NSButton) { for s in [wifiPass, displayPass, airplayPass] { s.show(b.state == .on) } }

    func targetName() -> String {
        if target == "internal" { return L("this iMac's disk, next to macOS") }
        return drives.first { $0.id == target }?.label ?? (target ?? "")
    }

    func confirmPage() -> NSView {
        var v: [NSView] = [label(L("Ready to install"), size: 17, bold: true),
                           label(L("Revive Display %@ goes onto: %@", appVersion(), targetName()), bold: true)]
        if target != "internal" {
            v.append(label(L("Everything on this drive is erased."), bold: true, color: warn))
        } else {
            v.append(label(L("macOS gives 15 GB of its free space to Revive Display. This is done without deleting anything, but any change to a disk can go wrong (power cut, a failing disk, a damaged file system)."), color: soft))
        }
        if imacKind != .notIMac { v.append(label(L("Settings for: %@", modelName(model)), color: soft)) }
        let wifi = wifiField.stringValue.trimmingCharacters(in: .whitespaces)
        v.append(label(wifi.isEmpty ? L("Wi-Fi: none (Ethernet cable or Thunderbolt cable)") : L("Wi-Fi: %@", wifi), color: soft))
        v.append(label(L("Display password: %@   AirPlay password: %@", displayPass.value.isEmpty ? L("none") : L("set"),
                         airplayPass.value.isEmpty ? L("none") : L("set")), color: soft))
        let agreeText = label(L("I have backed up the data on this device and I agree that any data loss is my own responsibility."), size: 14, bold: true)
        agreeText.preferredMaxLayoutWidth = 560
        let row = NSStackView(views: [agree, agreeText])
        row.alignment = .top
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        let box = NSView()
        box.wantsLayer = true
        box.layer?.borderColor = accent.cgColor
        box.layer?.borderWidth = 2
        box.addSubview(row)
        NSLayoutConstraint.activate([
            box.widthAnchor.constraint(equalToConstant: 660),
            row.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(lessThanOrEqualTo: box.trailingAnchor, constant: -14),
            row.topAnchor.constraint(equalTo: box.topAnchor, constant: 14),
            row.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -14),
        ])
        v.append(box)
        v.append(label(L("No backup yet? Quit the installer, make a Time Machine backup, then start again."), size: 12, color: soft))
        return vstack(v, spacing: 12)
    }

    @objc func agreeChanged() { if page == 3 { next.isEnabled = agree.state == .on } }

    func installPage() -> NSView {
        bar.doubleValue = 0
        stepText.stringValue = L("Preparing…")
        return vstack([label(removing ? L("Removing Revive Display") : L("Installing Revive Display"), size: 17, bold: true), bar, stepText,
                       label(L("You'll be asked for an administrator password. Leave the iMac on until this is finished."), size: 12, color: soft)], spacing: 14)
    }

    func donePage() -> NSView {
        guard let r = result else { return NSView() }
        if !r.ok {
            let showLog = NSButton(title: L("Show the Log"), target: self, action: #selector(openLog))
            showLog.bezelStyle = .rounded
            var v: [NSView] = [label(L("Revive Display was not installed"), size: 17, bold: true, color: warn), label(r.reason)]
            if target == "internal" {
                v.append(undoFailed
                    ? label(L("macOS's disk could not be put back completely. Click Show the Log: the last lines say what to do."), bold: true, color: warn)
                    : label(L("macOS's disk was put back as it was."), color: soft))
            }
            sendLogButton.title = L("Send the Log to the Developer…")
            sendLogButton.bezelStyle = .rounded
            sendLogButton.target = self; sendLogButton.action = #selector(sendLog)
            sendLogWheel.style = .spinning; sendLogWheel.controlSize = .small
            sendLogWheel.isDisplayedWhenStopped = false
            let keys = NSStackView(views: [showLog, sendLogButton, sendLogWheel])
            keys.orientation = .horizontal; keys.spacing = 10
            v.append(keys)
            v.append(sendLogText)
            return vstack(v, spacing: 14)
        }
        if target == "menu" {
            return vstack([label(L("The Revive Display menu is updated"), size: 17, bold: true),
                           label(L("It's the monitor icon in the menu bar."))], spacing: 14)
        }
        var v: [NSView] = [label(L("Revive Display is installed"), size: 17, bold: true)]
        if target == "internal" {
            v.append(label(L("1. Click the monitor icon in the menu bar and choose Restart as Display.")))
            v.append(label(r.autostart ? L("2. The iMac starts Revive Display. If macOS starts instead, restart and hold the Option key, then pick Revive Display.")
                                       : L("2. When the iMac starts, hold the Option key until the start-up disks appear, then pick Revive Display (needed once).")))
            v.append(label(L("3. Revive Display finishes setting itself up. From then on this iMac starts Revive Display by itself.")))
        } else {
            v.append(label(L("1. The drive is ejected: unplug it and plug it into the iMac.")))
            v.append(label(L("2. Start the iMac and hold the Option key until the start-up disks appear, then pick Revive Display.")))
            v.append(label(L("3. Revive Display finishes setting itself up. From then on the iMac starts Revive Display by itself while the drive is plugged in.")))
        }
        v.append(label(L("Back to macOS: hold Option at start-up and pick macOS."), color: soft))
        v.append(label(L("To remove Revive Display: Revive Display menu ▸ Remove Revive Display…"), color: soft))
        return vstack(v, spacing: 12)
    }

    @objc func openLog() { NSWorkspace.shared.open(URL(fileURLWithPath: logPath)) }

    /// Send the Log to the Developer…: asks first (with a note field), then says every state beside the key.
    @objc func sendLog() {
        guard let note = SendLog.askNote() else { return }
        let about = SendLog.about(reason: result?.reason ?? "", target: target)
        // plain --preview never comes here (its install always ends well); --preview-failed sends for real
        sendLogButton.isEnabled = false
        sendLogWheel.startAnimation(nil)
        sendLogText.textColor = soft
        sendLogText.stringValue = L("Sending the log…")
        DispatchQueue.global(qos: .userInitiated).async {
            let zip = SendLog.makeZip(about: about)
            DispatchQueue.main.async {
                guard let zip = zip else { self.sendLogDone(L("The log couldn't be collected."), zip: nil); return }
                SendLog.upload(zip: zip, note: note, about: about) { why in self.sendLogDone(why, zip: zip) }
            }
        }
    }

    func sendLogDone(_ why: String?, zip: URL?) {
        sendLogWheel.stopAnimation(nil)
        if let why = why {
            // not sent: the key works again, and the file is shown so it can go another way
            sendLogButton.isEnabled = true
            sendLogText.textColor = warn
            var words = L("Couldn't send the log. %@", why)
            if let zip = zip {
                NSWorkspace.shared.activateFileViewerSelecting([zip])
                words += " " + L("The file \"%@\" is selected in Finder. You can send it to info@revivedisplay.com.", zip.lastPathComponent)
            }
            sendLogText.stringValue = words
        } else {
            if let zip = zip { try? FileManager.default.removeItem(at: zip) }
            sendLogText.textColor = soft
            sendLogText.stringValue = L("Log sent. Thank you! The developer will look into it.")
        }
    }

    // MARK: removing

    /// "Reset Pairing…": PAIRING_RESET=all into settings.txt on the REVIVE OS partition (reset-pairing, as root, one
    /// administrator password). The iMac clears its list of paired computers at its next start.
    @objc func resetPairing() {
        let a = NSAlert()
        a.messageText = L("Reset the password and pairing?")
        a.informativeText = L("The next time the iMac starts, its password is removed, the list of paired computers is cleared and Only Paired Computers May Connect is switched off. The iMac will accept every computer again until you set a new password. Nothing else changes.")
        a.addButton(withTitle: L("Reset")); a.addButton(withTitle: L("Cancel"))
        guard a.runModal() == .alertFirstButtonReturn else { return }
        var out = "reset preview"
        if !preview {
            let b64 = (try? Data(contentsOf: URL(fileURLWithPath: payloadDir + "/reset-pairing")).base64EncodedString()) ?? ""
            let sh = "T=$(mktemp -d /private/var/tmp/revive-reset.XXXXXX) || exit 1; echo \(b64) | /usr/bin/base64 -D > $T/reset-pairing; /bin/bash $T/reset-pairing; r=$?; rm -rf $T; exit $r"
            let source = "do shell script \"\(sh.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\" with administrator privileges"
            var err: NSDictionary?
            out = NSAppleScript(source: source)?.executeAndReturnError(&err).stringValue ?? ""
            if let err {
                if (err[NSAppleScript.errorNumber] as? Int) == -128 { return }       // cancelled at the password
                out = "none"
            }
        }
        let done = NSAlert()
        if out.contains("reset") {
            done.messageText = L("Password and pairing are reset")
            done.informativeText = L("Restart the iMac. When it starts, it has no password, the list of paired computers is empty and every computer can connect again. Set a new password in the Revive Display menu.")
        } else {
            done.messageText = L("Password and pairing were not reset")
            done.informativeText = L("No Revive Display disk was found. Plug in the drive Revive Display is on, or run the installer on the iMac itself, then try again.")
        }
        done.runModal()
    }

    @objc func openRemove() { removing = true; replacing = false; removeTarget = nil; show(10) }
    /// "Remove the current version first…": removal of this iMac's install, then straight back to the install steps.
    var replacing = false
    @objc func replaceInstalled() { removing = true; replacing = true; removeTarget = "internal"; show(10) }
    /// Only the menu app and the remover in macOS (install-reviveos --target menu); no disk is touched.
    @objc func updateMenu() { target = "menu"; startInstall() }
    @objc func installAfterRemove() { removing = false; replacing = false; result = nil; show(1) }

    func removePage() -> NSView {
        removeChoices = []
        let (_, out) = run("/bin/bash", [payloadDir + "/uninstall-reviveos", "--check"])
        let lines = out.components(separatedBy: "\n")
        if lines.contains("internal yes") || preview {
            removeChoices.append(("internal", L("This iMac's disk"),
                                  L("Revive Display and its partitions are deleted and macOS gets its space back. macOS, your apps and your files are not touched.")))
        }
        for l in lines where l.hasPrefix("drive ") {
            let p = l.split(separator: " ", maxSplits: 3).map(String.init)
            guard p.count >= 3 else { continue }
            let size = ByteCountFormatter.string(fromByteCount: Int64(p[2]) ?? 0, countStyle: .decimal)
            removeChoices.append((p[1], "\(p.count > 3 ? p[3] : p[1]) — \(size)",
                                  L("The drive is erased back to an empty drive (called Untitled). Everything on it is deleted.")))
        }
        if preview { removeChoices.append(("preview", "USB stick (example) — 64 GB", L("The drive is erased back to an empty drive (called Untitled). Everything on it is deleted."))) }
        if removeTarget != nil && !removeChoices.contains(where: { $0.id == removeTarget }) { removeTarget = nil }
        if removeTarget == nil { removeTarget = removeChoices.first?.id }
        var v: [NSView] = [label(L("Remove Revive Display"), size: 17, bold: true)]
        if removeChoices.isEmpty {
            v.append(label(L("No Revive Display found on this Mac's disk or on a plugged-in drive.")))
            v.append(label(L("Clean Up removes what may be left: the Revive Display menu, its settings and its files."), color: soft))
            removeTarget = "internal"
            next.title = L("Clean Up")
        } else {
            let list = vstack([], spacing: 8)
            for c in removeChoices {
                let b = NSButton(radioButtonWithTitle: c.title, target: self, action: #selector(pickRemove(_:)))
                b.identifier = NSUserInterfaceItemIdentifier(c.id)
                b.state = removeTarget == c.id ? .on : .off
                list.addArrangedSubview(b)
                list.addArrangedSubview(indent(label(c.note, size: 12, color: c.id == "internal" ? soft : warn)))
            }
            v.append(list)
        }
        v.append(label(L("Everything Revive Display added is cleaned up too: the Revive Display menu, its login item and settings, the start-up entries and its saved files."), size: 12, color: soft))
        return vstack(v, spacing: 14)
    }

    @objc func pickRemove(_ b: NSButton) {
        removeTarget = b.identifier?.rawValue
        if let s = b.superview as? NSStackView { for case let o as NSButton in s.arrangedSubviews where o !== b { o.state = .off } }
        next.isEnabled = removeTarget != nil
    }

    func confirmRemove() {
        guard let t = removeTarget else { return }
        let a = NSAlert()
        a.alertStyle = .warning
        if t == "internal" {
            a.messageText = L("Remove Revive Display from this iMac?")
            a.informativeText = L("Revive Display and its partitions are deleted and macOS gets its space back. macOS, your apps and your files are not touched.")
        } else {
            a.messageText = L("Erase %@?", removeChoices.first { $0.id == t }?.title ?? t)
            a.informativeText = L("The drive is erased back to an empty drive (called Untitled). Everything on it is deleted.")
        }
        a.addButton(withTitle: L("Remove")); a.addButton(withTitle: L("Cancel"))
        guard a.runModal() == .alertFirstButtonReturn else { return }
        installing = true
        show(11)
        if preview {
            let steps = t == "internal" ? [(5, "checking"), (30, "partitions"), (60, "space"), (80, "cleanup"), (100, "done")]
                                        : [(5, "checking"), (30, "erasing"), (80, "cleanup"), (100, "done")]
            for (i, st) in steps.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8 * Double(i + 1)) {
                    self.applyStep(st.0, st.1)
                    if st.0 == 100 { self.finish(ok: true, reason: "", autostart: false) }
                }
            }
            return
        }
        stepText.stringValue = L("Waiting for the administrator password…")
        func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let b64 = (try? Data(contentsOf: URL(fileURLWithPath: payloadDir + "/uninstall-reviveos")).base64EncodedString()) ?? ""
        let erase = t == "internal" ? "" : " --erase \(q(t))"
        let sh = """
        umask 022; T=$(mktemp -d /private/var/tmp/revive-remove.XXXXXX) || exit 1; \
        echo \(b64) | /usr/bin/base64 -D > $T/uninstall-reviveos; chmod 755 $T $T/uninstall-reviveos; \
        : > $T/status.txt; chmod 644 $T/status.txt; \
        ( /bin/bash $T/uninstall-reviveos --status $T/status.txt\(erase); sleep 30; rm -rf $T ) </dev/null >/dev/null 2>&1 & echo $T
        """
        runCommand(sh, back: 10)
    }

    /// Runs a command as root (one administrator password), then follows its status file.
    func runCommand(_ sh: String, back: Int) {
        let source = "do shell script \"\(sh.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\" with administrator privileges"
        var err: NSDictionary?
        let out = NSAppleScript(source: source)?.executeAndReturnError(&err).stringValue ?? ""
        if let err {
            installing = false
            if (err[NSAppleScript.errorNumber] as? Int) == -128 { show(back); return }
            finish(ok: false, reason: "\(err[NSAppleScript.errorMessage] ?? err)", autostart: false)
            return
        }
        statusPath = out.trimmingCharacters(in: .whitespacesAndNewlines) + "/status.txt"
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.poll() }
    }

    func removedPage() -> NSView {
        guard let r = result else { return NSView() }
        if !r.ok {
            let showLog = NSButton(title: L("Show the Log"), target: self, action: #selector(openLog))
            showLog.bezelStyle = .rounded
            return vstack([label(L("Revive Display was not removed"), size: 17, bold: true, color: warn), label(r.reason), showLog], spacing: 14)
        }
        var v: [NSView] = [label(L("Revive Display is removed"), size: 17, bold: true)]
        if removeTarget == "internal" {
            v.append(label(L("Everything it added is cleaned up. macOS, your apps and your files were not touched.")))
            if replacing {
                let go = NSButton(title: L("Install the New Version"), target: self, action: #selector(installAfterRemove))
                go.bezelStyle = .rounded
                go.keyEquivalent = "\r"
                v.append(go)
            } else {
                v.append(label(L("This iMac starts macOS as before."), color: soft))
            }
        } else {
            v.append(label(L("The drive is empty now and called Untitled. Everything Revive Display added to this Mac is cleaned up too.")))
        }
        return vstack(v, spacing: 12)
    }

    // MARK: installing

    func startInstall() {
        guard let target else { return }
        installing = true
        show(4)
        if preview {     // the progress bar and its steps, then the Done page; nothing is copied or written
            let steps = [(2, "checking"), (5, "partitioning"), (40, "writing"), (60, "writing"), (85, "writing"), (86, "checking"),
                         (90, "startup"), (95, "app"), (100, "done")]
            for (i, st) in steps.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8 * Double(i + 1)) {
                    self.statusPath = ""
                    if previewFailed && self.result != nil { return }        // stopped: no further steps
                    self.applyStep(st.0, st.1)
                    if previewFailed && st.0 == 40 {
                        self.finish(ok: false, reason: "the check could not finish (an example: nothing was installed or changed)", autostart: false)
                        return
                    }
                    if st.0 == 100 { self.finish(ok: true, reason: "", autostart: false) }
                }
            }
            return
        }
        let wifi = wifiField.stringValue.trimmingCharacters(in: .whitespaces)
        let name = nameField.stringValue.trimmingCharacters(in: .whitespaces)
        let disp = displayPass.value, air = airplayPass.value, wpw = wifiPass.value
        DispatchQueue.global(qos: .userInitiated).async {
            // 1. the payload into a folder root may read (copying ~1 GB takes a moment)
            let fm = FileManager.default
            let work = fm.temporaryDirectory.appendingPathComponent("Revive Display Installer \(UUID().uuidString)")
            do {
                try fm.copyItem(at: URL(fileURLWithPath: payloadDir), to: work)
                // 2. the settings: Wi-Fi as the stick's wifi.txt; the rest hex-encoded (applied, then deleted, on the first start)
                if !wifi.isEmpty {
                    try "# Revive Display Wi-Fi (from the installer)\nSSID=\(wifi)\nPASSWORD=\(wpw)\n".write(to: work.appendingPathComponent("wifi.txt"), atomically: true, encoding: .utf8)
                }
                var s = "# Revive Display settings from the installer: applied on the first start, then deleted\n"
                if !name.isEmpty { s += "NAME=\(hex(name))\n" }
                if !disp.isEmpty { s += "DISPLAY_PASSWORD=\(hex(disp))\n" }
                if !air.isEmpty { s += "AIRPLAY_PASSWORD=\(hex(air))\n" }
                try s.write(to: work.appendingPathComponent("settings.txt"), atomically: true, encoding: .utf8)
            } catch {
                DispatchQueue.main.async { self.finish(ok: false, reason: error.localizedDescription, autostart: false) }
                return
            }
            DispatchQueue.main.async { self.runAsRoot(work: work, target: target) }
        }
    }

    func runAsRoot(work: URL, target: String) {
        workDir = work
        stepText.stringValue = L("Waiting for the administrator password…")
        // The scripts travel inside the command (base64), into a folder only root can write: nothing the user's
        // account could swap is run as root. The status file is readable for this app.
        func b64(_ f: String) -> String { (try? Data(contentsOf: URL(fileURLWithPath: payloadDir + "/" + f)).base64EncodedString()) ?? "" }
        func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        // the external drive as chosen here: the script erases nothing else under that number (a drive swapped since)
        let expect = drives.first { $0.id == target }.map { " --expect-size \($0.size) --expect-name \(q($0.name))" } ?? ""
        asked.removeAll(); appWriting = false; undoFailed = false
        sendLogButton.isEnabled = true; sendLogText.stringValue = ""        // a new try: nothing sent for it yet
        let sh = """
        umask 022; T=$(mktemp -d /private/var/tmp/revive-install.XXXXXX) || exit 1; \
        echo \(b64("install-reviveos")) | /usr/bin/base64 -D > $T/install-reviveos; \
        echo \(b64("uninstall-reviveos")) | /usr/bin/base64 -D > $T/uninstall-reviveos; \
        chmod 755 $T $T/install-reviveos $T/uninstall-reviveos; : > $T/status.txt; chmod 644 $T/status.txt; \
        ( /bin/bash $T/install-reviveos --payload \(q(work.path)) --target \(q(target)) --status $T/status.txt --uninstaller $T/uninstall-reviveos --app-writes\(expect); \
          sleep 30; rm -rf $T ) </dev/null >/dev/null 2>&1 & echo $T
        """
        // REVIVE_TEST_ROOT=DIR (tests only): no administrator rights, every macOS path under DIR (REVIVEOS_TEST_ROOT)
        let testRoot = ProcessInfo.processInfo.environment["REVIVE_TEST_ROOT"]
        let cmd = testRoot.map { "export REVIVEOS_TEST_ROOT=\(q($0)); " + sh.replacingOccurrences(of: "/private/var/tmp/", with: "${TMPDIR:-/tmp/}") } ?? sh
        let admin = testRoot == nil ? " with administrator privileges" : ""
        let source = "do shell script \"\(cmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\"" + admin
        var err: NSDictionary?
        let out = NSAppleScript(source: source)?.executeAndReturnError(&err).stringValue ?? ""
        if let err {
            let cancelled = (err[NSAppleScript.errorNumber] as? Int) == -128
            try? FileManager.default.removeItem(at: work)
            installing = false
            if cancelled { show(3); return }
            finish(ok: false, reason: "\(err[NSAppleScript.errorMessage] ?? err)", autostart: false)
            return
        }
        statusPath = out.trimmingCharacters(in: .whitespacesAndNewlines) + "/status.txt"
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.poll() }
    }

    func poll() {
        guard let text = try? String(contentsOfFile: statusPath, encoding: .utf8) else { return }
        var autostart = false
        for line in text.components(separatedBy: "\n") {
            let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
            guard let kind = parts.first else { continue }
            switch kind {
            case "STEP":
                if parts.count > 2, let p = Int(parts[1]), !appWriting { applyStep(p, parts[2]) }
            case "ASK":
                if parts.count > 2, let n = Int(parts[1]) { ask(n, parts[2]) }
            case "UNDO": undoFailed = parts.count > 1 && parts[1] == "failed"
            case "AUTOSTART": autostart = parts.count > 1 && parts[1] == "yes"
            case "DONE": finish(ok: true, reason: "", autostart: autostart); return
            case "FAILED": finish(ok: false, reason: parts.dropFirst().joined(separator: " "), autostart: false); return
            default: break
            }
        }
    }

    /// The root script asks this app to do something with the drive that macOS refuses the script (RawDrive.swift).
    /// The answer, OK or FAIL …, goes into reply-<n> in the payload folder.
    func ask(_ n: Int, _ rest: String) {
        guard !asked.contains(n), let work = workDir else { return }
        asked.insert(n)
        let p = rest.split(separator: " ", maxSplits: 1).map(String.init)
        let verb = p.first ?? "", arg = p.count > 1 ? p[1] : ""
        if verb == "WRITE" { appWriting = true; applyStep(40, "writing") }
        DispatchQueue.global(qos: .userInitiated).async {
            let answer: String
            switch verb {
            case "CHECK": answer = RawDrive.check(arg)
            case "WRITE":
                answer = RawDrive.write(image: work.appendingPathComponent("root.img").path, to: arg) { pc in
                    DispatchQueue.main.async { if self.appWriting { self.applyStep(Int(pc), "writing") } }
                }
            case "COPY": answer = RawDrive.copyTree(from: work.appendingPathComponent("stage").path, to: arg)
            default: answer = "FAIL unknown request"
            }
            DispatchQueue.main.async {
                if verb == "WRITE" { self.appWriting = false }
                try? answer.write(to: work.appendingPathComponent("reply-\(n)"), atomically: true, encoding: .utf8)
            }
        }
    }

    func applyStep(_ p: Int, _ word: String) {
        bar.doubleValue = Double(p)
        let words: [String: String] = [
            "checking": L("Checking…"), "partitioning": L("Making room…"), "writing": L("Writing Revive Display…"),
            "startup": L("Adding the start-up files and your settings…"), "app": L("Adding the Revive Display menu…"), "done": L("Done."),
            "erasing": L("Erasing the drive…"), "partitions": L("Deleting the Revive Display partitions…"),
            "space": L("Giving macOS its space back…"), "cleanup": L("Cleaning up…"),
        ]
        stepText.stringValue = p == 86 ? L("Checking what was written…") : (words[word] ?? word)
    }

    func finish(ok: Bool, reason: String, autostart: Bool) {
        pollTimer?.invalidate(); pollTimer = nil
        if let w = workDir { try? FileManager.default.removeItem(at: w) }
        installing = false
        result = (ok, reason, autostart)
        show(removing ? 12 : 5)
    }
}

let app = NSApplication.shared
let delegate = Installer()
app.delegate = delegate
app.setActivationPolicy(.regular)
// a minimal menu bar (Quit, Edit for copy/paste in the fields)
let mainMenu = NSMenu()
let appItem = NSMenuItem(); mainMenu.addItem(appItem)
let appMenu = NSMenu()
appMenu.addItem(withTitle: L("Quit Installer"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
appItem.submenu = appMenu
let editItem = NSMenuItem(); mainMenu.addItem(editItem)
let editMenu = NSMenu(title: L("Edit"))
editMenu.addItem(withTitle: L("Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
editMenu.addItem(withTitle: L("Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
editMenu.addItem(withTitle: L("Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
editMenu.addItem(withTitle: L("Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
editItem.submenu = editMenu
app.mainMenu = mainMenu
app.run()
