// The iMac (by its name) in the menu bar: brightness slider for the iMac's screen (Revive Display revive-control, TCP 47840).
import AppKit
import CoreImage
import CoreWLAN
import CryptoKit
import Network
import ServiceManagement
import ReviveStream

final class MenuBar: NSObject {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let slider = NSSlider(value: 100, minValue: 0, maxValue: 100, target: nil, action: nil)
    /// Volume ▸ the iMac's speaker level (revive-setting volume on the iMac): one level for every source (this app,
    /// HDMI, AirPlay). Greyed out until the iMac reports it (older iMac systems don't have it).
    private let volumeSlider = NSSlider(value: 100, minValue: 0, maxValue: 100, target: nil, action: nil)
    private var pendingVolume: Int?
    private let q = DispatchQueue(label: "revive.display.control")
    private let host: String?
    private var conn: NWConnection?
    private var pending: Int?
    /// Called with the iMac's drive list (answers to "disks"), every 3 s while connected.
    var onDisks: (([String]) -> Void)?
    private var poll: DispatchSourceTimer?
    private var incoming = Data()
    private var sending = false
    /// "sleep" / "wake" for the iMac's screen, sent as soon as the connection allows (also after a reconnect).
    private var screenCmd: String?
    /// Other lines for the iMac (password answers, settings), sent before anything else.
    private var outbox: [String] = []
    private var imacName: String
    private let linkItem = NSMenuItem(title: L("Looking for the iMac…"), action: nil, keyEquivalent: "")
    /// Encrypted / Not encrypted (docs/plan-encryption.md, Encryption.swift): under the iMac's name, hidden until a connection says.
    private let securityItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let forgetKeyItem = NSMenuItem(title: L("Forget the Saved Key…"), action: nil, keyEquivalent: "")
    private let titleItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private var linkKind = ""
    private var delayMs: Double?
    private var fpsNow: Double?          // pictures a second this Mac sent in the last 5 s (shown beside the delay)
    /// The iMac's address on the picture's link (set by the stream); the controls connect there.
    private var linkAddress: String?
    private let passwordItem = NSMenuItem(title: L("Set iMac Password…"), action: nil, keyEquivalent: "")
    private let pinItem = NSMenuItem(title: L("Set AirPlay Code…"), action: nil, keyEquivalent: "")
    private let airPwItem = NSMenuItem(title: L("Set AirPlay Password…"), action: nil, keyEquivalent: "")
    private let wifiItem = NSMenuItem(title: L("iMac Wi-Fi…"), action: nil, keyEquivalent: "")
    private var wifiNow: String?
    /// "joining…" gives up after 60 s: the answer can get lost when the iMac leaves the network we talk over.
    private var wifiJoinTimeout: DispatchWorkItem?
    private var hasPassword = false
    /// Optional pairing (docs/plan-pairing.md): the iMac's "Paired Computers" submenu and its answers.
    private let pairMenuItem = NSMenuItem(title: L("Paired Computers"), action: nil, keyEquivalent: "")
    /// Connection Security: Only with a cable / Anyone on my Wi-Fi (the iMac's "network no|yes").
    private let networkItem = NSMenuItem(title: L("Connection Security"), action: nil, keyEquivalent: "")
    private let cableOnlyItem = NSMenuItem(title: L("Only with a cable"), action: nil, keyEquivalent: "")
    private let wifiOkItem = NSMenuItem(title: L("Anyone on my Wi-Fi"), action: nil, keyEquivalent: "")
    private var networkAnswer: String?
    private let headingItem = NSMenuItem(title: L("Extra protection (off by default)"), action: nil, keyEquivalent: "")
    private let onlyPairedItem = NSMenuItem(title: L("Only Paired Computers May Connect"), action: nil, keyEquivalent: "")
    private let firewallItem = NSMenuItem(title: L("Block Everything Else (Firewall)"), action: nil, keyEquivalent: "")
    /// "Display only": the iMac as a plain Thunderbolt screen, no app needed. Shown only when the iMac offers it ("tbdisplay on|off").
    private let tbDisplayItem = NSMenuItem(title: L("Thunderbolt Display"), action: nil, keyEquivalent: "")
    /// The iMac gives its drives, camera and microphones only to a Mac on a direct Thunderbolt or Ethernet cable (Mike,
    /// 2026-12-24) and says in its welcome whether this connection is one ("cable yes" / "cable no"; an older iMac says
    /// nothing = nil). While it is "no", the Drives and the Sound & Camera menus say why nothing shows up.
    private var onDirectCable: Bool?
    private let cableHintSound = NSMenuItem(title: L("Drives, camera and microphones need a Thunderbolt or Ethernet cable straight to the iMac"), action: nil, keyEquivalent: "")
    private let connectAtLoginItem = NSMenuItem(title: L("Connect at Login"), action: nil, keyEquivalent: "")
    private let noticesItem = NSMenuItem(title: L("Show Connection Messages"), action: nil, keyEquivalent: "")
    private var pairedList: PairedList?
    private var pairAnswered = false          // answer the iMac's key challenge once per connection (a refusal sends a new one)
    private var pairRefusedShown = false
    /// This app shows its picture on the iMac: from now on the iMac no longer answers to its earlier service names (it does
    /// until then, so apps up to 0.59 still find it). Not while the version before may have to come back (Handover).
    func hello() {
        guard !Handover.isBridge, !FileManager.default.fileExists(atPath: Handover.aside) else { return }
        q.async { if self.authed { self.send("hello \(Updater.appVersion)") } else { self.outbox.append("hello \(Updater.appVersion)") } }
    }
    /// Closes the menu if it is open (macOS's password window can't be typed into while a menu holds the keyboard).
    func closeMenu() { item.menu?.cancelTrackingWithoutAnimation() }
    var menuIsOpen: Bool { item.button?.isHighlighted == true }
    private var authed = false
    /// The iMac answers this app (its password is right, or it has none).
    var isAuthed: Bool { q.sync { authed } }
    /// The iMac asked for its password while this Mac was in standby: ask when the user connects (askPasswordIfNeeded).
    private var pendingChallenge = false
    private var standbyAuthLogged = false
    /// Connecting now: if the iMac is still waiting for the password, start over on the settings connection so it
    /// asks again (and the dialog shows) now that the user wants it.
    func askPasswordIfNeeded() {
        q.async {
            guard self.pendingChallenge, !self.authed, let c = self.conn else { return }
            self.pendingChallenge = false
            self.standbyAuthLogged = false
            self.retry(c)
        }
    }
    private var wifiScanAsked = false   // a "wifi networks" reply nobody asked for opens no password dialog
    /// The password being tried (saved in the Keychain once the iMac says "auth ok"), and whether the last try failed.
    private var tryingPassword: String?
    /// The saved password to try silently before asking: this iMac's own, and only that one (answering with every saved
    /// password let a fake "iMac" collect them all, security audit 2026-12-15). nil = not built yet.
    private var candidates: [String]?
    private var userTyped = false
    private var lastTryFailed = false
    private var newPasswordPending: String?
    private let sleepItem = NSMenuItem(title: L("Sleep iMac Display"), action: nil, keyEquivalent: "")
    private let clamItem = NSMenuItem(title: L("Clamshell Mode"), action: nil, keyEquivalent: "")
    private var imacAsleep = false
    /// "Sleep iMac Display" is on (or the Mac locked and put it to sleep): an empty stream is expected then.
    var iMacScreenAsleep: Bool { imacAsleep }
    var onConnectionModeChanged: (() -> Void)?
    var onDrivesSwitched: ((Bool) -> Void)?
    /// Called (off the main thread) before this app restarts or updates the iMac: ejects its drives.
    var beforeIMacGoesAway: (() -> Void)?
    var onConnectNow: (() -> Void)?
    private let connectNowItem = NSMenuItem(title: L("Connect Now"), action: nil, keyEquivalent: "")
    /// Connected: disconnect and stay in standby (⌘⌥F1, Connect Now or a key on the iMac connects again). Quit ends
    /// the app for real; before this item there was no way to just disconnect (Mike, 2026-12-18).
    private let disconnectItem = NSMenuItem(title: L("Disconnect"), action: nil, keyEquivalent: "")
    var onDisconnect: (() -> Void)?
    private var standby = false
    private var modeItems: [NSMenuItem] = []
    /// Picture ▸ Network / HDMI: asks the app to switch (main.swift).
    var onPictureSource: ((PictureSource) -> Void)?
    private var sourceItems: [PictureSource: NSMenuItem] = [:]
    private let automaticItem = NSMenuItem(title: L("Automatic (Best Available)"), action: nil, keyEquivalent: "")
    /// For AutoPicture: which link the picture is on ("Thunderbolt", "Ethernet", "Wi-Fi") and its delay.
    var currentLinkKind: String { linkKind }
    var currentDelayMs: Double? { delayMs }
    private let hdmiModeMenu = HDMIModeMenu()
    private let drivesItem = NSMenuItem(title: L("Open the iMac's Drives on This Mac"), action: nil, keyEquivalent: "")
    private let drivesMenu = NSMenu()
    private let imacMenuItem = NSMenuItem(title: L("iMac"), action: nil, keyEquivalent: "")
    private let renameItem = NSMenuItem(title: L("Rename iMac…"), action: nil, keyEquivalent: "")
    // Which system the iMac starts (revive-boot on the iMac): Revive Display by itself, or macOS for one start
    private let autoBootItem = NSMenuItem(title: L("Start Revive Display Automatically"), action: nil, keyEquivalent: "")
    private let macOSItem = NSMenuItem(title: L("Restart iMac into macOS…"), action: nil, keyEquivalent: "")
    private let shutdownItem = NSMenuItem(title: L("Shut Down iMac…"), action: nil, keyEquivalent: "")
    private let restartItem = NSMenuItem(title: L("Restart iMac…"), action: nil, keyEquivalent: "")
    private var driveNames: [String] = []
    /// Sound & Camera ▸ switches on the iMac (revive-setting): key → menu item
    private var switchItems: [String: NSMenuItem] = [:]
    /// Clamshell mode switched on by this app (pmset disablesleep 1): switched back off when the app quits.
    private(set) var clamshellOn = false

    init(name: String, host: String?) {
        self.host = host
        self.imacName = name
        super.init()
        // An iMac symbol (narrower than text, so it fits next to the notch); the name is in the tooltip.
        if let icon = NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: "Revive Display: \(name)") {
            icon.isTemplate = true
            item.button?.image = icon
        } else {
            item.button?.title = name
        }
        item.button?.toolTip = L("Revive Display: %@", name)
        if previewMode { item.button?.title = " Preview"; item.button?.imagePosition = .imageLeading }
        let menu = NSMenu()
        // an update that is running: first in the menu, with its bar (hidden otherwise)
        upProgressItem.view = upProgressView
        upProgressItem.isHidden = true
        menu.addItem(upProgressItem)
        linkItem.isEnabled = false
        menu.addItem(linkItem)
        securityItem.isEnabled = false
        securityItem.isHidden = true
        menu.addItem(securityItem)
        SecureLinks.shared.onNotice = { [weak self] name, notice in self?.showSecurity(name, notice) }
        connectNowItem.target = self
        connectNowItem.action = #selector(connectNow)
        connectNowItem.isHidden = true
        menu.addItem(connectNowItem)
        disconnectItem.target = self
        disconnectItem.action = #selector(disconnect)
        menu.addItem(disconnectItem)
        menu.addItem(.separator())
        // Brightness and Volume, each a label over its slider (Mike, 2026-12-19: Volume under Brightness)
        titleItem.title = L("Brightness")
        titleItem.isEnabled = false
        menu.addItem(titleItem)
        slider.target = self
        slider.action = #selector(changed)
        slider.isContinuous = true
        menu.addItem(Self.sliderItem(slider))
        let volTitle = NSMenuItem(title: L("Volume"), action: nil, keyEquivalent: "")
        volTitle.isEnabled = false
        menu.addItem(volTitle)
        volumeSlider.target = self
        volumeSlider.action = #selector(volumeChanged)
        volumeSlider.isContinuous = true
        volumeSlider.isEnabled = false
        volumeSlider.toolTip = L("The iMac's speakers, for every picture: this app, HDMI and AirPlay.")
        menu.addItem(Self.sliderItem(volumeSlider))
        menu.addItem(.separator())
        sleepItem.target = self
        sleepItem.action = #selector(toggleSleep)
        menu.addItem(sleepItem)

        // Connection ▸ one list: Automatic, or one link chosen by hand (Thunderbolt, Ethernet cable, Wi-Fi, HDMI).
        // Before 2026-12-19 this was two menus, Picture and Connection, each with its own "Automatic".
        let conn = NSMenu()
        automaticItem.target = self
        automaticItem.action = #selector(pickAutomatic)
        automaticItem.toolTip = L("Picks the best connection by itself: Thunderbolt, Ethernet cable, Wi-Fi, then HDMI.")
        conn.addItem(automaticItem)
        conn.addItem(.separator())
        for (m, title) in [(ConnectionMode.thunderbolt, L("Thunderbolt")), (.cable, L("Ethernet Cable")), (.wifi, L("Wi-Fi"))] {
            let i = NSMenuItem(title: title, action: #selector(pickLink(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = m.rawValue
            modeItems.append(i)
            conn.addItem(i)
        }
        let hdmiItem = NSMenuItem(title: L("HDMI (Capture Card)"), action: #selector(pickSource(_:)), keyEquivalent: "")
        hdmiItem.target = self
        hdmiItem.representedObject = PictureSource.hdmi.rawValue
        sourceItems[.hdmi] = hdmiItem
        conn.addItem(hdmiItem)
        conn.addItem(.separator())
        let autoItem = NSMenuItem(title: L("Switch to Network When the Cable Is Plugged In"), action: #selector(toggleAutoSwitch(_:)), keyEquivalent: "")
        autoItem.target = self
        autoItem.state = CableWatcher.enabled ? .on : .off
        autoItem.toolTip = L("While HDMI is the picture, plugging in the Ethernet or Thunderbolt cable to the iMac switches to the network picture by itself.")
        conn.addItem(autoItem)
        let hdmiModes = NSMenu()
        hdmiModes.delegate = hdmiModeMenu
        let hdmiModesItem = NSMenuItem(title: L("HDMI Output Mode"), action: nil, keyEquivalent: "")
        hdmiModesItem.submenu = hdmiModes
        conn.addItem(hdmiModesItem)
        // Decoding ▸ where the iMac turns the stream back into pictures (the user's choice: speed or sharpness)
        let dec = NSMenu()
        for (key, title) in [("gpu", L("Graphics Chip")), ("cpu", L("Processor"))] {
            let i = NSMenuItem(title: title, action: #selector(pickDecoding(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = key
            i.state = (decodingOnGPU ? "gpu" : "cpu") == key ? .on : .off
            dec.addItem(i)
        }
        let decItem = NSMenuItem(title: L("Decoding"), action: nil, keyEquivalent: "")
        decItem.submenu = dec
        conn.addItem(decItem)
        let connItem = NSMenuItem(title: L("Connection"), action: nil, keyEquivalent: "")
        connItem.submenu = conn
        menu.addItem(connItem)
        refreshSource()

        // Drives ▸ on/off, what is open, eject
        drivesItem.target = self
        drivesItem.action = #selector(toggleDrives)
        drivesItem.state = (UserDefaults.standard.object(forKey: "OpenDrives") as? Bool ?? true) ? .on : .off
        refreshDrivesMenu()
        let drItem = NSMenuItem(title: L("Drives"), action: nil, keyEquivalent: "")
        drItem.submenu = drivesMenu
        menu.addItem(drItem)

        // Sound & Camera ▸ the iMac's speakers, microphones and camera, each on/off (switched on the iMac itself)
        let sc = NSMenu()
        for (key, title) in [("speakers", L("Speakers")), ("mic", L("Microphones")), ("camera", L("Camera"))] {
            let i = NSMenuItem(title: title, action: #selector(toggleSwitch(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = key
            i.state = .on
            i.isEnabled = false                     // until the iMac has reported them
            switchItems[key] = i
            sc.addItem(i)
        }
        let allow = NSMenuItem(title: L("Allow the iMac's Camera…"), action: #selector(CameraExtension.openSettings), keyEquivalent: "")
        allow.target = CameraExtension.shared
        CameraExtension.shared.menuItem = allow
        sc.addItem(allow)
        let camRestart = NSMenuItem(title: L("Restart this Mac to finish the camera update"), action: nil, keyEquivalent: "")
        camRestart.isEnabled = false
        CameraExtension.shared.restartItem = camRestart
        sc.addItem(camRestart)
        cableHintSound.isEnabled = false; cableHintSound.isHidden = true
        sc.addItem(cableHintSound)
        // Sound Delay (lip sync), the same as on Windows: above 0 the iMac's speakers wait, below 0 the picture waits
        sc.addItem(.separator())
        let delayMenu = NSMenu()
        for ms in [-300, -250, -200, -150, -100, -50, 0, 50, 100, 120, 140, 160, 180, 200, 220, 240, 260, 280, 300] {   // ±300 ms (Mike)
            let i = NSMenuItem(title: ms > 0 ? "+\(ms) ms" : "\(ms) ms", action: #selector(pickSoundDelay(_:)), keyEquivalent: "")
            i.target = self
            i.tag = ms
            i.state = ms == soundDelayMs ? .on : .off
            delayMenu.addItem(i)
        }
        soundDelayMenu = delayMenu
        let delayItem = NSMenuItem(title: L("Sound Delay"), action: nil, keyEquivalent: "")
        delayItem.submenu = delayMenu
        sc.addItem(delayItem)
        let scItem = NSMenuItem(title: L("Sound & Camera"), action: nil, keyEquivalent: "")
        scItem.submenu = sc
        menu.addItem(scItem)
        menu.addItem(mouseMenuItem())
        menu.addItem(.separator())

        // <iMac name> ▸ everything about the iMac itself: name, passwords, its Wi-Fi, AirPlay, how it starts
        let im = NSMenu()
        renameItem.target = self
        renameItem.action = #selector(renameIMac)
        im.addItem(renameItem)
        wifiItem.target = self
        wifiItem.action = #selector(changeWifi)
        im.addItem(wifiItem)
        let who = NSMenu()
        for (it, sel, tip) in [(cableOnlyItem, #selector(chooseCableOnly), Self.cableBlurb), (wifiOkItem, #selector(chooseAnyoneOnWifi), Self.wifiBlurb)] {
            it.target = self; it.action = sel; it.toolTip = tip; it.isEnabled = false
            who.addItem(it)
        }
        who.addItem(.separator())
        passwordItem.target = self
        passwordItem.action = #selector(changePassword)
        who.addItem(passwordItem)
        forgetKeyItem.target = self
        forgetKeyItem.action = #selector(forgetSavedKey)
        forgetKeyItem.toolTip = L("This Mac remembers the key of every iMac it connects to, and does not connect to an iMac that shows another one.")
        who.addItem(forgetKeyItem)
        who.addItem(.separator())
        headingItem.isEnabled = false
        who.addItem(headingItem)
        onlyPairedItem.target = self; onlyPairedItem.action = #selector(toggleOnlyPaired)
        onlyPairedItem.toolTip = L("Off by default. Switch it on and this iMac talks only to the computers on this list.")
        who.addItem(onlyPairedItem)
        firewallItem.target = self; firewallItem.action = #selector(toggleFirewall); firewallItem.isEnabled = false
        firewallItem.toolTip = Self.firewallBlurb
        // Release 0.73: the firewall's first version only logs and drops nothing, so it is not offered yet (hidden; the iMac
        // side stays off). Show it again when it really blocks (see docs/plan-pairing.md, README-NEXT-BUILD.md section B).
        firewallItem.isHidden = true
        who.addItem(firewallItem)
        who.addItem(.separator())
        pairMenuItem.submenu = pairSubmenu()
        who.addItem(pairMenuItem)
        networkItem.submenu = who
        im.addItem(networkItem)
        tbDisplayItem.target = self; tbDisplayItem.action = #selector(toggleThunderboltDisplay); tbDisplayItem.isHidden = true
        tbDisplayItem.toolTip = Self.thunderboltBlurb
        im.addItem(tbDisplayItem)
        im.addItem(.separator())
        airPwItem.target = self
        airPwItem.action = #selector(changeAirPlayPassword)
        im.addItem(airPwItem)
        pinItem.target = self
        pinItem.action = #selector(changePin)
        im.addItem(pinItem)
        im.addItem(.separator())
        autoBootItem.target = self; autoBootItem.action = #selector(toggleAutoBoot); autoBootItem.isEnabled = false
        im.addItem(autoBootItem)
        macOSItem.target = self; macOSItem.action = #selector(restartIntoMacOS)
        im.addItem(macOSItem)
        restartItem.target = self; restartItem.action = #selector(restartIMac)
        im.addItem(restartItem)
        shutdownItem.target = self; shutdownItem.action = #selector(shutDownIMac)
        im.addItem(shutdownItem)
        imacMenuItem.title = name
        imacMenuItem.submenu = im
        menu.addItem(imacMenuItem)

        // Settings ▸ switches used now and then: this Mac's lid, the lock screen, Dock, login, shortcuts
        let st = NSMenu()
        clamItem.target = self
        clamItem.action = #selector(toggleClamshell)
        clamItem.toolTip = L("The Mac keeps running with its lid closed, on the iMac's screen (with the iMac's keyboard and mouse). Asks for an administrator password; switched off again when Revive Display stops.")
        clamshellOn = Self.sleepDisabled()
        clamItem.state = clamshellOn ? .on : .off
        st.addItem(clamItem)
        let lockItem = NSMenuItem(title: L("Lock Screen and Wake on the iMac"), action: #selector(toggleLockOnIMac(_:)), keyEquivalent: "")
        lockItem.target = self
        lockItem.toolTip = L("While this Mac sleeps or restarts, the iMac shows its lock screen; a key on the iMac's keyboard wakes it (Ethernet cable and Wake for network access needed).")
        lockItem.state = lockOnIMac ? .on : .off
        st.addItem(lockItem)
        st.addItem(.separator())
        let dock = NSMenuItem(title: L("Show in Dock"), action: #selector(toggleDock(_:)), keyEquivalent: "")
        dock.target = self
        dock.state = UserDefaults.standard.bool(forKey: "ShowInDock") ? .on : .off
        st.addItem(dock)
        let login = NSMenuItem(title: L("Open at Login"), action: #selector(toggleLogin(_:)), keyEquivalent: "")
        login.target = self
        login.state = LoginItem.isOn ? .on : .off
        st.addItem(login)
        // Connect at Login: off by default. Opened at login the app waits in standby; with this on it connects by itself.
        connectAtLoginItem.target = self; connectAtLoginItem.action = #selector(toggleConnectAtLogin(_:))
        connectAtLoginItem.state = UserDefaults.standard.bool(forKey: "ConnectAtLogin") ? .on : .off
        connectAtLoginItem.isEnabled = LoginItem.isOn
        connectAtLoginItem.toolTip = L("Off by default. When it is on, Revive Display connects to your iMac by itself after you log in. When it is off, it waits until you press ⌘⌥F1 or choose Connect Now.")
        st.addItem(connectAtLoginItem)
        // the messages the app shows by itself when an iMac refuses the connection (ReviveDialogs.notice): on or off
        noticesItem.target = self; noticesItem.action = #selector(toggleNotices(_:))
        noticesItem.state = ReviveDialogs.noticesOn ? .on : .off
        ReviveDialogs.onNoticesSwitched = { [weak self] in self?.noticesItem.state = ReviveDialogs.noticesOn ? .on : .off }
        st.addItem(noticesItem)
        // Shortcuts ▸ the app's keyboard shortcuts (reviveShortcuts in main.swift), for reference
        let sh = NSMenu()
        for k in reviveShortcuts {
            let i = NSMenuItem(title: "\(k.keys)   \(k.what)", action: nil, keyEquivalent: "")
            i.isEnabled = false
            sh.addItem(i)
        }
        // macOS's own shortcuts stay exactly as Apple has them (also from the iMac's keyboard); listed for reference
        sh.addItem(.separator())
        for (keys, what) in [("⌘F1", L("Mirror displays on/off (macOS)")), ("⌘F5", L("VoiceOver on/off (macOS)"))] {
            let i = NSMenuItem(title: "\(keys)   \(what)", action: nil, keyEquivalent: "")
            i.isEnabled = false
            sh.addItem(i)
        }
        sh.addItem(.separator())
        guidanceItem.target = self
        sh.addItem(guidanceItem)
        let hint = NSMenuItem(title: L("Follows VoiceOver: ⌘F5 off also turns this off"), action: nil, keyEquivalent: "")
        hint.isEnabled = false
        sh.addItem(hint)
        refreshGuidance()
        let shItem = NSMenuItem(title: L("Shortcuts"), action: nil, keyEquivalent: "")
        shItem.submenu = sh
        st.addItem(shItem)
        let stItem = NSMenuItem(title: L("Settings"), action: nil, keyEquivalent: "")
        stItem.submenu = st
        menu.addItem(stItem)
        menu.addItem(.separator())
        // Open at Login: Revive Display always ready (also for ⌘⌥F1 on a MacBook whose screen is dark)
        // Updates ▸ status, Check Now, Check Automatically, offers (only shown when there is one), releases page
        let up = NSMenu()
        // the check, the offers, the progress and the buttons in one view: clicking them keeps the menu open
        up.addItem(updateItem)
        freshUpdateView()
        updateMenuWatch.onOpen = { [weak self] in self?.freshUpdateView(); self?.refreshUpdates() }
        up.delegate = updateMenuWatch
        up.addItem(.separator())
        upAuto.target = self; upAuto.action = #selector(toggleAutoUpdates); up.addItem(upAuto)
        let page = NSMenuItem(title: L("Open Releases Page"), action: #selector(openReleases), keyEquivalent: ""); page.target = self
        up.addItem(page)
        upMenuItem.submenu = up
        menu.addItem(upMenuItem)
        Updater.shared.onChange = { [weak self] in self?.refreshUpdates() }
        Updater.shared.onIMacUpdated = { [weak self] v in self?.imacVersion = v; self?.refreshUpdates() }
        refreshUpdates()
        let logs = NSMenuItem(title: L("Send Logs To Dev…"), action: #selector(sendLogs), keyEquivalent: "")
        logs.target = self
        menu.addItem(logs)
        let coffee = NSMenuItem(title: L("Buy Me a Coffee…"), action: #selector(openCoffee), keyEquivalent: "")
        coffee.target = self
        menu.addItem(coffee)
        menu.addItem(.separator())
        let uninstall = NSMenuItem(title: L("Uninstall Revive Display…"), action: #selector(uninstallApp), keyEquivalent: "")
        uninstall.target = self
        menu.addItem(uninstall)
        // ⌘Q quits for real (Mike, 2026-12-14: "if I quit it I want to quit it"); ⌘⌥F1 works again after the app
        // is opened or at the next login (Open at Login).
        // the app's version, greyed out, just above Quit (Mike, 2026-12-16)
        let versionItem = NSMenuItem(title: L("Version %@", Updater.appVersion), action: nil, keyEquivalent: "")
        versionItem.isEnabled = false
        menu.addItem(versionItem)
        menu.addItem(NSMenuItem(title: L("Quit Revive Display"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu
        // The Mac goes to sleep (lid closed, Apple menu, idle) or its screens sleep: the iMac's screen too.
        // The Mac or its screens wake: the iMac's screen wakes.
        let nc = NSWorkspace.shared.notificationCenter
        for n in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            nc.addObserver(forName: n, object: nil, queue: .main) { [weak self] note in
                log("Mac: \(note.name.rawValue)")
                macScreensAsleep = true
                // (The iMac follows this notice, nothing else: on battery a locked MacBook switches its screen off 30 s
                // after ⌃⌘Q, and macOS's "is this display asleep" still answered no for the dark built-in screen, so a
                // check of the Mac's own screen kept the iMac lit next to a black MacBook. Tried and taken out, 2026-12-23.)
                self?.setIMacAsleep(true, wait: true)
                self?.asleepWithMac = true
            }
        }
        for n in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            nc.addObserver(forName: n, object: nil, queue: .main) { [weak self] note in
                log("Mac: \(note.name.rawValue)")
                macScreensAsleep = false
                self?.wakeWithMac()
            }
        }
        // macOS doesn't always say its screens woke (2026-12-18, MacBook Air with Screen Sharing: unlocked at 18:08,
        // no notification, the iMac's screen stayed asleep and the picture looked frozen). So also: every 5 s, a Mac
        // screen that is awake again wakes the iMac's screen (only when it slept along with the Mac, never after
        // "Sleep iMac Display" by hand). The unlock does the same (main.swift).
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            // 10 s grace: right after "screens did sleep" macOS may still report them awake for a moment
            guard let self, self.asleepWithMac, Date().timeIntervalSince(self.asleepSince) > 10 else { return }
            var ids = [CGDirectDisplayID](repeating: 0, count: 16); var n: UInt32 = 0
            CGGetActiveDisplayList(16, &ids, &n)
            let awake = ids.prefix(Int(n)).contains { $0 != displayID && CGDisplayIsAsleep($0) == 0 && CGDisplayIsActive($0) != 0 }
            if awake { log("a Mac screen is awake again (no wake notice from macOS)"); self.wakeWithMac() }
        }
        // Lid / display changes, for the log (clamshell mode): which displays are active now
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
            let names = NSScreen.screens.map { $0.localizedName }
            var ids = [CGDirectDisplayID](repeating: 0, count: 8); var n: UInt32 = 0
            CGGetActiveDisplayList(8, &ids, &n)
            let mirror = ids.prefix(Int(n)).contains { CGDisplayIsInMirrorSet($0) != 0 }
            log("Mac displays now: \(names.joined(separator: ", "))\(mirror ? " (mirrored)" : "")")
            LayoutMemory.layoutChanged()     // the user moved or mirrored a screen in System Settings: remembered for this iMac
        }
        q.async { previewMode ? self.startPreview() : self.connect() }
    }

    // MARK: updates (main thread)
    private let upMenuItem = NSMenuItem(title: L("Updates"), action: nil, keyEquivalent: "")
    private let upProgressItem = NSMenuItem()
    private let upProgressView = UpdateProgressView()
    private let upStatus = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let upVersions = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let upReviveDisplay = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let upIMac = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let upAuto = NSMenuItem(title: L("Check Automatically"), action: nil, keyEquivalent: "")
    private var updateView = UpdateMenuView()
    private let updateItem = NSMenuItem()
    private let updateMenuWatch = MenuOpenWatch()
    /// A new box each time the menu opens: one that macOS once left blank stayed blank until the app was restarted
    /// (0.61, Mike 2026-12-22).
    private func freshUpdateView() {
        updateView = UpdateMenuView()
        updateView.onCheck = { Updater.shared.check() }
        updateView.onUpdate = { Updater.shared.updateAll() }        // the one button: the Mac app first, then the iMac
        updateItem.view = updateView
    }
    /// The iMac's Revive Display version (from its welcome; "unknown" = older than 0.32).
    private var imacVersion: String?

    /// The iMac an update can go to right now: connected, answering, and its Revive Display version known (main thread).
    var updateTarget: (name: String, version: String)? {
        guard authed, let v = imacVersion else { return nil }
        return (imacName, v)
    }
    /// Where the update connection goes (the control connection's address). nil: not connected.
    var updateEndpoint: NWEndpoint? { q.sync { conn?.endpoint } }

    func refreshUpdates() {
        let u = Updater.shared
        upStatus.title = u.shownStatus
        upVersions.title = "Revive Display \(Updater.appVersion) · \(imacName): Revive Display \(imacVersion ?? "–")"
        upAuto.state = u.checkAutomatically ? .on : .off
        let d = u.reviveDisplayUpdate, w = u.reviveOSUpdate(imacVersion: imacVersion)
        upReviveDisplay.isHidden = d == nil; upReviveDisplay.isEnabled = !u.busy
        upReviveDisplay.title = d.map { L("Update Revive Display to %@…", $0.version) } ?? ""
        upIMac.isHidden = w == nil || !authed; upIMac.isEnabled = !u.busy
        upIMac.title = w.map { L("Update %@ to Revive Display %@…", imacName, $0.version) } ?? ""
        upMenuItem.title = (d != nil || w != nil) ? L("Updates (available)") : L("Updates")
        upProgressItem.isHidden = !u.busy
        if u.busy { upProgressView.show(u.progressText) }
        // after a check: what is there, by name (Mike, 2026-12-21: "there's an update for Revive Display OS…").
        // After an update that failed: why, and the offer again behind "Try Again".
        var said = u.shownStatus
        if !u.busy, !u.lastRunFailed, u.status == L("You have the latest version.") || u.status.hasPrefix(L("Update available: %@", "")) || d != nil || w != nil {
            var lines: [String] = []
            if let d { lines.append(L("Revive Display App %@ is available.", d.version)) }
            if let w, authed { lines.append(L("Revive Display OS %@ is available for %@.", w.version, imacName)) }
            // no iMac to update with it: said before the click, so nobody expects the iMac to change
            if d != nil, !authed { lines.append(L("No iMac is connected. Only Revive Display is updated.")) }
            if lines.isEmpty && u.status == L("You have the latest version.") { lines.append(L("Everything is up to date.")) }
            if !lines.isEmpty { said = lines.joined(separator: "\n") }
        }
        let offered = d != nil || (w != nil && authed)          // something the one button would install
        updateView.refresh(status: said, busy: u.busy, versions: upVersions.title,
                           updateTitle: offered ? (u.lastRunFailed ? L("Try Again") : L("Update Now")) : nil)
    }
    @objc private func uninstallApp() { Uninstaller.run() }
    @objc private func openCoffee() { NSWorkspace.shared.open(URL(string: "https://buymeacoffee.com/revivedisplay")!) }

    /// The iMac's diagnostics for "Send Logs To Dev" (revive-control "diag"); called on the control queue.
    private var diagWaiter: ((String?) -> Void)?
    @objc private func sendLogs() {
        let name = imacName, version = imacVersion
        q.async {
            guard self.authed, self.conn != nil else {
                DispatchQueue.main.async { SendLogs.compose(imacName: name, imacVersion: version, imacDiagnostics: nil) }
                return
            }
            var done = false
            let finish: (String?) -> Void = { d in
                guard !done else { return }
                done = true
                self.diagWaiter = nil
                DispatchQueue.main.async { SendLogs.compose(imacName: name, imacVersion: version, imacDiagnostics: d) }
            }
            self.diagWaiter = finish
            self.send("diag")
            self.q.asyncAfter(deadline: .now() + 15) { finish(nil) }   // an older iMac without "diag": the Mac's log only
        }
    }
    @objc private func toggleAutoUpdates() { Updater.shared.checkAutomatically.toggle(); refreshUpdates() }
    @objc private func openReleases() { NSWorkspace.shared.open(Updater.releases) }


    private let guidanceItem = NSMenuItem(title: L("Spoken Guidance"), action: #selector(toggleGuidance(_:)), keyEquivalent: "")
    func refreshGuidance() { guidanceItem.state = spokenGuidance ? .on : .off }
    @objc private func toggleGuidance(_ sender: NSMenuItem) {
        spokenGuidance.toggle()
        refreshGuidance()
        if spokenGuidance { say(L("Spoken guidance on.")) }
    }

    @objc private func toggleSleep() { asleepWithMac = false; setIMacAsleep(!imacAsleep) }
    /// The iMac's screen went to sleep because the Mac's did (not by hand): it wakes with the Mac.
    var asleepWithMac = false { didSet { if asleepWithMac { asleepSince = Date() } } }
    private var asleepSince = Date()
    func wakeWithMac() {
        asleepWithMac = false
        setIMacAsleep(false)
    }

    @objc private func toggleDock(_ sender: NSMenuItem) {
        let on = sender.state != .on
        UserDefaults.standard.set(on, forKey: "ShowInDock")
        sender.state = on ? .on : .off
        NSApp.setActivationPolicy(on ? .regular : .accessory)
        log("show in Dock: \(on ? "on" : "off")")
    }

    @objc private func toggleLogin(_ sender: NSMenuItem) {
        if previewMode { sender.state = sender.state == .on ? .off : .on; previewNote("Open at Login: Revive Display opens (in standby) when you log in, so ⌘⌥F1 always works."); return }
        do {
            try LoginItem.set(!LoginItem.isOn)
        } catch {
            ReviveDialogs.info(L("Couldn't change Open at Login"), L("%@\n\nRevive Display must be in Applications for this.", error.localizedDescription))
        }
        sender.state = LoginItem.isOn ? .on : .off
        connectAtLoginItem.isEnabled = LoginItem.isOn
        log("open at login: \(sender.state == .on ? "on" : "off")")
    }

    @objc private func toggleConnectAtLogin(_ sender: NSMenuItem) {
        let on = sender.state != .on
        UserDefaults.standard.set(on, forKey: "ConnectAtLogin")
        sender.state = on ? .on : .off
        log("connect at login: \(on ? "on" : "off")")
    }

    /// The same menu at the mouse (Dock icon clicked): for when the menu bar is too full to show the icon.
    func popUpAtMouse() {
        guard let m = item.menu else { return }
        NSApp.activate(ignoringOtherApps: true)
        m.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    // MARK: link (main thread)

    /// The picture is connected: over which link, to which address, under which name. The controls move to the
    /// same link if they are on another one (e.g. they came up on Wi-Fi before Thunderbolt was ready).
    private var linkKey: String?
    func setLink(kind: String, address: String, name: String) {
        linkKind = kind
        if name != imacName { rename(name) }
        refreshLinkItem()
        q.async {
            // the link counts, not only the address: over a cable and over Wi-Fi the iMac is the same "Home.local",
            // and comparing the address alone left the controls (and the password proof) on a dead cable after the
            // Mac woke up, so the iMac refused the picture over Wi-Fi (2026-12-17)
            let key = "\(kind)|\(address)"
            guard key != self.linkKey else { return }
            self.linkKey = key
            self.linkAddress = address
            if let c = self.conn { log("controls: moving to \(kind) (\(address))"); self.retry(c) }
        }
    }

    /// Standby (opened at login): nothing connected until ⌘⌥F1 or Connect Now.
    func setStandby(_ on: Bool) {
        standby = on
        connectNowItem.isHidden = !on
        disconnectItem.isHidden = on
        refreshLinkItem()
    }

    @objc private func connectNow() { onConnectNow?() }
    @objc private func disconnect() { onDisconnect?() }

    func setDelay(_ ms: Double) {
        delayMs = ms
        refreshLinkItem()
    }

    /// Pictures a second the link delivers, every 5 s (main.swift's statistics): the screen's full rate while none is
    /// skipped, fewer when the link or the iMac can't keep up.
    func setFPS(_ fps: Double) {
        fpsNow = fps
        refreshLinkItem()
    }

    // MARK: Mouse on the iMac ▸ like System Settings ▸ Mouse, for the mouse plugged into the iMac (Mouse.swift)
    private let trackSlider = NSSlider(value: 5, minValue: 0, maxValue: 10, target: nil, action: nil)
    private let scrollSlider = NSSlider(value: 5, minValue: 0, maxValue: 10, target: nil, action: nil)
    private let accelItem = NSMenuItem(title: L("Pointer Acceleration"), action: nil, keyEquivalent: "")
    private let naturalItem = NSMenuItem(title: L("Natural Scrolling"), action: nil, keyEquivalent: "")
    private let swapItem = NSMenuItem(title: L("Swap Left and Right Buttons"), action: nil, keyEquivalent: "")
    private let mouseMenuWatch = MenuOpenWatch()

    private func mouseMenuItem() -> NSMenuItem {
        let m = NSMenu()
        for (title, s) in [(L("Tracking Speed"), trackSlider), (L("Scrolling Speed"), scrollSlider)] {
            // The label in normal text and the slider with its blue fill: as a greyed-out menu line over a slider with
            // tick marks (no fill, all grey) the two looked switched off (Mike, 2026-12-23).
            s.target = self; s.action = #selector(mouseSpeedChanged); s.isContinuous = true
            s.setAccessibilityLabel(title)
            m.addItem(Self.sliderItem(s, label: title))
        }
        m.addItem(.separator())
        for i in [accelItem, naturalItem, swapItem] {
            i.target = self; i.action = #selector(toggleMouse(_:))
            m.addItem(i)
        }
        m.addItem(.separator())
        let reset = NSMenuItem(title: L("Standard Mouse Settings"), action: #selector(resetMouse), keyEquivalent: "")
        reset.target = self
        m.addItem(reset)
        mouseMenuWatch.onOpen = { [weak self] in self?.refreshMouse() }   // natural scrolling can follow the Mac's setting
        m.delegate = mouseMenuWatch
        refreshMouse()
        let i = NSMenuItem(title: L("Mouse on the iMac"), action: nil, keyEquivalent: "")
        i.submenu = m
        return i
    }

    private func refreshMouse() {
        trackSlider.doubleValue = MouseSettings.tracking
        scrollSlider.doubleValue = MouseSettings.scrolling
        accelItem.state = MouseSettings.acceleration ? .on : .off
        naturalItem.state = MouseSettings.natural ? .on : .off
        swapItem.state = MouseSettings.swapButtons ? .on : .off
    }

    @objc private func mouseSpeedChanged() {
        MouseSettings.tracking = trackSlider.doubleValue
        MouseSettings.scrolling = scrollSlider.doubleValue
        input.mouseSettingsChanged()
    }

    @objc private func toggleMouse(_ i: NSMenuItem) {
        if i === accelItem { MouseSettings.acceleration.toggle() }
        else if i === naturalItem { MouseSettings.natural.toggle() }
        else { MouseSettings.swapButtons.toggle() }
        refreshMouse()
        input.mouseSettingsChanged()
    }

    @objc private func resetMouse() {
        MouseSettings.reset()
        refreshMouse()
        input.mouseSettingsChanged()
    }

    /// A slider in a menu, with room on both sides.
    private static func sliderItem(_ s: NSSlider, label: String? = nil) -> NSMenuItem {
        s.frame = NSRect(x: 18, y: 4, width: 200, height: 24)
        let holder = NSView(frame: NSRect(x: 0, y: 0, width: 236, height: label == nil ? 32 : 54))
        holder.addSubview(s)
        if let label {                      // its name above it, in the menu's normal text colour
            let t = NSTextField(labelWithString: label)
            t.font = .menuFont(ofSize: 0)
            t.textColor = .labelColor
            t.frame = NSRect(x: 20, y: 30, width: 200, height: 20)
            holder.addSubview(t)
        }
        let i = NSMenuItem()
        i.view = holder
        return i
    }

    /// Connection ▸ Automatic: the best link by itself, HDMI included.
    @objc private func pickAutomatic() {
        if !previewMode { HDMIOutput.forgetConfirmedCards() }
        PictureSource.automatic = true
        log("connection: automatic")
        if ConnectionMode.current != .automatic { setMode(.automatic) }
        refreshSource()
    }

    /// Connection ▸ Thunderbolt / Ethernet Cable / Wi-Fi: that link only, the picture from this app.
    @objc private func pickLink(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let m = ConnectionMode(rawValue: raw) else { return }
        if !previewMode { HDMIOutput.forgetConfirmedCards() }
        PictureSource.automatic = false
        if ConnectionMode.current != m { setMode(m) }
        if PictureSource.current == .hdmi { onPictureSource?(.network) }
        refreshSource()
    }

    @objc private func toggleAutoSwitch(_ sender: NSMenuItem) {
        CableWatcher.enabled.toggle()
        sender.state = CableWatcher.enabled ? .on : .off
    }

    @objc private func pickSource(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let src = PictureSource(rawValue: raw) else { return }
        if src == .hdmi, !previewMode, !HDMIOutput.confirmCard() { return }   // a normal monitor isn't a capture card
        onPictureSource?(src)
    }

    /// The check mark and the top line follow the saved picture source and link: one mark in Connection ▸.
    func refreshSource() {
        let auto = PictureSource.automatic
        automaticItem.state = auto ? .on : .off
        for (src, i) in sourceItems { i.state = !auto && src == PictureSource.current ? .on : .off }
        let net = !auto && PictureSource.current == .network
        for i in modeItems { i.state = net && (i.representedObject as? String) == ConnectionMode.current.rawValue ? .on : .off }
        refreshLinkItem()
    }

    private func refreshLinkItem() {
        if standby && PictureSource.current == .hdmi {
            let t = L("HDMI (Capture Card) · %@", HDMIOutput.saved.title)
            linkItem.title = t
            item.button?.toolTip = L("Revive Display: %@", t)
            return
        }
        var t = standby ? L("Standby · ⌘⌥F1 connects") : linkKind.isEmpty ? L("%@: not connected", imacName) : "\(imacName) · \(linkKind)"
        if let d = delayMs, !linkKind.isEmpty { t += String(format: " · %.0f ms", d) }
        if let f = fpsNow, !linkKind.isEmpty { t += String(format: " · %.0f fps", f) }
        linkItem.title = t
        item.button?.toolTip = L("Revive Display: %@", t)
    }

    /// A word about the encryption of this connection (control queue or anywhere): the line in the menu, and the question when
    /// the iMac's key has changed.
    private func showSecurity(_ name: String, _ notice: SecureLinks.Notice) {
        DispatchQueue.main.async {
            self.securityItem.title = notice.menuText(imac: name)
            self.securityItem.isHidden = false
            guard case let .keyChanged(old, new) = notice else { return }
            if speakSteps { say(notice.menuText(imac: name)) }
            if EncryptionUI.trustNewKey(imac: name, saved: old, offered: new), SecureLinks.shared.acceptNewKey(forName: name) {
                log("\(name): the new key was accepted by the owner")
            }
        }
    }

    @objc private func forgetSavedKey() {
        guard EncryptionUI.confirmForget(imac: imacName) else { return }
        SecureLinks.shared.forgetKeys(named: imacName)
        EncryptionUI.askAgain()
        log("\(imacName): the saved key was forgotten")
    }

    private func rename(_ name: String) {
        // the password follows the name (renamed iMac, or the app didn't know the name yet)
        if name != imacName, authed, let pw = tryingPassword ?? ReviveKeychain.get(imacName), ReviveKeychain.get(name) != pw {
            ReviveKeychain.set(name, pw)
        }
        imacName = name
        UserDefaults.standard.set(name, forKey: "IMacName")   // next start: the display and menu use it at once
        imacMenuItem.title = name
        renameItem.title = L("Rename %@…", name)
        refreshLinkItem()
    }

    private func setMode(_ m: ConnectionMode) {
        ConnectionMode.current = m
        log("connection: \(m.title)")
        linkKind = ""
        refreshLinkItem()
        q.async { self.linkAddress = nil }
        onConnectionModeChanged?()
    }

    @objc private func toggleSwitch(_ sender: NSMenuItem) {
        guard authed, let key = sender.representedObject as? String else { return }
        let on = sender.state != .on
        log("\(imacName): \(key) \(on ? "on" : "off")")
        q.async { self.send("set \(key) \(on ? "on" : "off")") }
    }

    @objc private func toggleNotices(_ sender: NSMenuItem) {
        let on = !ReviveDialogs.noticesOn
        UserDefaults.standard.set(on, forKey: ReviveDialogs.noticesKey)
        sender.state = on ? .on : .off
        log("Show Connection Messages: \(on ? "on" : "off")")
    }

    @objc private func toggleDrives() {
        let on = drivesItem.state != .on
        drivesItem.state = on ? .on : .off
        UserDefaults.standard.set(on, forKey: "OpenDrives")
        onDrivesSwitched?(on)
        refreshDrivesMenu()
    }

    /// Drives ▸ Allow Changes: off = the iMac's drives open read-only (safe if the link drops).
    private lazy var writableItem: NSMenuItem = {
        let i = NSMenuItem(title: L("Allow Changes on the iMac's Drives"), action: #selector(toggleWritable), keyEquivalent: "")
        i.target = self
        return i
    }()
    @objc private func toggleWritable() {
        let on = !DiskManager.writable
        if on {
            NSApp.activate(ignoringOtherApps: true)
            let a = NSAlert()
            a.alertStyle = .warning
            a.messageText = L("Allow changes on the iMac's drives?")
            a.informativeText = L("Then this Mac can write to them. Always eject them (Finder or this menu) before you switch the iMac off, restart it or pull the Ethernet cable. If the connection drops while something is being written, the drive can be damaged.")
            a.addButton(withTitle: L("Allow Changes")); a.addButton(withTitle: L("Cancel"))
            guard a.runModal() == .alertFirstButtonReturn else { return }
        }
        DiskManager.writable = on
        log("drives: changes \(on ? "allowed" : "not allowed (read-only)")")
        // open them again the new way
        if drivesItem.state == .on { onDrivesSwitched?(false); DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.onDrivesSwitched?(true) } }
        refreshDrivesMenu()
    }

    private func refreshDrivesMenu() {
        drivesMenu.removeAllItems()
        drivesMenu.addItem(drivesItem)
        writableItem.state = DiskManager.writable ? .on : .off
        drivesMenu.addItem(writableItem)
        drivesMenu.addItem(.separator())
        if driveNames.isEmpty {
            let i = NSMenuItem(title: onDirectCable == false ? L("Drives, camera and microphones need a Thunderbolt or Ethernet cable straight to the iMac")
                                                             : L("No drives on the iMac"), action: nil, keyEquivalent: ""); i.isEnabled = false
            drivesMenu.addItem(i)
        }
        for n in driveNames {
            let i = NSMenuItem(title: n, action: nil, keyEquivalent: ""); i.isEnabled = false
            i.image = NSImage(systemSymbolName: "externaldrive", accessibilityDescription: nil)
            drivesMenu.addItem(i)
        }
    }

    @objc private func toggleAutoBoot() {
        guard authed else { ReviveDialogs.info(L("Not connected to %@ yet", imacName)); return }
        let on = autoBootItem.state != .on
        log("\(imacName): start Revive Display automatically \(on ? "on" : "off")")
        q.async { self.send("bootauto \(on ? "on" : "off")") }
    }

    @objc private func restartIntoMacOS() {
        guard authed else { ReviveDialogs.info(L("Not connected to %@ yet", imacName)); return }
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.icon = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
        a.messageText = L("Restart %@ into macOS?", imacName)
        // Back only with Option: Apple's firmware ignores a one-time start, and macOS may not make our disk the start
        // disk (System Integrity Protection). With Start Automatically on, Revive Display takes first place again then.
        a.informativeText = L("%@ starts macOS and stops being a display. To come back: restart it and hold Option, then pick Revive Display.", imacName)
        a.addButton(withTitle: L("Restart")); a.addButton(withTitle: L("Cancel"))
        guard a.runModal() == .alertFirstButtonReturn else { return }
        log("\(imacName): restart into macOS")
        // the drives first: a drive still open when the iMac goes away can be damaged
        DispatchQueue.global().async { [weak self] in
            self?.beforeIMacGoesAway?()
            self?.q.async { self?.send("restartmacos") }
        }
    }

    /// Restart iMac… (Mike, 2026-12-19): drives ejected here first; it comes back as Revive Display and reconnects.
    @objc private func restartIMac() {
        guard authed else { ReviveDialogs.info(L("Not connected to %@ yet", imacName)); return }
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.icon = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
        a.messageText = L("Restart %@?", imacName)
        a.informativeText = L("Its drives are ejected on this Mac first. It starts Revive Display again and connects by itself.")
        a.addButton(withTitle: L("Restart")); a.addButton(withTitle: L("Cancel"))
        guard a.runModal() == .alertFirstButtonReturn else { return }
        log("\(imacName): restart")
        DispatchQueue.global().async { [weak self] in
            self?.beforeIMacGoesAway?()
            self?.q.async { self?.send("restart") }
        }
    }

    /// Shut Down iMac… (Mike, 2026-12-18): the drives are ejected here first, then the iMac shuts down cleanly.
    @objc private func shutDownIMac() {
        guard authed else { ReviveDialogs.info(L("Not connected to %@ yet", imacName)); return }
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.icon = NSImage(systemSymbolName: "power", accessibilityDescription: nil)
        a.messageText = L("Shut down %@?", imacName)
        a.informativeText = L("Its drives are ejected on this Mac first. To switch it on again, press its power button.")
        a.addButton(withTitle: L("Shut Down")); a.addButton(withTitle: L("Cancel"))
        guard a.runModal() == .alertFirstButtonReturn else { return }
        log("\(imacName): shut down")
        DispatchQueue.global().async { [weak self] in
            self?.beforeIMacGoesAway?()
            self?.q.async { self?.send("shutdown") }
        }
    }

    @objc private func renameIMac() {
        guard authed else { ReviveDialogs.info(L("Not connected to %@ yet", imacName)); return }
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.icon = NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: nil)
        a.messageText = L("Rename %@", imacName)
        a.informativeText = L("The new name shows for AirPlay, Revive Display, the camera, the sound device and the drives.")
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        f.stringValue = imacName
        a.accessoryView = f
        a.addButton(withTitle: L("Rename")); a.addButton(withTitle: L("Cancel"))
        a.window.initialFirstResponder = f
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let n = f.stringValue.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, n != imacName else { return }
        q.async { self.send("setname \(hexUTF8(n))") }
    }

    /// The iMac's screen to sleep / awake (main thread). wait: give the message a moment to leave before the
    /// Mac itself sleeps.
    func setIMacAsleep(_ asleep: Bool, wait: Bool = false) {
        log("iMac screen: \(asleep ? "sleep" : "wake")")
        imacAsleep = asleep
        sleepItem.title = asleep ? L("Wake iMac Display") : L("Sleep iMac Display")
        let done = DispatchSemaphore(value: 0)
        q.async {
            self.screenCmd = asleep ? "sleep" : "wake"
            self.flush()
            done.signal()
        }
        if wait { _ = done.wait(timeout: .now() + 0.3); Thread.sleep(forTimeInterval: 0.2) }
    }

    // Clamshell mode: macOS keeps a MacBook running with the lid closed only for a real external display, so
    // Revive Display switches lid sleep off (pmset disablesleep 1, like Amphetamine) while you want it.
    static func sleepDisabled() -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        p.arguments = ["-g"]
        let out = Pipe()
        p.standardOutput = out
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        let s = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return s.split(separator: "\n").contains { $0.contains("SleepDisabled") && $0.hasSuffix("1") }
    }

    @discardableResult
    static func setSleepDisabled(_ on: Bool) -> Bool {
        // through osascript: it can show the password prompt even when Revive Display runs from a terminal
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", "do shell script \"/usr/bin/pmset -a disablesleep \(on ? 1 : 0)\" with prompt \"Revive Display wants to \(on ? "keep this Mac running with the lid closed (clamshell mode)" : "let this Mac sleep with the lid closed again")\" with administrator privileges"]
        let errPipe = Pipe()
        p.standardError = errPipe
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            let e = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            log("clamshell mode: \(e.trimmingCharacters(in: .whitespacesAndNewlines))")
            return false
        }
        log("clamshell mode \(on ? "on: the Mac keeps running with the lid closed" : "off")")
        return true
    }

    @objc private func toggleLockOnIMac(_ item: NSMenuItem) {
        lockOnIMac.toggle()
        item.state = lockOnIMac ? .on : .off
        q.async { if self.authed { self.sendWakeAndLockLook(); self.flush() } }      // the outbox belongs to the control queue
    }

    @objc private func toggleClamshell() {
        if previewMode { clamItem.state = clamItem.state == .on ? .off : .on; previewNote("Clamshell mode asks for your administrator password, then keeps the MacBook running with its lid closed."); return }
        let want = !clamshellOn
        if Self.setSleepDisabled(want) { clamshellOn = want }
        clamItem.state = clamshellOn ? .on : .off
    }

    /// When Revive Display stops: lid sleep back on, so a closed MacBook never keeps running in a bag.
    func restoreClamshell() {
        if clamshellOn && Self.setSleepDisabled(false) { clamshellOn = false }
    }

    /// Brightness keys: one step up or down (main thread). 16 steps from 0 to 100 %, like macOS (Mike, 2026-12-19);
    /// a value set with the slider between two steps goes to the next step in that direction.
    func adjust(_ delta: Double) {
        let step = 100.0 / 16
        let now = slider.doubleValue / step
        let next = delta > 0 ? (now + 0.01).rounded(.down) + 1 : (now - 0.01).rounded(.up) - 1
        slider.doubleValue = min(100, max(0, next * step))
        changed()
    }

    @objc private func volumeChanged() {
        let v = Int(volumeSlider.doubleValue.rounded())
        q.async {
            self.pendingVolume = v    // only the newest value is sent, as with brightness
            self.flush()
        }
    }

    @objc private func changed() {
        let v = Int(slider.doubleValue.rounded())
        q.async {
            self.pending = v          // only the newest value is sent: dragging never queues up
            self.flush()
        }
    }

    private func flush() {
        if previewMode {                          // the pretend iMac answers; nothing leaves this Mac
            pending = nil; screenCmd = nil
            while !outbox.isEmpty { previewAnswer(outbox.removeFirst()) }
            return
        }
        guard !sending, let c = conn else { return }
        if !outbox.isEmpty {
            let line = outbox.removeFirst()
            sending = true
            c.send(content: "\(line)\n".data(using: .utf8), completion: .contentProcessed { [weak self] _ in
                self?.q.async { self?.sending = false; self?.flush() }
            })
            return
        }
        guard authed else { return }          // settings only once the iMac has let us in
        if let cmd = screenCmd {
            screenCmd = nil
            sending = true
            c.send(content: "\(cmd)\n".data(using: .utf8), completion: .contentProcessed { [weak self] _ in
                self?.q.async { self?.sending = false; self?.flush() }
            })
            return
        }
        if let v = pendingVolume {
            pendingVolume = nil
            sending = true
            c.send(content: "volume \(v)\n".data(using: .utf8), completion: .contentProcessed { [weak self] _ in
                self?.q.async { self?.sending = false; self?.flush() }
            })
            return
        }
        guard let v = pending else { return }
        pending = nil
        sending = true
        c.send(content: "brightness \(v)\n".data(using: .utf8), completion: .contentProcessed { [weak self] _ in
            self?.q.async { self?.sending = false; self?.flush() }
        })
    }

    private func connect() {
        if let a = linkAddress ?? host {
            let h = a.hasPrefix("[") ? String(a.dropFirst().dropLast()) : a
            // encrypted (TLS 1.3 on 47841) when the iMac offers it, plain (47840) when it doesn't (docs/plan-encryption.md)
            let plan = SecureLinks.shared.planHost(a, plainPort: 47840)
            open(.hostPort(host: NWEndpoint.Host(h), port: NWEndpoint.Port(rawValue: plan.port)!), plan: plan)
            return
        }
        let b = IMacBrowser(.control)
        var found: [NWBrowser.Result] = []
        b.onResults = { r in found = Array(r) }
        b.start(queue: q)
        q.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            b.cancel()
            let (offeredNames, idsByName) = IMacBrowser.encryptionOffers(found)
            found = IMacBrowser.choose(found)
            // several iMacs answer: the one the picture was on last comes first (as in the picture's own search)
            // (first of all the iMac that is this Mac's Thunderbolt screen right now: ThunderboltScreen)
            let last = ThunderboltScreen.onCable(among: found.compactMap { IMacBrowser.name($0) }) ?? UserDefaults.standard.string(forKey: "LastPictureIMac") ?? ""
            let mine = { (r: NWBrowser.Result) in IMacBrowser.name(r)?.caseInsensitiveCompare(last) == .orderedSame }
            if !last.isEmpty { found = found.filter(mine) + found.filter { !mine($0) } }
            if let r = found.first(where: { $0.interfaces.contains { $0.type == .wiredEthernet || $0.name.hasPrefix("bridge") } }) ?? found.first {
                let n = IMacBrowser.name(r) ?? self.imacName
                let plan = SecureLinks.shared.planBonjour(name: n, id: idsByName[n], secureEndpoint: IMacBrowser.isSecure(r),
                                                          secureOffered: offeredNames.contains(n), plainPort: 47840)
                self.open(r.endpoint, plan: plan)
            } else {
                self.q.asyncAfter(deadline: .now() + 3) { self.connect() }
            }
        }
    }

    private func open(_ endpoint: NWEndpoint, plan: SecureLinks.Plan) {
        let tcp = NWProtocolTCP.Options()
        if plan.useTLS { tcp.noDelay = true }          // (small lines each way: no waiting for the other side's acknowledgement)
        let c = NWConnection(to: endpoint, using: SecureLinks.shared.parameters(for: plan, tcp: tcp))
        conn = c
        authed = false
        DispatchQueue.main.async { self.autoBootItem.isEnabled = false }   // until this iMac says "boot …" (0.45+)
        candidates = nil          // a new connection tries the saved passwords again
        pairAnswered = false; pairRefusedShown = false
        outbox.removeAll()
        c.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                SecureLinks.shared.opened(plan)
                // first of all: this Mac's Thunderbolt ids (hashed), so the iMac knows the Mac on its Thunderbolt cable
                // whichever way this connection came (ThunderboltID; an iMac before 0.73 ignores the line)
                c.send(content: "\(ThunderboltID.line)\n".data(using: .utf8), completion: .contentProcessed { _ in })
                self.read(c)
                let t = DispatchSource.makeTimerSource(queue: self.q)
                t.schedule(deadline: .now() + 1, repeating: 3)
                t.setEventHandler { [weak self, weak c] in
                    guard let self, let c, self.conn === c, self.authed else { return }
                    c.send(content: "disks\n".data(using: .utf8), completion: .contentProcessed { _ in })
                }
                t.resume()
                self.poll?.cancel()
                self.poll = t
                self.flush()                      // a sleep/wake asked for while disconnected
            case .failed, .waiting:
                SecureLinks.shared.failed(plan)
                self.retry(c)
            default: break
            }
        }
        c.start(queue: q)
    }

    /// One reconnect per lost connection: the state handler and the reader can both see the same loss
    /// (that used to double the connections after each iMac restart, until the iMac's limit was full).
    private func retry(_ c: NWConnection) {
        guard conn === c else { return }
        conn = nil
        poll?.cancel(); poll = nil
        c.cancel()
        q.asyncAfter(deadline: .now() + 3) { [weak self] in self?.connect() }
    }

    // MARK: Revive Display password (control queue)

    private func send(_ line: String) { outbox.append(line); flush() }

    // MARK: The iMac as the only screen (Mac mini, Mac Studio): waking and unlocking from the iMac (2026-12-17)
    // While connected, the iMac learns how to wake this Mac (its network card's address, for Wake-on-LAN) and what
    // its lock screen looks like (desktop picture blurred, account picture, name). When this Mac sleeps, the iMac
    // shows that macOS-style lock screen itself; a key on the iMac wakes the Mac.

    /// On by default; off: the iMac forgets this Mac's lock screen and wake address.
    var lockOnIMac: Bool {
        get { UserDefaults.standard.object(forKey: "LockScreenOnIMac") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "LockScreenOnIMac") }
    }

    private func sendWakeAndLockLook() {
        guard lockOnIMac else { outbox.append("lockforget"); return }
        // every wired and Wi-Fi card of this Mac (the iMac sends the wake packet to each), the one in use first
        let inUse = conn?.currentPath?.availableInterfaces.first?.name
        var macs: [String] = []
        for name in [inUse].compactMap({ $0 }) + Self.networkCards() {
            if let m = Self.hardwareAddress(name), m != "00:00:00:00:00:00", !macs.contains(m) { macs.append(m) }
        }
        if !macs.isEmpty { outbox.append("wakeaddr " + macs.joined(separator: ",")) }
        if let pub = TypeAhead.publicKeyHex() { outbox.append("lockkey " + pub) }
        // just woken and still locked: a password may have been typed on the iMac's lock screen meanwhile. Asked
        // after the picture is back (that ends the iMac's lock screen, so nothing more is typed there).
        if TypeAhead.screenIsLocked() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self, self.authed, TypeAhead.screenIsLocked() else { return }
                self.q.async { self.send("typeahead") }
            }
        }
        outbox.append("lockhash " + Self.lockLookHash())
    }

    /// What the iMac's lock screens depend on: when this changes, they are drawn and sent again.
    static func lockLookHash() -> String {
        let screen = NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayID } ?? NSScreen.main
        var key = "6|" + NSFullUserName() + "|" + (Host.current().localizedName ?? "") + "|" + (Locale.preferredLanguages.first ?? "")
        if let s = screen, let url = NSWorkspace.shared.desktopImageURL(for: s) {
            let mod = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
            key += "|" + url.path + "|\(mod)"
        }
        if let pic = Pipeline.accountPicture()?.tiffRepresentation { key += "|\(pic.count)" }
        return SHA256.hash(data: Data(key.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// The iMac doesn't have this Mac's lock screens yet: draw them (off the main thread) and send them.
    private func sendLockImages() {
        let hash = Self.lockLookHash()
        DispatchQueue.global(qos: .utility).async {
            var lines: [String] = []
            for state in ["idle", "waking", "typing", "noanswer"] {
                guard let jpg = Pipeline.makeIMacLockImage(state) else { return }
                lines.append("lockimg \(state) " + jpg.base64EncodedString())
            }
            let tf = DateFormatter(); tf.setLocalizedDateFormatFromTemplate("j")
            lines.append("lockclock " + (tf.dateFormat.contains("a") ? "12" : "24") + " " + TimeZone.current.identifier)
            lines.append("lockdone " + hash)
            self.q.async { for l in lines { self.send(l) } }
        }
    }

    static func networkCards() -> [String] {
        var out: [String] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return out }
        defer { freeifaddrs(list) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let i = p {
            let n = String(cString: i.pointee.ifa_name)
            if n.hasPrefix("en"), !out.contains(n) { out.append(n) }
            p = i.pointee.ifa_next
        }
        return out
    }

    /// The network card's hardware (MAC) address, e.g. "00:11:22:33:44:55".
    static func hardwareAddress(_ ifName: String) -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let i = p {
            if String(cString: i.pointee.ifa_name) == ifName, let a = i.pointee.ifa_addr, a.pointee.sa_family == UInt8(AF_LINK) {
                return a.withMemoryRebound(to: sockaddr_dl.self, capacity: 1) { dl -> String? in
                    let n = Int(dl.pointee.sdl_nlen), len = Int(dl.pointee.sdl_alen)
                    guard len == 6 else { return nil }
                    return withUnsafeBytes(of: dl.pointee.sdl_data) { raw -> String in
                        (0..<6).map { String(format: "%02x", raw[n + $0]) }.joined(separator: ":")
                    }
                }
            }
            p = i.pointee.ifa_next
        }
        return nil
    }

    // MARK: Decoding (graphics chip or processor on the iMac)

    @objc private func pickDecoding(_ item: NSMenuItem) {
        guard let key = item.representedObject as? String, key != (decodingOnGPU ? "gpu" : "cpu") else { return }
        UserDefaults.standard.set(key, forKey: "Decoding")
        log("decoding: \(key == "gpu" ? "graphics chip, 2048 x 1152" : "processor, 2560 x 1440"): restarting the picture")
        // the iMac's screen on this Mac changes size: the app comes straight back with the new one
        relaunchConnected = true
        NSApp.terminate(nil)
    }

    // MARK: Sound Delay (lip sync)

    private var soundDelayMenu: NSMenu?
    private var soundDelayMs: Int {
        get { UserDefaults.standard.integer(forKey: "SoundDelayMs") }
        set { UserDefaults.standard.set(newValue, forKey: "SoundDelayMs") }
    }

    @objc private func pickSoundDelay(_ item: NSMenuItem) {
        soundDelayMs = item.tag
        soundDelayMenu?.items.forEach { $0.state = $0.tag == item.tag ? .on : .off }
        applySoundDelay()
    }

    /// ⌃⌥⌘ + / − : the Sound Delay in 10 ms steps (−300 … +300), shown in the menu bar for a moment.
    func nudgeSoundDelay(_ by: Int) {
        let ms = max(-300, min(300, soundDelayMs + by))
        soundDelayMs = ms
        soundDelayMenu?.items.forEach { $0.state = $0.tag == ms ? .on : .off }
        applySoundDelay()
        guard let button = item.button else { return }
        button.title = ms > 0 ? " +\(ms) ms" : " \(ms) ms"
        button.imagePosition = .imageLeading
        flashToken &+= 1
        let token = flashToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.flashToken == token else { return }
            button.title = previewMode ? " Preview" : ""
            button.imagePosition = previewMode ? .imageLeading : .imageOnly
        }
    }
    private var flashToken = 0

    /// Above 0: the iMac's speakers wait (revive-control "sounddelay"); below 0: this Mac holds the picture back.
    private func applySoundDelay() {
        let ms = soundDelayMs
        sender.delayMs = max(0, -ms)
        q.async { self.send("sounddelay \(max(0, ms))") }
        log("lip sync: " + (ms >= 0 ? "sound waits \(ms) ms" : "picture waits \(-ms) ms"))
    }

    private func handlePasswordLine(_ line: String) {
        if line.hasPrefix("auth "), line != "auth ok", line != "auth failed" {
            let challenge = String(line.dropFirst(5))
            if candidates == nil {
                var c: [String] = []
                // only this iMac's own saved password: answering with every saved one let a fake "iMac" collect
                // them all for guessing offline (security audit 2026-12-15)
                if let own = ReviveKeychain.get(imacName) { c.append(own) }
                candidates = c
            }
            if !lastTryFailed, let pw = tryingPassword {
                send("auth \(reviveAuthAnswer(password: pw, challenge: challenge))")
                return
            }
            if let pw = candidates?.first {
                candidates?.removeFirst()
                tryingPassword = pw; userTyped = false; lastTryFailed = false
                send("auth \(reviveAuthAnswer(password: pw, challenge: challenge))")
                return
            }
            // In standby (not connecting) the menu's settings connection never asks: it stays without the iMac's
            // settings until the user connects (Connect Now, ⌘⌥F1, a key on the iMac). It asked every few seconds,
            // and Cancel restarted the standby, which asked again (Mike, 2026-12-18).
            if !started && !Handover.askingPassword {
                pendingChallenge = true
                if !standbyAuthLogged { log("\(imacName) wants its password: asked when connecting"); standbyAuthLogged = true }
                return
            }
            let wrong = lastTryFailed && userTyped
            if speakSteps {   // ⌘⌥F1 with no screen to see: the password field has focus, so it can be typed blind
                say(wrong ? L("Wrong password. Type the password for %@ again and press Return.", imacName)
                          : L("%@ needs its password. Type it and press Return.", imacName))
            }
            DispatchQueue.main.async {
                let pw = ReviveDialogs.askPassword(imac: self.imacName, wrong: wrong)
                self.q.async {
                    guard let pw else {
                        // Cancel means "don't connect": back to standby, and no automatic connecting to it for 10 min
                        // (it reconnected and asked again and again: Mike couldn't cancel, 2026-12-18)
                        log("\(self.imacName): password asked, cancelled: disconnecting (no automatic connecting for 10 min)")
                        autoConnectPausedUntil = Date().addingTimeInterval(600)
                        DispatchQueue.main.async { appActions.stopToStandby() }
                        return
                    }
                    self.tryingPassword = pw
                    self.userTyped = true
                    self.lastTryFailed = false
                    self.send("auth \(reviveAuthAnswer(password: pw, challenge: challenge))")
                }
            }
        } else if line == "auth failed" {
            log("\(imacName): wrong Revive Display password")
            if userTyped, tryingPassword == ReviveKeychain.get(imacName) { ReviveKeychain.delete(imacName) }
            tryingPassword = nil
            lastTryFailed = true
        } else if line == "auth ok" {
            if let pw = tryingPassword { ReviveKeychain.set(imacName, pw) }
            lastTryFailed = false
            log("\(imacName): password accepted")
        } else if line.hasPrefix("brightness "), !authed {
            authed = true                     // an iMac without password support: in at once
            flush()
        } else if line == "password yes" || line == "password no" {
            // Like plugging in a display: a Mac that connects wakes the iMac's screen (unless this Mac wants it asleep).
            // The screen stayed dark when another Mac had put it to sleep before (14" MacBook, 2026-12-18).
            if !authed { outbox.append("app \(Updater.appVersion)") }        // so the iMac doesn't take it for an app up to 0.59
            if !authed { outbox.append(imacAsleep ? "sleep" : "wake"); outbox.append("wifistatus"); sendWakeAndLockLook() }
            authed = true
            hasPassword = line == "password yes"
            DispatchQueue.main.async { self.passwordItem.title = self.hasPassword ? L("Change iMac Password…") : L("Set iMac Password…") }
            flush()
        } else if line == "airplay code yes" || line == "airplay code no" {
            let has = line == "airplay code yes"
            DispatchQueue.main.async { self.pinItem.title = has ? L("Change AirPlay Code…") : L("Set AirPlay Code…") }
        } else if line == "setpw ok" {
            let pw = newPasswordPending ?? ""
            newPasswordPending = nil
            if pw.isEmpty { ReviveKeychain.delete(imacName) } else { ReviveKeychain.set(imacName, pw) }
            hasPassword = !pw.isEmpty
            log("\(imacName): password \(pw.isEmpty ? "removed" : "changed")")
            DispatchQueue.main.async {
                self.passwordItem.title = self.hasPassword ? L("Change iMac Password…") : L("Set iMac Password…")
                ReviveDialogs.info(pw.isEmpty ? L("%@ has no password now", self.imacName) : L("%@'s password is set", self.imacName),
                                 pw.isEmpty ? "" : L("Other Macs need it to use %@. This Mac keeps it in its Keychain.", self.imacName))
            }
        } else if line.hasPrefix("pair "), !line.hasPrefix("pair added"), !line.hasPrefix("pair refused"),
                  !line.hasPrefix("pair removed"), !line.hasPrefix("pair proved") {
            // the iMac wants proof of this Mac's key ("only paired computers" is on, or we asked to prove it)
            let e = String(line.dropFirst(5))
            if !pairAnswered, let answer = ReviveIdentity.proof(challengeHex: e) { pairAnswered = true; send("pairproof \(answer)") }
        } else if line.hasPrefix("pairs ") {
            if let l = PairedList(line: line) { pairedList = l; DispatchQueue.main.async { self.rebuildPairMenu() } }
        } else if line.hasPrefix("pair added") {
            DispatchQueue.main.async { ReviveDialogs.info(L("This Mac is paired with %@", self.imacName),
                                                       L("It can connect even when only paired computers are allowed.")) }
        } else if line.hasPrefix("pair refused") {
            let why = String(line.dropFirst("pair refused".count)).trimmingCharacters(in: .whitespaces)
            log("\(imacName): pairing: \(why)")
            if why.hasPrefix("not paired") { pairNotPaired() }
            else if why.hasPrefix("pair this Mac first") {
                DispatchQueue.main.async { ReviveDialogs.info(L("Pair this Mac first"), L("Choose Pair This Mac, then switch on Only Paired Computers.")) }
            } else if why.hasPrefix("not on a direct cable") {
                if speakSteps { say(L("Connect this Mac to the iMac with an Ethernet cable or a Thunderbolt cable to pair it.")) }
                DispatchQueue.main.async { ReviveDialogs.info(L("Connect this Mac to the iMac with an Ethernet cable or a Thunderbolt cable to pair it.")) }
            }
        } else if line == "network chosen" {
            UserDefaults.standard.set(true, forKey: "WhoCanConnectChosen.\(imacName)")
        } else if line == "cable yes" || line == "cable no" {
            let yes = line == "cable yes"
            log(yes ? "\(imacName): this Mac is on a direct cable (drives, camera and microphones are allowed)"
                    : "\(imacName): this Mac is not on a direct cable, so the iMac gives it no drives, camera or microphones")
            DispatchQueue.main.async { self.onDirectCable = yes; self.cableHintSound.isHidden = yes; self.refreshDrivesMenu() }
        } else if line == "tbmac yes" || line == "tbmac no" {
            // the iMac compared this Mac's Thunderbolt ids with the Mac on its cable
            let yes = line == "tbmac yes"
            log(yes ? "\(imacName): this Mac is the one on its Thunderbolt cable (known by its Thunderbolt id)"
                    : "\(imacName): this Mac is not the one on its Thunderbolt cable")
            if yes { let n = imacName; DispatchQueue.main.async { ThunderboltScreen.remember(n) } }
        } else if line.hasPrefix("tbdisplay ") {
            let v = String(line.dropFirst("tbdisplay ".count))          // none: this iMac does not offer it
            DispatchQueue.main.async { self.tbDisplayItem.isHidden = v != "on" && v != "off"; self.tbDisplayItem.state = v == "on" ? .on : .off }
        } else if line.hasPrefix("firewall ") {
            let v = String(line.dropFirst("firewall ".count))
            if v == "refused" {
                if speakSteps { say(L("Connect this Mac to the iMac with an Ethernet cable or a Thunderbolt cable to change this.")) }
                DispatchQueue.main.async { ReviveDialogs.info(L("Connect this Mac to the iMac with an Ethernet cable or a Thunderbolt cable to change this.")) }
            } else {
                DispatchQueue.main.async { self.firewallItem.isEnabled = true; self.firewallItem.state = v == "on" ? .on : .off }
            }
        } else if line.hasPrefix("network ") {
            let v = String(line.dropFirst("network ".count))
            switch v {
            case "refused":
                if speakSteps { say(L("Connect this Mac to the iMac with an Ethernet cable or a Thunderbolt cable to change this.")) }
                DispatchQueue.main.async { ReviveDialogs.info(L("Connect this Mac to the iMac with an Ethernet cable or a Thunderbolt cable to change this.")) }
            case "closed":
                if speakSteps { say(L("%@ only connects with a cable. Use an Ethernet cable or a Thunderbolt cable.", imacName)) }
                DispatchQueue.main.async { ReviveDialogs.notice(L("%@ only connects with a cable", self.imacName),
                    L("Plug this Mac into the iMac with an Ethernet cable or a Thunderbolt cable. To let Macs on your Wi-Fi connect, choose Anyone on my Wi-Fi in the iMac menu, under Connection Security.")) }
            case "busy":
                if speakSteps { say(L("%@ is being used by a Mac with a cable.", imacName)) }
                DispatchQueue.main.async { ReviveDialogs.notice(L("%@ is being used by a Mac with a cable", self.imacName),
                    L("Anyone on the Wi-Fi can connect only when no Mac is connected with a cable.")) }
            default:
                networkAnswer = v
                DispatchQueue.main.async {
                    self.networkItem.isEnabled = true
                    self.cableOnlyItem.isEnabled = true; self.wifiOkItem.isEnabled = true
                    self.cableOnlyItem.state = v == "no" ? .on : .off
                    self.wifiOkItem.state = v == "yes" ? .on : .off
                    self.askWhoCanConnectOnce(v)
                }
            }
        } else if line.hasPrefix("name "), let d = Data(hexString: String(line.dropFirst(5))), let n = String(data: d, encoding: .utf8) {
            DispatchQueue.main.async { if n != self.imacName { log("iMac name: \(n)"); self.rename(n) } }
        } else if line.hasPrefix("boot ") {
            let auto = line.contains("auto=on")
            DispatchQueue.main.async {
                self.autoBootItem.isEnabled = true
                self.autoBootItem.state = auto ? .on : .off
            }
        } else if line == "restartmacos failed" {
            DispatchQueue.main.async {
                ReviveDialogs.info(L("%@ can't pick macOS by itself", self.imacName),
                                 L("Restart the iMac and hold the Option key, then pick macOS."))
            }
        } else if line.hasPrefix("typeahead "), let d = Data(base64Encoded: String(line.dropFirst(10))) {
            if let keys = TypeAhead.open(d), !keys.isEmpty { input.replay(keys) }
            else { log("type-ahead: nothing usable from the iMac") }
        } else if line == "lockhash need" {
            sendLockImages()
        } else if line.hasPrefix("panel ") {
            DispatchQueue.main.async { self.tbDisplayItem.isHidden = true; self.onDirectCable = nil; self.cableHintSound.isHidden = true }   // a new welcome: shown again by its "tbdisplay" line (an older iMac sends none)
            // the iMac's panel: a different size than the picture we make (another iMac model)? come back with the right one
            let panel = String(line.dropFirst("panel ".count))
            let had = UserDefaults.standard.string(forKey: "Panel")
            UserDefaults.standard.set(panel, forKey: "Panel")
            let want = pictureSize(panel: panel, gpu: decodingOnGPU)
            if (want.0 != options.width || want.1 != options.height) && !CommandLine.arguments.contains("--size") {
                log("iMac panel \(panel) (was \(had ?? "unknown")): picture \(want.0) x \(want.1), restarting the picture")
                DispatchQueue.main.async { relaunchConnected = true; NSApp.terminate(nil) }
            }
        } else if line.hasPrefix("language ") {
            // (sent by the iMac on every new connection: a good moment to set the Sound Delay too)
            DispatchQueue.main.async { self.applySoundDelay() }
            // the iMac's own screens (Ready, Shutting down, Restarting) follow this app's language
            let mine = Bundle.main.preferredLocalizations.first ?? "en"
            if String(line.dropFirst("language ".count)) != mine { log("iMac screens: language \(mine)"); send("setlang \(mine)") }
        } else if line.hasPrefix("version ") {
            let v = String(line.dropFirst("version ".count))
            DispatchQueue.main.async { self.imacVersion = v; Updater.shared.imacAnswers(version: v); self.refreshUpdates() }
        } else if line.hasPrefix("settings ") {
            var vals: [String: Bool] = [:]
            for kv in line.dropFirst(9).split(separator: " ") {
                let p = kv.split(separator: "=")
                if p.count == 2 { vals[String(p[0])] = p[1] == "on" }
            }
            DispatchQueue.main.async {
                for (k, i) in self.switchItems { i.isEnabled = true; i.state = (vals[k] ?? true) ? .on : .off }
            }
        } else if line.hasPrefix("wifi networks"), wifiScanAsked {
            wifiScanAsked = false
            let list: [ReviveDialogs.WifiNetwork] = line.split(separator: "\t").dropFirst().compactMap { f in
                let p = f.split(separator: ",")
                guard p.count >= 4, let d = Data(hexString: String(p[0])), let name = String(data: d, encoding: .utf8) else { return nil }
                return .init(name: name, secured: p[1] != "open", dBm: Int(p[2]) ?? -90, connected: p[3] == "1")
            }
            DispatchQueue.main.async { self.showWifiDialog(list) }
        } else if line.hasPrefix("wifi status ") {
            let p = line.split(separator: " ")
            let name = p.count > 2 && p[2] != "-" ? String(data: Data(hexString: String(p[2])) ?? Data(), encoding: .utf8) : nil
            let ip = p.count > 3 && p[3] != "-" ? String(p[3]) : nil
            wifiNow = name
            DispatchQueue.main.async { self.wifiItem.title = name.map { L("iMac Wi-Fi: %@…", $0 + (ip.map { " (\($0))" } ?? "")) } ?? L("iMac Wi-Fi…") }
        } else if line.hasPrefix("wifi connected ") || line.hasPrefix("wifi failed ") {
            wifiJoinTimeout?.cancel(); wifiJoinTimeout = nil
            let ok = line.hasPrefix("wifi connected ")
            let detail = String(line.dropFirst(ok ? "wifi connected ".count : "wifi failed ".count))
            log("\(imacName) Wi-Fi: \(line.dropFirst(5))")
            send("wifistatus")
            DispatchQueue.main.async {
                ReviveDialogs.info(ok ? L("%@ is on Wi-Fi", self.imacName) : L("%@ couldn't join the Wi-Fi", self.imacName),
                                 ok ? L("Address %@. AirPlay and Revive Display now work over Wi-Fi too.", detail) : detail)
            }
        } else if line.hasPrefix("airplay password ") {
            let st = String(line.dropFirst("airplay password ".count))
            DispatchQueue.main.async {
                self.airPwItem.toolTip = st == "unsupported" ? "unsupported" : nil
                self.airPwItem.title = st == "set" ? L("Change AirPlay Password…") : L("Set AirPlay Password…")
            }
        } else if line == "setpin ok" {
            DispatchQueue.main.async { ReviveDialogs.info(L("AirPlay code saved"), L("AirPlay to %@ restarts once to use it.", self.imacName)) }
        } else if line == "setpw failed" || line == "setpin failed" {
            DispatchQueue.main.async { ReviveDialogs.info(L("%@ didn't take the change", self.imacName)) }
        }
    }

    // MARK: Paired computers (optional, docs/plan-pairing.md)

    private func pairSubmenu() -> NSMenu {
        let m = NSMenu()
        let pair = NSMenuItem(title: L("Pair This Mac"), action: #selector(pairThisMac), keyEquivalent: "")
        pair.target = self
        m.addItem(pair)
        return m
    }

    /// Rebuilt whenever the iMac sends its list: Pair This Mac, one entry per paired computer (click to unpair), Unpair All,
    /// and the switch "Only Paired Computers".
    private func rebuildPairMenu() {
        let m = pairSubmenu()
        let mine = ReviveIdentity.publicKeyHex().flatMap { ReviveIdentity.fingerprintHex(publicKeyHex: $0) }
        if let l = pairedList, !l.computers.isEmpty {
            m.addItem(.separator())
            for c in l.computers {
                let it = NSMenuItem(title: L("Unpair %@…", c.name + (c.fingerprint == mine ? " " + L("(this Mac)") : "")),
                                    action: #selector(unpairOne(_:)), keyEquivalent: "")
                it.target = self; it.representedObject = c.fingerprint
                m.addItem(it)
            }
            m.addItem(.separator())
            let all = NSMenuItem(title: L("Unpair All Computers…"), action: #selector(unpairAll), keyEquivalent: "")
            all.target = self
            m.addItem(all)
        }
        onlyPairedItem.state = pairedList?.onlyPaired == true ? .on : .off
        pairMenuItem.submenu = m
    }

    @objc private func pairThisMac() {
        guard let pub = ReviveIdentity.publicKeyHex() else { ReviveDialogs.info(L("This Mac can't pair right now")); return }
        let name = hexUTF8(ReviveIdentity.computerName)
        q.async { self.send("pairadd \(pub) \(name)") }
    }

    @objc private func unpairOne(_ s: NSMenuItem) {
        guard let fp = s.representedObject as? String else { return }
        let name = pairedList?.computers.first { $0.fingerprint == fp }?.name ?? ""
        guard ReviveDialogs.confirm(L("Unpair %@?", name), L("It can only connect again if you pair it again.")) else { return }
        q.async { self.send("pairremove \(fp)") }
    }

    @objc private func unpairAll() {
        guard ReviveDialogs.confirm(L("Unpair all computers?"), L("Every computer on the list has to be paired again. Only paired computers is switched off.")) else { return }
        q.async { self.send("pairremove all") }
    }

    static let firewallBlurb = L("Off by default. When it is on, the iMac ignores every computer except a Mac plugged in with an Ethernet cable or a Thunderbolt cable. They can't even see it. AirPlay is off too. If you get locked out, hold Control, Option and P for 5 seconds on the iMac.")

    static let thunderboltBlurb = L("Off by default. When it is on, a Mac plugged into this iMac with a Thunderbolt cable sees it as a plain display, 1920 × 1080, with no app on that Mac. When Revive Display connects, it takes over with the sharp picture. Works on the 27-inch iMac from late 2015.")

    @objc private func toggleThunderboltDisplay() {
        let on = tbDisplayItem.state != .on
        log("Thunderbolt Display (display only) on the iMac: \(on ? "on" : "off")")
        q.async { self.send("tbdisplay \(on ? "on" : "off")") }
    }

    @objc private func toggleFirewall() {
        let on = firewallItem.state != .on
        q.async { self.send("firewall \(on ? "on" : "off")") }
    }

    @objc private func toggleOnlyPaired() {
        let on = !(pairedList?.onlyPaired ?? false)
        q.async {
            if on { self.pairAnswered = false; self.send("pairprove") }     // proves this Mac's key first: it must not lock itself out
            self.send("paironly \(on ? "on" : "off")")
        }
    }

    static let cableBlurb = L("Only a Mac plugged into the iMac with an Ethernet cable or a Thunderbolt cable can connect. Nobody else on your Wi-Fi or network can see it.")
    static let wifiBlurb = L("Any computer on the same Wi-Fi or network as the iMac can connect to it, but only when no Mac is connected with a cable. Choose this if your Mac and iMac are not connected by a cable.")

    @objc private func chooseCableOnly() { chooseWho(wifi: false) }
    @objc private func chooseAnyoneOnWifi() { chooseWho(wifi: true) }
    private func chooseWho(wifi: Bool) {
        UserDefaults.standard.set(true, forKey: "WhoCanConnectChosen.\(imacName)")
        q.async { self.send("netvisible \(wifi ? "on" : "off")") }
    }

    /// Asked once for an iMac that already uses the home network or Wi-Fi, when this version first sees it. Until
    /// the user picks, nothing changes: the iMac stays reachable as before. (A new install starts with a cable only.)
    private func askWhoCanConnectOnce(_ answer: String) {
        let key = "WhoCanConnectChosen.\(imacName)"
        guard answer == "yes", started, !UserDefaults.standard.bool(forKey: key), !whoDialogOpen,
              wifiNow != nil || linkKind == "Wi-Fi" || linkKind == "network" else { return }
        whoDialogOpen = true
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.icon = NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: nil)
        a.messageText = L("Who can connect to your iMac?")
        a.informativeText = L("Only with a cable") + "\n" + Self.cableBlurb + "\n\n" + L("Anyone on my Wi-Fi") + "\n" + Self.wifiBlurb
            + "\n\n" + L("You can change this any time in the iMac menu, under Connection Security.")
        a.addButton(withTitle: L("Only with a cable"))
        a.addButton(withTitle: L("Anyone on my Wi-Fi"))
        let r = a.runModal()
        whoDialogOpen = false
        chooseWho(wifi: r == .alertSecondButtonReturn)
    }
    private var whoDialogOpen = false

    /// The iMac only takes paired computers and this Mac is not one. Said in words (and spoken for ⌘⌥F1), not a dead end.
    private func pairNotPaired() {
        guard started, !pairRefusedShown else { return }
        pairRefusedShown = true
        if speakSteps { say(L("%@ only connects to paired computers. This Mac is not paired. Use the Ethernet cable or Thunderbolt cable and choose Pair This Mac.", imacName)) }
        DispatchQueue.main.async {
            let go = ReviveDialogs.confirm(L("%@ only connects to paired computers", self.imacName),
                                         L("This Mac is not paired. With an Ethernet cable or a Thunderbolt cable straight to the iMac, you can pair it now."),
                                         ok: L("Pair This Mac"))
            if go { self.pairThisMac() }
        }
    }

    @objc private func changePassword() {
        guard authed else { ReviveDialogs.info(L("Not connected to %@ yet", imacName)); return }
        guard let pw = ReviveDialogs.newPassword(imac: imacName, hasOne: hasPassword) else { return }
        q.async {
            self.newPasswordPending = pw
            self.send("setpw \(hexUTF8(pw))")
        }
    }

    /// "iMac Wi-Fi…": the iMac scans first (~4 s), then the list shows (handlePasswordLine "wifi networks").
    @objc private func changeWifi() {
        guard authed else { ReviveDialogs.info(L("Not connected to %@ yet", imacName)); return }
        wifiItem.title = L("iMac Wi-Fi: looking for networks…")
        q.async { self.wifiScanAsked = true; self.send("wifiscan") }
    }

    private func showWifiDialog(_ networks: [ReviveDialogs.WifiNetwork]) {
        wifiItem.title = wifiNow.map { L("iMac Wi-Fi: %@…", $0) } ?? L("iMac Wi-Fi…")
        let mine = CWWiFiClient.shared().interface()?.ssid()      // nil unless macOS shares it (Location Services)
        guard let w = ReviveDialogs.wifi(imac: imacName, networks: networks, macNetwork: mine) else { return }
        log("\(imacName) Wi-Fi: joining \(w.ssid)…")
        wifiItem.title = L("iMac Wi-Fi: joining %@…", w.ssid)
        q.async {
            self.wifiJoinTimeout?.cancel()
            let t = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.wifiJoinTimeout = nil
                log("\(self.imacName) Wi-Fi: no answer about \(w.ssid) after 60 s")
                self.send("wifistatus")      // the menu shows what the iMac is really on (once it's reachable again)
                DispatchQueue.main.async {
                    self.wifiItem.title = self.wifiNow.map { L("iMac Wi-Fi: %@…", $0) } ?? L("iMac Wi-Fi…")
                    ReviveDialogs.info(L("%@ didn't answer about the Wi-Fi", self.imacName),
                                     L("Look at iMac Wi-Fi in this menu in a minute: it shows the network the iMac is on."))
                }
            }
            self.wifiJoinTimeout = t
            self.q.asyncAfter(deadline: .now() + 60, execute: t)
            self.send("wifi \(hexUTF8(w.ssid)) \(hexUTF8(w.password))")
        }
    }

    @objc private func changeAirPlayPassword() {
        guard authed else { ReviveDialogs.info(L("Not connected to %@ yet", imacName)); return }
        if airPwItem.toolTip == "unsupported" {
            ReviveDialogs.info(L("%@ needs a Revive Display update for AirPlay passwords", imacName), L("Until then, use an AirPlay code (4 digits)."))
            return
        }
        guard let pw = ReviveDialogs.airPlayPassword(imac: imacName) else { return }
        q.async { self.send("setairpw \(hexUTF8(pw))") }
    }

    @objc private func changePin() {
        guard authed else { ReviveDialogs.info(L("Not connected to %@ yet", imacName)); return }
        guard let code = ReviveDialogs.airPlayCode(imac: imacName) else { return }
        q.async { self.send("setpin \(code.isEmpty ? "off" : code)") }
    }

    /// The iMac reports its brightness ("brightness N") when we connect: the slider starts there.
    private func read(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self else { return }
            if let data { self.incoming.append(data) }
            // whole lines only: a reply can arrive in several pieces
            if let nl = self.incoming.lastIndex(of: 0x0A), let text = String(data: self.incoming.prefix(through: nl), encoding: .utf8) {
                self.incoming.removeSubrange(self.incoming.startIndex...nl)
                self.handle(text)
            }
            if done || error != nil {
                self.retry(c)
            } else {
                self.read(c)
            }
        }
    }

    // MARK: preview (control queue): a pretend iMac that answers like revive-control

    private var previewWifi = "Home Wi-Fi"
    private var previewSwitches = ["camera": "on", "speakers": "on", "mic": "on"]
    private var previewAuto = "off"
    private func startPreview() {
        DispatchQueue.main.async {
            self.setStandby(false)
            self.setLink(kind: "Thunderbolt", address: "preview", name: "iMac (Preview)")
            self.setDelay(28)
        }
        q.asyncAfter(deadline: .now() + 0.3) {
            self.handle(["password no", "airplay code no", "airplay password off", "brightness 70", "volume 60", "version 0.46",
                         "boot auto=off macos=yes", "settings camera=on speakers=on mic=on", "language en",
                         "disks\tUSB Stick\tPhotos Backup"].joined(separator: "\n") + "\n")
        }
    }
    private func previewAnswer(_ line: String) {
        let p = line.split(separator: " ").map(String.init)
        var out: [String] = []
        switch p.first ?? "" {
        case "setpw": out = ["setpw ok", "password \(p.count > 1 ? "yes" : "no")"]
        case "setpin": out = ["setpin ok", "airplay code \(p.count > 1 && p[1] != "off" ? "yes" : "no")"]
        case "setairpw": out = ["airplay password \(p.count > 1 ? "set" : "off")"]
        case "wifi":
            if p.count > 1, let d = Data(hexString: p[1]), let n = String(data: d, encoding: .utf8) { previewWifi = n }
            out = ["wifi connected 192.168.1.42"]
        case "wifistatus": out = ["wifi status \(hexUTF8(previewWifi)) 192.168.1.42"]
        case "wifiscan":
            let nets = [(previewWifi, "wpa2", -48, 1), ("Neighbours", "wpa2", -71, 0), ("Café Guest", "open", -80, 0)]
            out = ["wifi networks\t" + nets.map { "\(hexUTF8($0.0)),\($0.1),\($0.2),\($0.3)" }.joined(separator: "\t")]
        case "set": if p.count > 2 { previewSwitches[p[1]] = p[2] }
            out = ["settings " + previewSwitches.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")]
        case "setname": out = ["name \(p.count > 1 ? p[1] : "")"]
        case "bootauto": previewAuto = p.count > 1 ? p[1] : "off"; out = ["boot auto=\(previewAuto) macos=yes"]
        case "restartmacos": previewNote("The iMac would now restart into macOS.")
        case "diag": out = ["diag " + Data("(preview: no iMac report)".utf8).base64EncodedString()]
        case "setlang": out = ["language \(p.count > 1 ? p[1] : "en")"]
        default: break
        }
        guard !out.isEmpty else { return }
        q.asyncAfter(deadline: .now() + 0.4) { self.handle(out.joined(separator: "\n") + "\n") }
    }

    /// Lines from the iMac (control queue).
    private func handle(_ text: String) {
        for line in text.split(separator: "\n") { self.handlePasswordLine(String(line)) }
        for line in text.split(separator: "\n") where line.hasPrefix("diag ") {
            let d = Data(base64Encoded: String(line.dropFirst(5))).flatMap { String(data: $0, encoding: .utf8) }
            self.diagWaiter?(d ?? "(the iMac's report could not be read)")
        }
        for line in text.split(separator: "\n") where line.hasPrefix("disks") && self.authed {
            // only plain drive names: they become paths on this Mac (security audit 2026-12-15)
            let names = line.split(separator: "\t", omittingEmptySubsequences: true).dropFirst().map(String.init)
                .filter { !$0.isEmpty && $0.count <= 120 && !$0.contains("/") && !$0.contains("..") && !$0.hasPrefix(".") }
            self.onDisks?(names)
            DispatchQueue.main.async { if names != self.driveNames { self.driveNames = names; self.refreshDrivesMenu() } }
        }
        for line in text.split(separator: "\n") where line.hasPrefix("brightness ") {
            if let v = Double(line.dropFirst("brightness ".count)) {
                DispatchQueue.main.async { self.slider.doubleValue = v }
            }
        }
        for line in text.split(separator: "\n") where line.hasPrefix("volume ") {
            if let v = Double(line.dropFirst("volume ".count)) {
                DispatchQueue.main.async { self.volumeSlider.doubleValue = v; self.volumeSlider.isEnabled = true }
            }
        }
    }
}

extension Data {
    init?(hexString: String) {
        var d = Data(); var i = hexString.startIndex
        while i < hexString.endIndex {
            let j = hexString.index(i, offsetBy: 2, limitedBy: hexString.endIndex) ?? hexString.endIndex
            guard let b = UInt8(hexString[i..<j], radix: 16) else { return nil }
            d.append(b); i = j
        }
        self = d
    }
}
