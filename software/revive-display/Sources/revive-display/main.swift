// revive-display: use an iMac running Revive Display as a display for this Mac.
//
// 1. Adds a display "iMac (Revive Display)" to macOS (System Settings ▸ Displays: arrange, mirror, resolution).
// 2. Captures it with ScreenCaptureKit, encodes it with the Mac's hardware H.264 encoder (low-latency mode).
// 3. Sends it over TCP to the iMac: over the Thunderbolt cable when there is one, else over the network.
//
// The display disappears again when this program quits (Ctrl-C).
import SystemConfiguration
import AppKit
import CoreImage
import ServiceManagement
import AVFoundation
import CoreAudio
import CoreMedia
import CoreVideo
import Foundation
import Network
import ScreenCaptureKit
import VideoToolbox
import CGVirtualDisplayPrivate
import ReviveStream

setvbuf(stdout, nil, _IOLBF, 0)
// Encryption (docs/plan-encryption.md): the keys of the iMacs this Mac knows are kept in the app's settings
SecureLinks.shared = SecureLinks(store: DefaultsKeyStore())
// the ⌘⌥F1 background part (HotkeyHelper): only the key watch, nothing else of the app
if CommandLine.arguments.contains("--hotkey-helper") { HotkeyHelper.run() }
if CommandLine.arguments.contains("--remove-camera") { CameraExtension.removeAndExit() }
/// Preview (--preview, or REVIVE_PREVIEW=1): every menu item and window, with a pretend "iMac (Preview)" built in.
/// Nothing connects, no screen is added, nothing on this Mac or any iMac is changed. For walking through the app.
let previewMode = CommandLine.arguments.contains("--preview") || ProcessInfo.processInfo.environment["REVIVE_PREVIEW"] != nil
if !previewMode && !Handover.isBridge { OldName.takeSettings() }      // from versions up to 0.59
if !previewMode { beTheOnlyCopy() }
/// Only one copy at a time: the one started last stays. Copies started before it are asked to quit (an update up to 0.63
/// left the old one running while its menu was open), get 12 s for it (drives are ejected), and are ended if they hang.
/// (The version before under its old ID isn't meant: Handover.)
func beTheOnlyCopy() {
    guard let id = Bundle.main.bundleIdentifier else { return }
    let me = getpid(), mine = NSRunningApplication.current.launchDate ?? Date()
    let before = NSRunningApplication.runningApplications(withBundleIdentifier: id).filter {
        $0.processIdentifier != me && $0.processIdentifier > 0 && ($0.launchDate ?? .distantPast) <= mine
    }
    // asked of the system each time: NSRunningApplication's own answer doesn't change before this app's run loop runs
    func left() -> [NSRunningApplication] { before.filter { kill($0.processIdentifier, 0) == 0 } }
    for _ in 0..<30 where !left().isEmpty { usleep(100_000) }       // it is usually quitting already
    guard !left().isEmpty else { return }
    log("\(left().count) earlier copy still running: asking it to quit")
    left().forEach { $0.terminate() }
    for _ in 0..<120 where !left().isEmpty { usleep(100_000) }
    guard !left().isEmpty else { return }
    log("it didn't quit: ending it")
    left().forEach { $0.forceTerminate() }
    for _ in 0..<20 where !left().isEmpty { usleep(100_000) }
}
func previewNote(_ what: String) {
    DispatchQueue.main.async { ReviveDialogs.info("Preview", what + "\n\n(Preview: nothing was changed.)") }
}

// MARK: - Options

struct Options {
    var host: String?
    var port: UInt16 = ReviveStream.port
    var width = 2560
    var height = 1440
    var hidpi = false
    var fps = 60
    var mbps = 40
    var captureMain = false
    /// The iMac's name as it last reported it (it can be renamed in the menu); "iMac" before the first connection.
    var name = UserDefaults.standard.string(forKey: "IMacName") ?? "iMac"
}

let usage = """
usage: revive-display [--host <iMac address>] [--size 2560x1440] [--hidpi] [--fps 60] [--mbps 40] [--main]

  --host    connect to this address (default: find the iMac by Bonjour; Thunderbolt cable preferred)
  --size    pixels of the new display and of the stream (default 2560x1440)
  --hidpi   offer the display's Retina ("looks like" half size) modes too
  --fps     frames per second (default 60)
  --mbps    video bit rate in Mbit/s (default 40)
  --main    no new display: send this Mac's main screen instead (mirror)
  --name    name of the new display on this Mac (default: the iMac's last known name)
"""

/// Decoding on the iMac (Mac menu ▸ Decoding): "gpu" = its graphics chip, which takes at most 2048 x 1152 (fast:
/// a few ms per frame); "cpu" = its processor at 2560 x 1440 (sharpest: 8-38 ms per frame). The iMac picks the
/// decoder by the stream's size by itself.
var decodingOnGPU: Bool { UserDefaults.standard.string(forKey: "Decoding") == "gpu" }

/// The picture's size for an iMac panel (it reports "panel WxH" when we connect; remembered as "Panel"):
/// 27" 5K 2560x1440 (2x; graphics chip 2048x1152), 21.5" 4K 2048x1152 (2x), 27" 2012-13 2560x1440 (1:1;
/// graphics chip 2048x1152), 21.5" 1080p 1920x1080 (1:1). The iMac's graphics chip decodes at most 2048x1152.
func pictureSize(panel: String?, gpu: Bool) -> (Int, Int) {
    switch panel ?? "5120x2880" {
    case "4096x2304": return (2048, 1152)
    case "1920x1080": return (1920, 1080)
    default: return gpu ? (2048, 1152) : (2560, 1440)
    }
}

func parseOptions() -> Options {
    var o = Options()
    (o.width, o.height) = pictureSize(panel: UserDefaults.standard.string(forKey: "Panel"), gpu: decodingOnGPU)
    var args = CommandLine.arguments.dropFirst().makeIterator()
    while let a = args.next() {
        switch a {
        case "--host": o.host = args.next()
        case "--port": o.port = UInt16(args.next() ?? "") ?? o.port
        case "--size":
            let p = (args.next() ?? "").split(separator: "x").compactMap { Int($0) }
            if p.count == 2 { o.width = p[0]; o.height = p[1] }
        case "--hidpi": o.hidpi = true
        case "--fps": o.fps = Int(args.next() ?? "") ?? o.fps
        case "--mbps": o.mbps = Int(args.next() ?? "") ?? o.mbps
        case "--main": o.captureMain = true
        case "--name": o.name = args.next() ?? o.name
        case "-h", "--help": print(usage); exit(0)
        case "--standby": break                 // see launchedAtLogin
        case "--stopped": break                 // with --standby: "Stop Revive Display" brought it back (no Connect at Login)
        case "--preview": break                 // see previewMode
        case "--setup": break                   // with --preview: shows the first-start window
        case "--hotkey", "--hotkey-second", "--hotkey-helper": break   // opened by ⌘⌥F1 while closed (HotkeyHelper)
        case "-UpdateBaseURL", "-UpdateTestInstall": _ = args.next()  // testing Check for Updates with a local release (UserDefaults reads it)
        case let x where x.hasPrefix("-psn_"): break   // older macOS adds a process serial number when opened
        default: print("unknown option \(a)\n\n\(usage)"); exit(2)
        }
    }
    return o
}

// MARK: - Virtual display

func makeVirtualDisplay(_ o: Options) -> CGVirtualDisplay? {
    let d = CGVirtualDisplayDescriptor()
    d.setDispatchQueue(DispatchQueue.main)
    d.name = o.name
    d.maxPixelsWide = UInt32(o.width)
    d.maxPixelsHigh = UInt32(o.height)
    d.sizeInMillimeters = CGSize(width: 597, height: 336)   // 27-inch 16:9
    d.vendorID = 0x5746                                     // "WF"
    d.productID = 0x0001
    d.serialNum = 1
    d.terminationHandler = { _, _ in log("the virtual display was removed by macOS") }
    let display = CGVirtualDisplay(descriptor: d)
    let s = CGVirtualDisplaySettings()
    s.hiDPI = o.hidpi ? 1 : 0
    s.modes = [CGVirtualDisplayMode(width: UInt(o.width), height: UInt(o.height), refreshRate: Double(o.fps))]
    guard display.apply(s) else { return nil }
    return display
}

// MARK: - Network

/// One TCP connection to a receiver, re-made whenever it drops.
final class Sender {
    private let q = DispatchQueue(label: "revive.display.net")
    private let lock = NSLock()
    private let host: String?
    private let port: UInt16
    private var conn: NWConnection?
    /// Automatic link choice: a link whose connection just failed or hung is skipped for 30 s, so the next try
    /// takes the next link (cable unplugged at the iMac, adapter without a path…) instead of the same one forever.
    private var tryingInterface: String?
    private var skipLink: (name: String, until: Date)?
    private func linkFailed() {
        guard ConnectionMode.current == .automatic, let n = tryingInterface else { return }
        skipLink = (n, Date().addingTimeInterval(30))
        log("link \(n) isn't answering: trying the next link for 30 s")
    }
    private var ready = false
    private var inFlight = 0
    private var sentBytes = 0
    var onConnected: (() -> Void)?
    /// The link died without a word (the silence watch): the HDMI fallback reacts at once (main thread).
    var onLinkLost: (() -> Void)?
    /// Which link the picture uses ("Thunderbolt", "Ethernet", "Wi-Fi"), the iMac's address on it, and its name:
    /// the controls and the drives follow the same link.
    var onLink: ((_ kind: String, _ address: String, _ name: String) -> Void)?

    init(host: String?, port: UInt16) {
        self.host = host
        self.port = port
    }

    func start() { q.async { self.connectOrBrowse() } }

    /// Automatic mode on a later-choice link (e.g. Wi-Fi after the Mac woke up, before the cable was seen): look
    /// every 10 s whether a network cable (or Thunderbolt, when on Wi-Fi) is there, and move.
    private func watchForBetterLink(_ c: NWConnection, now: String) {
        q.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, self.conn === c, ConnectionMode.current == .automatic, self.host == nil else { return }
            let b = IMacBrowser(.display)
            var better = false
            let current = self.linkRank
            b.onResults = { results in
                better = results.contains { r in r.interfaces.contains { Self.rank($0, tb: Self.thunderboltGeneration(r)) < current } }
            }
            b.start(queue: self.q)
            self.q.asyncAfter(deadline: .now() + 2) {
                b.cancel()
                guard self.conn === c else { return }
                if better { log("a better link to the iMac is there: moving"); self.drop(c) }
                else { self.watchForBetterLink(c, now: now) }
            }
        }
    }

    /// The picture's connection is up.
    var isConnected: Bool { lock.lock(); defer { lock.unlock() }; return ready }

    /// Connection ▸ changed in the menu: find the iMac again on the chosen link.
    func relink() { q.async { if let c = self.conn { self.drop(c) } } }

    /// A new frame is only encoded when the network keeps up; otherwise it is skipped (never queued).
    var canTakeFrame: Bool {
        lock.lock(); defer { lock.unlock() }
        return ready && inFlight < 3 + heldFrames
    }

    /// Frames the sound delay holds back on purpose (60 a second): they don't mean the link is busy.
    var heldFrames: Int { (max(0, delayMs) * 60 + 999) / 1000 }

    func takeSentBytes() -> Int {
        lock.lock(); defer { lock.unlock() }
        let n = sentBytes
        sentBytes = 0
        return n
    }

    /// Lip sync, Sound Delay below 0 (the sound arrives after the picture): the picture waits this long.
    var delayMs = 0

    /// A frame has left: there may be room for the next one.
    var onRoom: (() -> Void)?
    private var waitingToGo: [Data] = []

    func send(_ data: Data) {
        lock.lock(); inFlight += 1; waitingToGo.append(data); lock.unlock()
        let wait = delayMs
        let deadline: DispatchTime = wait > 0 ? .now() + .milliseconds(wait) : .now()
        q.asyncAfter(deadline: deadline) {
            // always the oldest one: when the delay was just made shorter, a newer frame must not overtake
            self.lock.lock()
            let next = self.waitingToGo.isEmpty ? nil : self.waitingToGo.removeFirst()
            self.lock.unlock()
            guard let data = next, let c = self.conn else { return }
            if self.firstUnanswered == nil { self.firstUnanswered = Date() }
            c.send(content: data, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                self.lock.lock()
                // (one from the connection before this one doesn't count: the count started again at 0)
                if self.conn === c { self.inFlight = max(0, self.inFlight - 1) }
                self.sentBytes += data.count
                self.lock.unlock()
                self.onRoom?()
                if let error {
                    log("send failed: \(error)")
                    self.drop(c)
                }
            })
        }
    }

    private func connectOrBrowse() {
        if let host {
            // (no key name for a host typed in: two iMacs can both be "10.47.0.1" on a Thunderbolt cable)
            let plan = SecureLinks.shared.planHost(host, plainPort: port, fallbackName: host)
            connect(to: .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: plan.port)!),
                    label: "\(host):\(port)", interface: nil, plan: plan, id: nil, offered: false)
        } else {
            browse()
        }
    }

    /// Automatic link order (Mike, 2026-12-14): Thunderbolt 3 over USB-C, Ethernet cable, Thunderbolt 2, Wi-Fi.
    /// The iMac says which Thunderbolt it has in its Bonjour TXT record ("tb=3" on 2017+, "tb=2"/"tb=1" before).
    static func thunderboltGeneration(_ r: NWBrowser.Result) -> Int {
        if case let .bonjour(txt) = r.metadata, let v = txt["tb"], let n = Int(v) { return n }
        return 0
    }
    static func rank(_ i: NWInterface, tb: Int) -> Int {
        if i.name.hasPrefix("bridge") { return tb >= 3 ? 0 : 2 }   // macOS calls the Thunderbolt link a "bridge"
        if i.type == .wiredEthernet { return 1 }
        if i.type == .wifi { return 3 }
        return 4
    }
    /// The rank of the link in use (see rank); a better one makes watchForBetterLink move.
    private var linkRank = 4

    /// This Mac has a cable plugged straight into another device: a wired port (or the Thunderbolt bridge) that is up
    /// with a self-assigned address (169.254.x.x). That is what an Ethernet or Thunderbolt cable to an iMac looks like.
    static func cablePluggedStraightIn() -> Bool {
        var wifi = Set<String>()
        for i in (SCNetworkInterfaceCopyAll() as? [SCNetworkInterface]) ?? [] {
            if SCNetworkInterfaceGetInterfaceType(i) == kSCNetworkInterfaceTypeIEEE80211, let n = SCNetworkInterfaceGetBSDName(i) { wifi.insert(n as String) }
        }
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return false }
        defer { freeifaddrs(list) }
        var p = list
        while let i = p {
            p = i.pointee.ifa_next
            let name = String(cString: i.pointee.ifa_name)
            guard let a = i.pointee.ifa_addr, a.pointee.sa_family == UInt8(AF_INET), i.pointee.ifa_flags & UInt32(IFF_RUNNING) != 0,
                  name.hasPrefix("en") || name.hasPrefix("bridge"), !wifi.contains(name) else { continue }
            let addr = a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            if addr & 0xffff == 0xfea9 { return true }          // 169.254.x.x (the address is in network byte order)
        }
        return false
    }
    /// When this search for an iMac began (nil: not searching). A plugged cable gets 15 s before Wi-Fi is taken.
    private var searchingSince: Date?
    /// The iMac this Mac was last connected to over a cable. When that connection ends (the iMac restarts: its cable
    /// link is down for a while), another iMac on Wi-Fi isn't taken in its place for 90 s. Mike's Air jumped to iMac3
    /// over Wi-Fi 4 s after iMac2 on the cable restarted, and came back a minute later (2026-12-23).
    private var cableIMac: String?
    /// The "not taking another iMac" line of browse() was written for this search (once, not every second).
    private var saidThunderboltWait = false

    private func browse() {
        log("looking for an iMac with Revive Display (Bonjour \(ReviveStream.bonjourType))…")
        if searchingSince == nil { searchingSince = Date() }
        let browser = IMacBrowser(.display)
        var found: [NWBrowser.Result] = []
        browser.onResults = { results in found = Array(results) }
        browser.start(queue: q)
        q.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            browser.cancel()
            // an iMac with encryption announces two twins: the encrypted one is taken (docs/plan-encryption.md)
            let (offeredNames, idsByName) = IMacBrowser.encryptionOffers(found)
            found = IMacBrowser.choose(found)
            guard !found.isEmpty else {
                self.q.asyncAfter(deadline: .now() + 1) { self.browse() }
                return
            }
            // Several iMacs answer: the one this Mac used last comes first, so on equal links (two iMacs over Wi-Fi) it is
            // the one taken. Mike, 2026-12-24: plugged into iMac3 as a plain Thunderbolt display (no network on the
            // cable then), the app connected to iMac1 over Wi-Fi at login. A better link still wins (cable before Wi-Fi).
            // (Not the menu's saved name: the settings connection goes to the first iMac found and renames it; it said
            // iMac1 while the picture had last been on iMac3, 2026-12-24 22:12.)
            // Stronger than "used last": an iMac that is this Mac's Thunderbolt screen right now (display only) says in
            // the screen's serial number which iMac it is (ThunderboltScreen). That one is taken and no other: while it
            // has not answered on the network yet, the search goes on (the 35 s limit of a start still ends it).
            let names = found.compactMap { IMacBrowser.name($0) }
            let onThunderbolt = ThunderboltScreen.onCable(among: names)
            if onThunderbolt == nil, !ThunderboltScreen.attached().isEmpty {
                if !self.saidThunderboltWait {
                    self.saidThunderboltWait = true
                    log("an iMac is this Mac's Thunderbolt screen (display only) and has not answered on the network yet (answering: \(Set(names).sorted().joined(separator: ", "))): not taking another iMac")
                }
                self.q.asyncAfter(deadline: .now() + 1) { self.browse() }
                return
            }
            self.saidThunderboltWait = false
            let lastUsed = onThunderbolt ?? UserDefaults.standard.string(forKey: "LastPictureIMac") ?? ""
            let isLast = { (r: NWBrowser.Result) in IMacBrowser.name(r)?.caseInsensitiveCompare(lastUsed) == .orderedSame }
            if onThunderbolt != nil {
                if found.contains(where: { !isLast($0) }) { log("several iMacs answer: \(lastUsed) is this Mac's Thunderbolt screen, only that one is taken") }
                found = found.filter(isLast)
            } else if !lastUsed.isEmpty, found.contains(where: isLast), found.contains(where: { !isLast($0) }) {
                let others = Set(found.filter { !isLast($0) }.compactMap { IMacBrowser.name($0) }).sorted().joined(separator: ", ")
                log("several iMacs answer (\(lastUsed), \(others)): \(lastUsed), used last, comes first")
                found = found.filter(isLast) + found.filter { !isLast($0) }
            }
            // Thunderbolt cable first (macOS calls it a "bridge"), then wired, then anything (Wi-Fi) — or only the
            // link chosen in the menu (Connection ▸ …).
            if let s = self.skipLink, s.until < Date() { self.skipLink = nil }
            let skip = ConnectionMode.current == .automatic ? self.skipLink?.name : nil
            func usable(_ i: NWInterface) -> Bool { i.name != skip }
            let onCable = found.lazy.compactMap { r in r.interfaces.first { $0.name.hasPrefix("bridge") && usable($0) }.map { (r, $0) } }.first
            // (macOS reports the Thunderbolt bridge as "wired" too: a real cable is wired and not a bridge)
            let wired = found.lazy.compactMap { r in r.interfaces.first { $0.type == .wiredEthernet && !$0.name.hasPrefix("bridge") && usable($0) }.map { (r, $0) } }.first
            let wifi = found.lazy.compactMap { r in r.interfaces.first { $0.type == .wifi && usable($0) }.map { (r, $0) } }.first
            let choice: (NWBrowser.Result, NWInterface?)?
            switch ConnectionMode.current {
            case .thunderbolt: choice = onCable
            case .cable: choice = wired
            case .wifi: choice = wifi
            case .automatic:
                let all = found.flatMap { r in r.interfaces.filter(usable).map { (r, $0) } }
                let best = all.min { Self.rank($0.1, tb: Self.thunderboltGeneration($0.0)) < Self.rank($1.1, tb: Self.thunderboltGeneration($1.0)) }
                var pick = best.map { ($0.0, Optional($0.1)) } ?? (found[0], nil)
                // A cable always beats Wi-Fi, and Wi-Fi never leads to ANOTHER iMac than the one on the cable (Mike,
                // 2026-12-23: the MacBook was plugged into iMac2 and connected to iMac3 over Wi-Fi).
                let overWifi = pick.1.map { $0.type == .wifi } ?? true
                if overWifi, let skip {
                    // the cable's connection failed a moment ago: Wi-Fi only to that same iMac, else the cable again
                    let onCable = found.filter { r in r.interfaces.contains { $0.name == skip } }
                    let same = onCable.contains { IMacBrowser.name($0) != nil && IMacBrowser.name($0) == IMacBrowser.name(pick.0) }
                    if let c = onCable.first, !same, let i = c.interfaces.first(where: { $0.name == skip }) {
                        log("the iMac on the cable (\(IMacBrowser.name(c) ?? "?")) didn't answer; \(IMacBrowser.name(pick.0) ?? "?") on Wi-Fi is another iMac: trying the cable again")
                        self.skipLink = nil
                        pick = (c, i)
                    }
                } else if overWifi, let mine = self.cableIMac, IMacBrowser.name(pick.0) != mine,
                          let since = self.searchingSince, Date().timeIntervalSince(since) < 90 {
                    // the iMac on the cable has just gone (restarting?): not another iMac in its place
                    log("\(mine) was on the cable a moment ago: waiting for it, not taking \(IMacBrowser.name(pick.0) ?? "?") over Wi-Fi")
                    self.q.asyncAfter(deadline: .now() + 2) { self.browse() }
                    return
                } else if overWifi, Self.cablePluggedStraightIn(), let since = self.searchingSince, Date().timeIntervalSince(since) < 15 {
                    // a cable is plugged in, but no iMac has answered on it yet (it may still be starting)
                    log("a cable is plugged in and no iMac answers on it yet: waiting for it before Wi-Fi is used (\(IMacBrowser.name(pick.0) ?? "?") is on Wi-Fi)")
                    self.q.asyncAfter(deadline: .now() + 1) { self.browse() }
                    return
                }
                choice = pick
            }
            if let (r, i) = choice, let i { self.linkRank = Self.rank(i, tb: Self.thunderboltGeneration(r)) } else { self.linkRank = 4 }
            guard let (pick, iface) = choice else {
                log("no \(ConnectionMode.current.title) link to the iMac yet: still looking")
                self.q.asyncAfter(deadline: .now() + 2) { self.browse() }
                return
            }
            var name = "\(pick.endpoint)"
            if case let .service(n, _, _, _) = pick.endpoint { name = n }
            let plan = SecureLinks.shared.planBonjour(name: name, id: idsByName[name], secureEndpoint: IMacBrowser.isSecure(pick),
                                                      secureOffered: offeredNames.contains(name), plainPort: ReviveStream.port)
            self.connect(to: pick.endpoint, label: name, interface: iface, plan: plan, id: idsByName[name], offered: offeredNames.contains(name))
        }
    }

    private func connect(to endpoint: NWEndpoint, label: String, interface: NWInterface?, plan: SecureLinks.Plan, id: String?, offered: Bool) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        // encrypted (TLS 1.3, the iMac's key checked) or plain, as the plan says; the plan is told how the try ended
        let params = SecureLinks.shared.parameters(for: plan, tcp: tcp)
        if let interface { params.requiredInterface = interface }
        tryingInterface = interface?.name
        let c = NWConnection(to: endpoint, using: params)
        conn = c
        c.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                let iface = c.currentPath?.availableInterfaces.first
                let via = iface?.name ?? "?"
                let kind = via.hasPrefix("bridge") ? "Thunderbolt cable" : "network"
                log("connected to \(label) over the \(kind) (\(via)), \(plan.useTLS ? "encrypted" : "not encrypted")")
                SecureLinks.shared.opened(plan)
                self.searchingSince = nil
                self.cableIMac = iface.map { $0.type == .wifi } ?? true ? nil : label
                // The iMac used last (browse() takes it first when several answer): noted at once over a cable, over Wi-Fi
                // only once the connection has held for a minute (iMac1 took the picture for 54 s and dropped it).
                let overWifi = iface.map { $0.type == .wifi } ?? true
                if !overWifi { UserDefaults.standard.set(label, forKey: "LastPictureIMac") }
                else { self.q.asyncAfter(deadline: .now() + 60) { [weak self] in if self?.conn === c { UserDefaults.standard.set(label, forKey: "LastPictureIMac") } } }
                DispatchQueue.main.async { CameraExtension.shared.switchOn() }
                let link = via.hasPrefix("bridge") ? "Thunderbolt" : iface?.type == .wifi ? "Wi-Fi" : iface?.type == .wiredEthernet ? "Ethernet" : "network"
                // The iMac's network name: its name with anything but letters, digits and "-" as "-" (revive-name),
                // "Shop 2" → Shop-2.local
                let slug = label.map { $0.isLetter || $0.isNumber || $0 == "-" ? String($0) : "-" }.joined()
                    .replacingOccurrences(of: "--", with: "-").trimmingCharacters(in: CharacterSet(charactersIn: "-"))
                var address = "\(slug.isEmpty ? "iMac" : slug).local"
                if via.hasPrefix("bridge") { address = "10.47.0.1" }       // Revive Display's fixed Thunderbolt address
                else if case let .hostPort(h, _)? = c.currentPath?.remoteEndpoint {
                    switch h {
                    case .ipv4(let a): address = "\(a)"
                    case .ipv6(let a):
                        // link-local (fe80::…%en10) only works with its port: keep the name for those
                        if !"\(a)".lowercased().hasPrefix("fe80") && !"\(a)".contains("%") { address = "[\(a)]" }
                    default: break
                    }
                }
                // the keyboard, mouse and settings connect by this address: they ask what is known about this iMac
                SecureLinks.shared.noteIMac(address: address, name: label, id: id, advertised: offered || plan.useTLS)
                self.onLink?(link, address, label)
                if self.linkRank > 0 { self.watchForBetterLink(c, now: link) }   // only Thunderbolt 3 is the best
                self.lock.lock(); self.ready = true; self.inFlight = 0; self.waitingToGo.removeAll(); self.lock.unlock()
                self.ackBytes.removeAll()
                self.lastHeard = Date(); self.heardAny = false; self.firstUnanswered = nil
                self.watchForClose(c)
                self.watchForSilence(c)
                self.onConnected?()
            case .failed(let error):
                log("connection to \(label) failed: \(error)")
                SecureLinks.shared.failed(plan)
                // a reset means the iMac answered (its display just restarted): the link is fine, keep it
                if case .posix(let code) = error, code == .ECONNRESET {} else { self.linkFailed() }
                self.drop(c)
            case .waiting(let error):
                log("waiting for \(label): \(error)")
                SecureLinks.shared.failed(plan)
                self.linkFailed()
                self.drop(c)
            default:
                break
            }
        }
        c.start(queue: q)
        // A connection attempt that hangs (never ready, never failed) must not block forever.
        q.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.conn === c else { return }
            self.lock.lock(); let ok = self.ready; self.lock.unlock()
            if !ok {
                log("connection to \(label) timed out, trying again")
                SecureLinks.shared.failed(plan)
                self.linkFailed()
                self.drop(c)
            }
        }
    }

    /// The display sends back 4-byte frame numbers when frames reach the glass (direct output only);
    /// a read ending means it closed the connection.
    var onFrameShown: ((UInt32) -> Void)?
    private var ackBytes = Data()
    private func watchForClose(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data {
                self.lastHeard = Date(); self.heardAny = true; self.firstUnanswered = nil
                self.ackBytes.append(data)
                while self.ackBytes.count >= 4 {
                    let b = [UInt8](self.ackBytes.prefix(4))
                    self.ackBytes.removeFirst(4)
                    self.onFrameShown?(UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3]))
                }
            }
            if isComplete || error != nil {
                log("the display closed the connection")
                self.drop(c)
            } else {
                self.watchForClose(c)
            }
        }
    }

    /// A link that dies without a word (cable pulled, the iMac's network gone): TCP keeps the connection "up" for
    /// minutes and nothing else notices (49 s until the link came back, 2026-12-18 TEST + Air: no HDMI fallback). The
    /// iMac answers every frame it shows (at least about once a second, the Mac sends a frame a second when nothing
    /// moves): silence for 2.5 s means the link is gone. Only once it has answered on this connection (an iMac that
    /// never answers, e.g. the old window path, is left alone).
    private var lastHeard = Date()
    private var heardAny = false
    /// The first frame sent since the iMac last answered (nil: everything answered). On the connection queue.
    private var firstUnanswered: Date?
    private func watchForSilence(_ c: NWConnection) {
        q.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.conn === c else { return }
            // Silence only counts while something was sent: a Mac that sleeps sends nothing and hears nothing, and
            // its wake used to be taken for a dead link (HDMI, a restart, 20 s to the picture, 2026-12-18).
            if self.heardAny, let since = self.firstUnanswered, Date().timeIntervalSince(since) > 2.5 {
                log("no answer from the iMac for 2.5 s after sending: the link is gone")
                self.drop(c)                // not linkFailed(): that would keep the same cable off for 30 s once it's back
                DispatchQueue.main.async { self.onLinkLost?() }
                return
            }
            self.watchForSilence(c)
        }
    }

    private func drop(_ c: NWConnection) {
        q.async {
            guard self.conn === c else { return }
            self.lock.lock(); self.ready = false; self.lock.unlock()
            c.cancel()
            self.conn = nil
            self.q.asyncAfter(deadline: .now() + 1) { self.connectOrBrowse() }
        }
    }
}

// MARK: - Encoder

/// Converts one encoded frame from VideoToolbox's length-prefixed form to Annex B (start codes),
/// with SPS/PPS in front of key frames and an access unit delimiter at the end.
func isKeyFrame(_ sb: CMSampleBuffer) -> Bool {
    let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]]
    return !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
}

func annexB(_ sb: CMSampleBuffer) -> Data? {
    guard let block = CMSampleBufferGetDataBuffer(sb) else { return nil }
    var out = Data()
    if isKeyFrame(sb), let fd = CMSampleBufferGetFormatDescription(sb) {
        var count = 0
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                           parameterSetSizeOut: nil, parameterSetCountOut: &count,
                                                           nalUnitHeaderLengthOut: nil)
        for i in 0..<count {
            var ptr: UnsafePointer<UInt8>?
            var size = 0
            if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                                                                  parameterSetSizeOut: &size, parameterSetCountOut: nil,
                                                                  nalUnitHeaderLengthOut: nil) == noErr, let ptr {
                out.append(contentsOf: ReviveStream.startCode)
                out.append(NoReorder.mark(Data(bytes: ptr, count: size)))   // only the SPS changes
            }
        }
    }
    let total = CMBlockBufferGetDataLength(block)
    var avcc = Data(count: total)
    let status = avcc.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: total, destination: $0.baseAddress!) }
    guard status == kCMBlockBufferNoErr else { return nil }
    var i = 0
    while i + 4 <= total {
        let n = Int(avcc[i]) << 24 | Int(avcc[i + 1]) << 16 | Int(avcc[i + 2]) << 8 | Int(avcc[i + 3])
        i += 4
        guard n > 0, i + n <= total else { break }
        out.append(contentsOf: ReviveStream.startCode)
        out.append(avcc[i..<(i + n)])
        i += n
    }
    out.append(contentsOf: ReviveStream.accessUnitDelimiter)
    return out
}

final class Encoder {
    private let session: VTCompressionSession
    private let lock = NSLock()
    private var wantKeyFrame = true
    private var encoded = 0
    private let output: (Data) -> Void

    init?(width: Int, height: Int, fps: Int, mbps: Int, output: @escaping (Data) -> Void) {
        self.output = output
        func create(_ spec: [CFString: Any]) -> (VTCompressionSession?, OSStatus) {
            var s: VTCompressionSession?
            let status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                                    codecType: kCMVideoCodecType_H264,
                                                    encoderSpecification: spec as CFDictionary,
                                                    imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                    outputCallback: nil, refcon: nil, compressionSessionOut: &s)
            return (s, status)
        }
        // Frames in 4 slices: the iMac decodes the slices of one frame on all 4 cores at once (one core per whole
        // frame took 8-10 ms, key frames 27-38 ms, 2026-12-16). Apple's low-latency mode can't cut slices (it refuses
        // MaxH264SliceBytes and hangs on NumberOfSlices: every frame went out as one piece until 2026-12-22); the
        // normal mode can, at the same speed, size and sharpness (measured on an M2). An encoder without slices, and
        // Intel Macs (not measured there): the low-latency mode, as before.
        var s: VTCompressionSession?
        var status: OSStatus = noErr
        var sliced = false
        #if arch(arm64)
        (s, status) = create([:])
        if let n = s, status == noErr {
            sliced = VTSessionSetProperty(n, key: "NumberOfSlices" as CFString, value: NSNumber(value: 4)) == noErr
            // A floor for the quality. Without it this mode keeps polishing a picture that stands still: each repeat
            // (one a second) cost 50 to 350 kB for 17 repeats in a test, and on Mike's Air 5 to 11 Mbit/s with nothing
            // moving, each taking the iMac 60 ms to decode (2026-12-23). With QP 16 as the best the repeats shrink to a
            // few kB after 10. QP 16 is finer than the eye sees at 40 Mbit/s. (macOS 13 and later; ignored before.)
            if sliced { _ = VTSessionSetProperty(n, key: "MinAllowedFrameQP" as CFString, value: NSNumber(value: 16)) }
        }
        #endif
        if !sliced {
            if let n = s { VTCompressionSessionInvalidate(n) }
            (s, status) = create([kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true])
        }
        guard status == noErr, let s else {
            log("could not start the H.264 encoder (\(status))")
            return nil
        }
        session = s
        func set(_ key: CFString, _ value: CFTypeRef) {
            let r = VTSessionSetProperty(s, key: key, value: value)
            if r != noErr { log("encoder: \(key) not set (\(r))") }
        }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_ConstrainedHigh_AutoLevel)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: mbps * 1_000_000))
        set(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: fps))
        // Whole pictures only seldom: they are 10 to 20 times bigger and made a small hitch every 4 s. Nothing gets lost
        // on the way (TCP), and a display that connects gets one at once (requestKeyFrame). 10 s: a picture the iMac's
        // graphics chip decoded wrongly is repaired by then.
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: fps * 10))
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: 10))
        #if arch(x86_64)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxH264SliceBytes, value: NSNumber(value: 24_000))
        #endif
        // every frame out at once (not every encoder has this setting; those do it anyway)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: NSNumber(value: 0))
        log("encoder: \(sliced ? "4 slices" : "whole frames, low-latency mode")")
        VTCompressionSessionPrepareToEncodeFrames(s)
    }

    func requestKeyFrame() {
        lock.lock(); wantKeyFrame = true; lock.unlock()
    }

    func takeEncodedCount() -> Int {
        lock.lock(); defer { lock.unlock() }
        let n = encoded
        encoded = 0
        return n
    }

    /// When each frame (numbered in stream order since the connection started) was captured.
    private var captureTimes: [UInt32: UInt64] = [:]
    private var nextFrameNo: UInt32 = 0
    private var delays: [Double] = []
    private var lastShown = Date.distantPast
    private var lastShownNo: UInt32?
    private var lastOut = Date.distantPast
    /// A new connection starts with a whole picture: one still in the encoder from before can't be decoded there, isn't
    /// counted by the iMac, and all numbers after it would be off by one.
    private var waitForKeyFrame = false

    func resetFrameNumbers() {
        lock.lock(); defer { lock.unlock() }
        nextFrameNo = 0; captureTimes.removeAll(); lastShown = .distantPast; lastShownNo = nil; waitForKeyFrame = true
    }

    /// The encoder has stopped working for good (macOS ended it, e.g. around sleep): a new one is needed.
    var onBroken: (() -> Void)?
    private var errors = 0
    private func failed(_ status: OSStatus, key: Bool) {
        lock.lock()
        if key { wantKeyFrame = true }                     // the whole picture that was asked for didn't come: ask again
        errors += 1
        let n = errors
        lock.unlock()
        if n == 1 { log("encoder: a picture failed (\(status))") }
        if n == 1 && status == kVTInvalidSessionErr || n == 10 { onBroken?() }
    }
    func close() { VTCompressionSessionInvalidate(session) }

    /// Pictures pile up on the way (a slow link's buffers): more than 6 sent and not on the glass yet. Only while the
    /// iMac keeps answering: when it is busy with something else (waking its screen) pictures go on as before.
    func isBehind(held: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return captureTimes.count > 6 + held && Date().timeIntervalSince(lastShown) < 0.5
    }

    /// The display says frame `n` is on the glass: capture → glass delay in ms.
    func frameShown(_ n: UInt32) {
        let now = mach_absolute_time()
        lock.lock(); defer { lock.unlock() }
        lastShown = Date()
        lastShownNo = n
        if n >= nextFrameNo { nextFrameNo = n &+ 1 }        // a new encoder on a running connection: the iMac counts on
        guard let t = captureTimes.removeValue(forKey: n) else { return }
        var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
        delays.append(Double(now - t) * Double(tb.numer) / Double(tb.denom) / 1_000_000)
        captureTimes = captureTimes.filter { $0.key > n }   // older frames were skipped by the display
    }

    func takeDelays() -> [Double] {
        lock.lock(); defer { lock.unlock() }
        let d = delays; delays.removeAll(); return d
    }

    func encode(_ pixels: CVPixelBuffer, captured: UInt64 = mach_absolute_time()) {
        lock.lock(); let key = wantKeyFrame; wantKeyFrame = false; lock.unlock()
        let props: CFDictionary? = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue!] as CFDictionary : nil
        let pts = CMClockGetTime(CMClockGetHostTimeClock())
        let taken = VTCompressionSessionEncodeFrame(session, imageBuffer: pixels, presentationTimeStamp: pts, duration: .invalid,
                                                    frameProperties: props, infoFlagsOut: nil) { [weak self] status, _, sb in
            guard let self else { return }
            guard status == noErr, let sb, let data = annexB(sb) else { self.failed(status, key: key); return }
            self.lock.lock()
            self.errors = 0
            if self.waitForKeyFrame && !isKeyFrame(sb) { self.lock.unlock(); return }
            self.waitForKeyFrame = false
            self.encoded += 1
            // Nothing sent for a while, the iMac has answered since, and some are still open: those were never shown
            // (it couldn't decode them) and it didn't count them. Go on from its count, or the Mac would take the
            // link for busy from then on.
            let now = Date()
            if let n = self.lastShownNo, now.timeIntervalSince(self.lastOut) > 0.4, self.lastShown > self.lastOut, !self.captureTimes.isEmpty {
                self.captureTimes.removeAll(); self.nextFrameNo = n &+ 1
            }
            self.lastOut = now
            if self.captureTimes.count > 600 { self.captureTimes.removeAll() }   // a display that never answers
            self.captureTimes[self.nextFrameNo] = captured
            self.nextFrameNo &+= 1
            self.lock.unlock()
            self.output(data)
        }
        if taken != noErr { failed(taken, key: key) }
    }
}

// MARK: - Capture → encode → send

final class Pipeline: NSObject, SCStreamOutput, SCStreamDelegate {
    private let q = DispatchQueue(label: "revive.display.capture")
    private let sender: Sender
    private var encoder: Encoder?
    private var stream: SCStream?
    private var captureConfig: SCStreamConfiguration?

    /// The iMac draws the pointer itself (or stopped doing so): the picture leaves it out (or puts it back).
    func setShowsCursor(_ on: Bool) {
        q.async {
            guard let s = self.stream, let c = self.captureConfig, c.showsCursor != on else { return }
            c.showsCursor = on
            s.updateConfiguration(c) { error in if let error { log("pointer in the picture: \(error.localizedDescription)") } }
        }
    }
    private var lastPixels: CVPixelBuffer?
    private var lastEncode = Date.distantPast
    /// The Mac is locked: macOS doesn't let screen capture see the lock screen, so the iMac gets this card instead
    /// ("Your Mac is locked: type your password and press Return"); the typing still reaches the lock screen.
    private var locked = false
    private var lockedCard: CVPixelBuffer?
    private var skipped = 0
    private var timer: DispatchSourceTimer?

    init(sender: Sender) {
        self.sender = sender
        super.init()
        sender.onFrameShown = { [weak self] n in
            self?.encoder?.frameShown(n)
            self?.q.async { self?.sendOwed() }
        }
        sender.onRoom = { [weak self] in self?.q.async { self?.sendOwed() } }
        sender.onConnected = { [weak self] in
            // New receiver: start it with a key frame right away, even if the screen is still.
            self?.q.async {
                self?.encoder?.resetFrameNumbers()
                self?.encoder?.requestKeyFrame()
                self?.resendLast()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { if self?.sender.isConnected == true { menuBar.hello() } }
        }
    }

    func start(display: SCDisplay, width: Int, height: Int, fps: Int, mbps: Int) async throws {
        guard let enc = makeEncoder(width: width, height: height, fps: fps, mbps: mbps) else { exit(1) }
        encoder = enc
        captureTarget = (display, width, height, fps)
        try await startCapture()

        // macOS only delivers frames when something on screen changes: repeat the last one now and then,
        // so a receiver that joins (or lost a frame) never waits for the screen to change.
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 1, repeating: 0.5)
        t.setEventHandler { [weak self] in
            guard let self, Date().timeIntervalSince(self.lastEncode) > 1 else { return }
            self.resendLast()
        }
        t.resume()
        timer = t
    }

    private func makeEncoder(width: Int, height: Int, fps: Int, mbps: Int) -> Encoder? {
        let enc = Encoder(width: width, height: height, fps: fps, mbps: mbps, output: { [weak self] data in self?.sender.send(data) })
        enc?.onBroken = { [weak self, weak enc] in
            // a moment later: at most one new encoder a second if macOS has none to give right now
            self?.q.asyncAfter(deadline: .now() + 1) {
                guard let self, let enc, self.encoder === enc else { return }
                guard let new = self.makeEncoder(width: width, height: height, fps: fps, mbps: mbps) else { enc.onBroken?(); return }
                log("encoder: started again")
                enc.close()
                self.encoder = new
                self.resendLast()
            }
        }
        return enc
    }

    private var captureTarget: (display: SCDisplay, width: Int, height: Int, fps: Int)?

    private func startCapture() async throws {
        guard let (display, width, height, fps) = captureTarget else { return }
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.queueDepth = 3
        config.showsCursor = !pointerOnIMac   // the iMac draws its own pointer (Input.swift): not in the picture then
        captureConfig = config
        let s = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: config, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: q)
        try await s.startCapture()
        stream = s
    }

    func setLocked(_ on: Bool) {
        q.async {
            guard on != self.locked else { return }
            self.locked = on
            if on, let t = self.captureTarget {
                self.lockedDots = 0
                let t0 = Date()
                self.lockBase = Self.makeLockedBase(width: t.width, height: t.height)
                self.lockBaseMinute = Calendar.current.component(.minute, from: Date())
                log(String(format: "lock screen copy built in %.0f ms (%dx%d)", Date().timeIntervalSince(t0) * 1000, t.width, t.height))
                self.refreshLockedCard()
                // the clock on it: a new copy when the minute changes (built off this queue, typing is not held up)
                let lt = DispatchSource.makeTimerSource(queue: self.q)
                lt.schedule(deadline: .now() + 5, repeating: 5)
                lt.setEventHandler { [weak self] in self?.rebuildLockBaseIfMinuteChanged() }
                lt.resume()
                self.lockTimer = lt
            }
            if !on { self.lockedCard = nil; self.lockBase = nil; self.lockTimer?.cancel(); self.lockTimer = nil }
            self.encoder?.requestKeyFrame()
            self.lastEncode = .distantPast
            self.resendLast()
        }
    }

    /// The lock screen for the iMac. macOS blocks every capture of the real lock screen (so nothing can record a
    /// password), so a display that "behaves like a display" (Mike, 2026-12-17) gets a faithful copy instead: the
    /// desktop picture blurred, the time and date, the account picture and name, the password field with a dot per
    /// character typed on the iMac's keyboard, "Touch ID or Enter Password". The typing goes to the real lock screen.
    static func makeLockedBase(width: Int, height: Int) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attrs, &pb) == kCVReturnSuccess, let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        drawLockBackground(ctx, width: width, height: height, clock: true, hint: L("Touch ID or Enter Password"))
        return pb
    }

    /// A copy of the finished background with the password field drawn on it: what each typed character costs.
    static func composeLockedCard(base: CVPixelBuffer, dots: Int) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(base), height = CVPixelBufferGetHeight(base)
        var pb: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attrs, &pb) == kCVReturnSuccess, let pb else { return nil }
        CVPixelBufferLockBaseAddress(base, .readOnly)
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []); CVPixelBufferUnlockBaseAddress(base, .readOnly) }
        guard let src = CVPixelBufferGetBaseAddress(base), let dst = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let sb = CVPixelBufferGetBytesPerRow(base), db = CVPixelBufferGetBytesPerRow(pb)
        if sb == db { memcpy(dst, src, sb * height) }
        else { for y in 0..<height { memcpy(dst + y * db, src + y * sb, min(sb, db)) } }
        guard let ctx = CGContext(data: dst, width: width, height: height, bitsPerComponent: 8, bytesPerRow: db,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        drawLockField(ctx, width: width, height: height,
                      field: dots > 0 ? String(repeating: "●", count: min(dots, 24)) : L("Enter Password"), fieldIsDots: dots > 0)
        return pb
    }

    /// The iMac's own lock screens, for while this Mac sleeps or restarts (a Mac mini or Mac Studio whose only screen
    /// is the iMac, 2026-12-17): drawn here (the Mac's font and language), shown by the iMac, which adds the clock.
    /// state: "idle" (press a key to wake), "waking", "noanswer". JPEG.
    static func makeIMacLockImage(_ state: String, width: Int = 2560, height: Int = 1440) -> Data? {
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        let mac = Host.current().localizedName ?? "Mac"
        switch state {
        case "waking":
            drawLockScreen(ctx, width: width, height: height, clock: false, field: L("Waking…"), fieldIsDots: false,
                           hint: String(format: L("Waking %@"), mac))
        case "typing":    // the field empty: the iMac draws a dot per character typed while the Mac wakes
            drawLockScreen(ctx, width: width, height: height, clock: false, field: "", fieldIsDots: true,
                           hint: String(format: L("Waking %@"), mac))
        // Asks for the password at once, like macOS: the first key typed wakes the Mac and is its first character
        // ("Press Any Key" was silly when the Mac's password is needed anyway, Mike 2026-12-18).
        case "noanswer":
            drawLockScreen(ctx, width: width, height: height, clock: false, field: L("Enter Password"), fieldIsDots: false,
                           hint: String(format: L("%@ didn't wake up. It needs an Ethernet cable and Wake for network access (System Settings ▸ Energy)."), mac))
        default:
            drawLockScreen(ctx, width: width, height: height, clock: false, field: L("Enter Password"), fieldIsDots: false,
                           hint: String(format: L("to wake %@"), mac))
        }
        guard let cg = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: cg).representation(using: .jpeg, properties: [.compressionFactor: 0.85])
    }

    /// The macOS lock screen: desktop picture blurred, (time and date), account picture, name, field, hint.
    static func drawLockScreen(_ ctx: CGContext, width: Int, height: Int, clock: Bool, field: String, fieldIsDots: Bool, hint: String) {
        drawLockBackground(ctx, width: width, height: height, clock: clock, hint: hint)
        drawLockField(ctx, width: width, height: height, field: field, fieldIsDots: fieldIsDots)
    }

    /// Everything on the lock screen except the password field's text. Slow at 5K (the desktop picture is loaded and
    /// blurred, the account picture is read): built once per lock, never per typed character.
    static let ciContext = CIContext()
    static func drawLockBackground(_ ctx: CGContext, width: Int, height: Int, clock: Bool, hint: String) {
        let W = CGFloat(width), H = CGFloat(height)
        ctx.setFillColor(CGColor(red: 0.08, green: 0.08, blue: 0.1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        // the desktop picture of the iMac's screen (else the main one), filling the screen, blurred and a little darker
        let screen = NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayID } ?? NSScreen.main
        if let s = screen, let url = NSWorkspace.shared.desktopImageURL(for: s), let ci = CIImage(contentsOf: url) {
            let e = ci.extent
            let scale = max(W / e.width, H / e.height)
            var img = ci.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            img = img.transformed(by: CGAffineTransform(translationX: (W - img.extent.width) / 2 - img.extent.minX,
                                                         y: (H - img.extent.height) / 2 - img.extent.minY))
            img = img.clampedToExtent().applyingGaussianBlur(sigma: Double(H) * 0.025)
                .applyingFilter("CIColorControls", parameters: [kCIInputBrightnessKey: -0.12, kCIInputSaturationKey: 1.1])
                .cropped(to: CGRect(x: 0, y: 0, width: W, height: H))
            if let cg = ciContext.createCGImage(img, from: CGRect(x: 0, y: 0, width: W, height: H)) {
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: W, height: H))
            }
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        let center = NSMutableParagraphStyle(); center.alignment = .center
        func text(_ str: String, _ font: NSFont, _ color: NSColor, y: CGFloat, h: CGFloat, x: CGFloat = 0, w: CGFloat? = nil) {
            NSAttributedString(string: str, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: center])
                .draw(in: CGRect(x: x, y: y, width: w ?? W, height: h))
        }
        if clock {   // date and time, as at the top of the macOS lock screen
            let now = Date()
            let df = DateFormatter(); df.setLocalizedDateFormatFromTemplate("EEEEdMMMM")
            let tf = DateFormatter(); tf.setLocalizedDateFormatFromTemplate("jmm")
            text(df.string(from: now), NSFont.systemFont(ofSize: H * 0.028, weight: .semibold), NSColor(white: 1, alpha: 0.85), y: H * 0.86, h: H * 0.05)
            text(tf.string(from: now), NSFont.systemFont(ofSize: H * 0.13, weight: .bold), NSColor(white: 1, alpha: 0.9), y: H * 0.70, h: H * 0.17)
        }
        // account picture, name, field, hint (bottom)
        let d = H * 0.075, cx = W / 2
        let avatarRect = CGRect(x: cx - d / 2, y: H * 0.205, width: d, height: d)
        NSGraphicsContext.current?.saveGraphicsState()
        NSBezierPath(ovalIn: avatarRect).addClip()
        if let pic = accountPicture() { pic.draw(in: avatarRect) }
        else if let sym = NSImage(systemSymbolName: "person.crop.circle.fill", accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: d, weight: .regular).applying(.init(paletteColors: [NSColor(white: 0.85, alpha: 1)]))) {
            NSColor(white: 0.4, alpha: 1).setFill(); NSBezierPath(ovalIn: avatarRect).fill(); sym.draw(in: avatarRect)
        }
        NSGraphicsContext.current?.restoreGraphicsState()
        text(NSFullUserName(), NSFont.systemFont(ofSize: H * 0.02, weight: .semibold), .white, y: H * 0.165, h: H * 0.035)
        text(hint, NSFont.systemFont(ofSize: H * 0.015), NSColor(white: 1, alpha: 0.65), y: H * 0.04, h: H * 0.075, x: W * 0.3, w: W * 0.4)
        NSGraphicsContext.restoreGraphicsState()
    }

    /// The password field (the pill and its text or dots): the only part that changes while typing.
    static func drawLockField(_ ctx: CGContext, width: Int, height: Int, field: String, fieldIsDots: Bool) {
        let W = CGFloat(width), H = CGFloat(height), cx = W / 2
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        let fw = H * 0.2, fh = H * 0.032
        let pill = NSBezierPath(roundedRect: CGRect(x: cx - fw / 2, y: H * 0.122, width: fw, height: fh), xRadius: fh / 2, yRadius: fh / 2)
        NSColor(white: 1, alpha: 0.22).setFill(); pill.fill()
        // the field's text centred in it, both ways
        let fieldText = NSAttributedString(string: field, attributes: [
            .font: NSFont.systemFont(ofSize: fh * (fieldIsDots ? 0.42 : 0.45)),
            .foregroundColor: fieldIsDots ? NSColor.white : NSColor(white: 1, alpha: 0.6)])
        let fs = fieldText.size()
        fieldText.draw(at: CGPoint(x: cx - fs.width / 2, y: H * 0.122 + (fh - fs.height) / 2))
        NSGraphicsContext.restoreGraphicsState()
    }

    /// The logged-in user's account picture (Users & Groups), if there is one.
    static func accountPicture() -> NSImage? {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/dscl")
        p.arguments = [".", "-read", "/Users/\(NSUserName())", "JPEGPhoto"]
        p.standardOutput = pipe; p.standardError = Pipe()
        guard (try? p.run()) != nil else { return nil }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        let hex = out.replacingOccurrences(of: "JPEGPhoto:", with: "").filter { $0.isHexDigit }
        guard hex.count > 100 else { return nil }
        var data = Data(capacity: hex.count / 2)
        var i = hex.startIndex
        while i < hex.endIndex, let j = hex.index(i, offsetBy: 2, limitedBy: hex.endIndex) {
            if let b = UInt8(hex[i..<j], radix: 16) { data.append(b) }
            i = j
        }
        return NSImage(data: data)
    }

    /// Characters typed on the iMac's keyboard while locked (dots in the password field).
    func setLockedDots(_ n: Int) {
        q.async {
            guard self.locked, n != self.lockedDots else { return }
            self.lockedDots = n
            self.refreshLockedCard()
        }
    }
    private var lockedDots = 0
    private var lockBase: CVPixelBuffer?          // the lock screen without the field's text (built once per lock)
    private var lockBaseMinute = -1
    private var lockBuilding = false
    private var lockTimer: DispatchSourceTimer?

    /// The card for the current number of dots, from the finished background (a copy and the field: milliseconds).
    private func refreshLockedCard() {
        guard locked, let base = lockBase else { return }
        lockedCard = Self.composeLockedCard(base: base, dots: lockedDots)
        resendLast()
    }

    private func rebuildLockBaseIfMinuteChanged() {
        guard locked, !lockBuilding, let t = captureTarget,
              Calendar.current.component(.minute, from: Date()) != lockBaseMinute else { return }
        lockBuilding = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let base = Self.makeLockedBase(width: t.width, height: t.height)
            let minute = Calendar.current.component(.minute, from: Date())
            self?.q.async {
                guard let self else { return }
                self.lockBuilding = false
                guard self.locked, let base else { return }
                self.lockBase = base; self.lockBaseMinute = minute
                self.refreshLockedCard()
            }
        }
    }

    /// The newest picture was skipped because the link was busy: it goes out as soon as there is room. (When it was the
    /// last one of a movement, the display kept the old one for a second or more, until the once-a-second repeat.)
    private var owed = false
    private var canTakeFrame: Bool { sender.canTakeFrame && encoder?.isBehind(held: sender.heldFrames) != true }
    private func sendOwed() {
        guard owed, canTakeFrame else { return }
        resendLast()
    }

    private func resendLast() {
        guard let px = locked ? (lockedCard ?? lastPixels) : lastPixels, sender.canTakeFrame else { return }
        owed = false
        encoder?.encode(px)
        lastEncode = Date()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid,
              let info = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = info.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let px = sb.imageBuffer else { return }
        if locked { return }                      // the locked card is shown instead (resendLast)
        lastPixels = px
        guard canTakeFrame else { skipped += 1; owed = true; return }
        owed = false
        encoder?.encode(px)
        lastEncode = Date()
    }

    /// macOS stops every screen capture when, for example, Screen Mirroring is switched in Control Centre:
    /// start it again instead of quitting (Ctrl-C quits).
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        log("screen capture stopped (\((error as NSError).localizedDescription)); restarting it")
        if !CGPreflightScreenCaptureAccess() {
            // macOS asks again whether Revive Display may record the screen (monthly since macOS 15): that question is
            // on the Mac's own screen, which the user may not see.
            NSSound(named: "Basso")?.play()
            say(L("macOS asks again whether Revive Display may record the screen. If you can't see it: turn on VoiceOver with Command F5, then answer the question."))
        }
        Task {
            for attempt in 1...10 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                do {
                    try await self.startCapture()
                    self.encoder?.requestKeyFrame()
                    log("screen capture running again")
                    return
                } catch {
                    log("restart \(attempt) failed: \(error.localizedDescription)")
                }
            }
            exit(1)
        }
    }

    func stats() -> (frames: Int, skipped: Int, delays: [Double]) {
        var s = 0
        q.sync { s = skipped; skipped = 0 }
        return (encoder?.takeEncodedCount() ?? 0, s, encoder?.takeDelays() ?? [])
    }
}

// MARK: - Main

let options = parseOptions()
let app = NSApplication.shared
// Menu bar icon only (no Dock icon, no app menu, no window), unless "Show in Dock" is switched on in the menu
// (for when the menu bar is too full to show the icon): then a click on the Dock icon opens the same menu.
app.setActivationPolicy(UserDefaults.standard.bool(forKey: "ShowInDock") ? .regular : .accessory)
final class DockDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        DispatchQueue.main.async { menuBar.popUpAtMouse() }
        return false
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        // the app's own menu (top left): Revive Display ▸ the same items, and Quit
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: L("Show Revive Display Menu"), action: #selector(showMenu), keyEquivalent: "m"))
        appMenu.items.last?.target = self
        appMenu.addItem(.separator())
        // ⌘Q quits for real (Mike, 2026-12-14: "if I quit it I want to quit it"); ⌘⌥F1 works again after the app
        // is opened or at the next login (Open at Login).
        appMenu.addItem(NSMenuItem(title: L("Quit Revive Display"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = appMenu
        main.addItem(appItem)
        NSApp.mainMenu = main
    }
    @objc func showMenu() { menuBar.popUpAtMouse() }

    private var stopping = false
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !stopping else { return .terminateLater }
        stopping = true
        releaseKeyHook()
        quitDeadline()
        DispatchQueue.global().async {
            stopCleanly()
            comeBackIfWanted()
            // through the run loop, not the main queue: if terminate() was itself called from a main-queue block,
            // AppKit waits for this reply inside that block and the main queue never gets to it (the app hung)
            RunLoop.main.perform(inModes: [.common, .modalPanel]) { NSApp.reply(toApplicationShouldTerminate: true) }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
        return .terminateLater
    }
}
/// "Stop Revive Display": quit and come straight back in standby (only the real Quit, ⌥, ends it).
var relaunchInStandby = false
/// The user cancelled an iMac's password: no automatic connecting (Automatic picture, a key on the iMac) until then.
/// Kept across the standby restart (UserDefaults), Connect Now and ⌘⌥F1 still connect.
var autoConnectPausedUntil: Date {
    get { UserDefaults.standard.object(forKey: "AutoConnectPausedUntil") as? Date ?? .distantPast }
    set { UserDefaults.standard.set(newValue, forKey: "AutoConnectPausedUntil") }
}
/// ⌘Q always quits, also while a dialog is open (a dialog greys out the app's menus, Quit included; Mike, 2026-12-18).
let quitKeyMonitor: Any? = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
    guard e.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
          e.charactersIgnoringModifiers?.lowercased() == "q" else { return e }
    if NSApp.modalWindow != nil { NSApp.abortModal() }
    DispatchQueue.main.async { NSApp.terminate(nil) }
    return nil
}
var relaunchConnected = false
final class AppActions: NSObject {
    @objc func stopToStandby() {
        if previewMode { NSApp.terminate(nil); return }
        log("stop: back to standby (⌘⌥F1 keeps working)")
        if !ConnectRetry.gaveUp { ConnectRetry.cancel() }   // stopped by hand: no trying again by itself
        // with a capture card plugged in, standby is the HDMI picture (mirror guard, keyboard, cable watcher): a failed
        // connection must not leave the iMac without one
        if HDMIOutput.display() != nil { PictureSource.current = .hdmi }
        relaunchInStandby = true
        NSApp.terminate(nil)
    }
}
let appActions = AppActions()
// Open at Login is on from the first start (so ⌘⌥F1 works after every restart); switching it off in the menu sticks.
if !previewMode, !Handover.isBridge, UserDefaults.standard.object(forKey: "OpenAtLoginDefaultApplied") == nil {
    UserDefaults.standard.set(true, forKey: "OpenAtLoginDefaultApplied")
    do { try LoginItem.set(true); log("Open at Login: on (first start)") }
    catch { log("Open at Login: couldn't switch on: \(error.localizedDescription)") }
}
let dockDelegate = DockDelegate()
app.delegate = dockDelegate

var virtualDisplay: CGVirtualDisplay?   // the display exists for as long as this object does
var displayID = CGMainDisplayID()
/// The connected iMac draws the pointer itself (its revive-input said so): the picture leaves it out.
var pointerOnIMac = false
/// The Mac is locked (its lock screen shows): keys typed on the iMac fill the password field's dots on the copy.
var macLocked = false
/// macOS said this Mac's screens went to sleep (cleared when they wake, or when a key on the iMac wakes them).
nonisolated(unsafe) var macScreensAsleep = false
/// Standby (launched at login): no display, no connection, no picture work, until ⌘⌥F1 or "Connect Now".
/// Started by hand (Applications, Dock, terminal): connects at once.
var started = false
let launchedAtLogin: Bool = {
    if CommandLine.arguments.contains("--standby") { return true }   // to try it: open -a "Revive Display" --args --standby
    let e = NSAppleEventManager.shared().currentAppleEvent
    return e?.eventID == AEEventID(kAEOpenApplication) &&
        e?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
}()

let sender = Sender(host: options.host, port: options.port)
let input = InputForwarder(host: options.host)   // keyboard and mouse plugged into the iMac
// Started as an app (Dock, Finder, Applications): no terminal, so the log goes to ~/Library/Logs/Revive Display.log
// (Console.app shows it too). From a terminal it stays on the screen.
if isatty(1) == 0 && !previewMode {
    let path = NSHomeDirectory() + "/Library/Logs/Revive Display.log"
    freopen(path, "a", stdout)
    setvbuf(stdout, nil, _IOLBF, 0)
    dup2(fileno(stdout), 2)
}
let menuBar = MenuBar(name: options.name, host: options.host)   // brightness slider in the menu bar
input.onBrightnessKey = { delta in DispatchQueue.main.async { menuBar.adjust(delta) } }
if !previewMode { Updater.shared.startAutomaticChecks() }                        // offers only; Updates ▸ Check Automatically turns it off
let disks = DiskManager(host: "\(options.name).local")       // drives plugged into the iMac → Finder
// The controls and the drives use the link the picture uses (Thunderbolt before Ethernet before Wi-Fi).
menuBar.onConnectionModeChanged = { if !previewMode { sender.relink() } }
menuBar.onDrivesSwitched = { on in if started { disks.setEnabled(on) } }
menuBar.beforeIMacGoesAway = { disks.closeBeforeIMacGoesAway() }
menuBar.onConnectNow = { startReviveDisplay() }
menuBar.onDisconnect = { appActions.stopToStandby() }
menuBar.onPictureSource = { src in
    PictureSource.automatic = false          // chosen by hand: Automatic is off until it is switched on again in the menu
    if src == .hdmi { switchToHDMI() } else { switchToNetwork() }
}
if !previewMode { AutoPicture.shared.start() }
if !previewMode { WakeListener.shared.start() }   // a key on the iMac connects a Mac in standby
if !previewMode { MacAwake.shared.start() }       // display only: the iMac is told when this Mac wakes and sleeps
if !previewMode { disks.setEnabled(UserDefaults.standard.object(forKey: "OpenDrives") as? Bool ?? true) }
/// HDMI is video only: the iMac's keyboard and mouse reach the Mac through this app's input connection, so it stays on
/// in HDMI mode, to the iMac address the picture's link used last (2026-12-17: the keyboard went dead in HDMI mode).
func startInputForHDMI() {
    guard !previewMode else { return }
    CableWatcher.shared.start()      // the cable plugged in: back to the network picture
    if let a = UserDefaults.standard.string(forKey: "LastInputAddress") {
        input.setHost(a, kind: UserDefaults.standard.string(forKey: "LastInputKind") ?? "")
    } else {
        log("HDMI: no iMac address known yet for the keyboard and mouse (connect the picture once)")
    }
    input.start()
}

/// Picture ▸ HDMI: the app stops sending (its virtual display goes away, so the iMac drops the stream and shows the
/// capture card again) and the HDMI output goes to the saved mode. The app comes back in standby, which does the
/// same at every start while HDMI is the source.
func switchToHDMI(fallback: Bool = false) {
    PictureSource.current = .hdmi
    PictureSource.byFallback = fallback
    menuBar.refreshSource()
    log("picture: HDMI (capture card)\(fallback ? ", fallback: back to the network by itself" : "")")
    if previewMode { previewNote("Picture ▸ HDMI would stop the stream, so the iMac shows the capture card again, and set the HDMI output mode."); return }
    // the Mac's screen onto the capture card at once: the quit below (drives ejected first) can take seconds
    if started { HDMIOutput.mirrorOthersOntoCapture(); appActions.stopToStandby() }
    else { HDMIOutput.settle(); HDMIOutput.startWatching(); startInputForHDMI() }
}

/// The iMac shows the stream while the app sends one, and the stream is empty when nothing is mirrored onto the iMac's
/// screen (it is an extra screen nobody uses). With a capture card plugged in, that must never be what the iMac shows:
/// after ~9 s of it, the picture goes to HDMI.
var emptyStreamChecks = 0
var streamWasMirrored = false   // the Mac was mirrored onto the iMac's screen at some point
var triedRemirror = false       // mirroring again was tried for this loss already
var linkDownChecks = 0
var streamWasUp = false
/// A link that died (the silence watch): if it doesn't come back within a second, HDMI straight away, not after the
/// next 3 s checks (2026-12-18: network to HDMI took 14 s, now about 5).
func linkLostNow() {
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
        guard started, PictureSource.current == .network, !sender.isConnected, !mirrorWhenConnected, !macLocked,
              !menuBar.iMacScreenAsleep, HDMIOutput.display() != nil, streamWasUp else { return }
        log("no signal: the link to the iMac is gone and a capture card is plugged in: HDMI")
        say(L("No signal from the iMac. Back to HDMI."))
        linkDownChecks = 0
        switchToHDMI(fallback: true)
    }
}

func startHDMIFallbackWatch() {
    Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in
        // A locked Mac (its lock screen can't be captured: the iMac shows the lock screen copy) or an iMac screen put to sleep
        // has nothing mirrored onto it on purpose: no fallback then (16:46 on 2026-12-17: it switched to HDMI when the Mac locked).
        guard started, PictureSource.current == .network, !mirrorWhenConnected, !macLocked, !menuBar.iMacScreenAsleep,
              HDMIOutput.display() != nil else {
            emptyStreamChecks = 0; linkDownChecks = 0; return
        }
        // No signal: the link to the iMac was up and is gone (cable pulled, iMac restarted). After ~10 s the picture goes
        // to HDMI; the cable watcher brings it back to the network when the link returns. Never up yet: the start-up's
        // own 35 s check handles that.
        guard sender.isConnected else {
            emptyStreamChecks = 0
            guard streamWasUp else { return }
            linkDownChecks += 1
            if linkDownChecks >= 2 {       // ~6 s without a link (the silence watch noticed it within 4 s)
                linkDownChecks = 0
                log("no signal: the link to the iMac is down and a capture card is plugged in: HDMI")
                say(L("No signal from the iMac. Back to HDMI."))
                cue("Pop")
                switchToHDMI(fallback: true)
            }
            return
        }
        streamWasUp = true
        linkDownChecks = 0
        guard let capture = HDMIOutput.display() else { return }
        var ids = [CGDirectDisplayID](repeating: 0, count: 16); var n: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &n)
        let used = ids.prefix(Int(n)).contains { $0 != displayID && CGDisplayMirrorsDisplay($0) == displayID }
        // a Mac that works on another real screen, extended to the iMac: the iMac's own screen is in use
        let otherReal = ids.prefix(Int(n)).contains { $0 != displayID && $0 != capture && CGDisplayIsActive($0) != 0 && CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay && CGDisplayIsBuiltin($0) == 0 }
        if used || otherReal || asSecondDisplay { emptyStreamChecks = 0; if used { streamWasMirrored = true; triedRemirror = false }; return }
        emptyStreamChecks += 1
        if emptyStreamChecks >= 3 {
            emptyStreamChecks = 0
            // It was mirrored before and isn't now (macOS drops the mirror when the screens sleep and wake, e.g. after the Mac
            // locks and unlocks, 17:26 on 2026-12-17): mirror again first; HDMI only if that doesn't bring the picture back.
            if streamWasMirrored && !triedRemirror {
                triedRemirror = true
                log("the mirror onto the iMac's screen is gone: mirroring again")
                forceOntoIMac(onlyOn: true)
                return
            }
            log("the stream is empty (nothing mirrored onto the iMac's screen) and a capture card is plugged in: HDMI")
            say(L("Nothing is shown on the iMac's screen. Back to HDMI."))
            cue("Pop")
            switchToHDMI()   // not a fallback: the Mac was un-mirrored on purpose (coming back would loop)
        }
    }
}

/// Picture ▸ Network: connects the way ⌘⌥F1 does (adds the iMac's screen, mirrors the Mac onto it, the sound goes along).
/// Setup finished (Setup.swift): from the HDMI picture to the faster link, or connect.
func afterSetup() {
    if HDMIOutput.display() != nil { switchToNetwork() } else { startReviveDisplay() }
}

func switchToNetwork() {
    if Handover.pending && !Handover.leaving { Handover.begin(); return }
    PictureSource.byFallback = false
    // first start: the picture stays on HDMI until macOS allows everything (else the iMac goes black mid-setup)
    if !previewMode && !FirstSetup.done { FirstSetup.show { afterSetup() }; return }
    PictureSource.current = .network
    menuBar.refreshSource()
    log("picture: network")
    if previewMode { previewNote("Picture ▸ Network would connect and put everything on the iMac."); return }
    forceOntoIMac(onlyOn: true)   // not connected yet: connects, then mirrors; connected but not mirrored: mirrors
}

/// The picture's link has been up at least once since the last start (startReviveDisplay's 35 s check).
var linkedSinceStart = false
/// ⌘⌥F1 pressed in standby: mirror as soon as the picture's link is up.
var mirrorWhenConnected = false
/// ⌘⌥F2 before the link is up: the iMac becomes the second display as soon as it is.
var secondWhenConnected = false
/// ⌘⌥F2 was the last choice: nothing mirrored onto the iMac is right, so no switching to HDMI and no mirroring again.
var asSecondDisplay = false
/// What the Mac's own screens were set to before they mirrored the iMac (they take on its resolution then).
var modesBeforeMirroring: [CGDirectDisplayID: CGDisplayMode] = [:]

/// Spoken feedback for ⌘⌥F1: the user may not see any screen (MacBook screen dark or broken), so every step is
/// said out loud (and a sound plays).
let speech = AVSpeechSynthesizer()
var speakSteps = false
/// Spoken guidance can be switched off: menu ▸ Shortcuts ▸ Spoken Guidance, or blind with Apple's own ⌘F5
/// (VoiceOver on/off, not taken over): the guidance follows VoiceOver's last switch. VoiceOver switched off →
/// guidance off; switched on → guidance on, read by VoiceOver itself (one voice, the user's speed).
/// Off by default (Mike, 2026-12-18): only a Mac that already runs VoiceOver starts with it on.
var spokenGuidance: Bool {
    get { UserDefaults.standard.object(forKey: "SpokenGuidance") as? Bool ?? NSWorkspace.shared.isVoiceOverEnabled }
    set { UserDefaults.standard.set(newValue, forKey: "SpokenGuidance"); log("spoken guidance \(newValue ? "on" : "off")") }
}
/// No sound with an automatic picture switch: Tink and Pop were a "ping-pong" in the speakers at every HDMI <-> network
/// switch (Mike, 2026-12-17). Spoken Guidance still says what happened (say()).
func cue(_ name: String) {}

func say(_ text: String) {
    guard spokenGuidance else { log("say (guidance off): \(text)"); return }
    log("say: \(text)")
    DispatchQueue.main.async {
        if NSWorkspace.shared.isVoiceOverEnabled {
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                 userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        } else {
            let u = AVSpeechUtterance(string: text); u.voice = speechVoice; speech.speak(u)
        }
    }
}
let voiceOverWatch = NSWorkspace.shared.observe(\.isVoiceOverEnabled, options: [.old, .new]) { _, c in
    guard let was = c.oldValue, let now = c.newValue, was != now else { return }
    DispatchQueue.main.async {
        speech.stopSpeaking(at: .immediate)
        spokenGuidance = now
        menuBar.refreshGuidance()
    }
}
sender.onLinkLost = { input.restart(); linkLostNow(); DispatchQueue.main.async { LayoutMemory.disconnected() } }
sender.onLink = { kind, address, name in
    log("link: \(kind), \(name) at \(address)")
    linkedSinceStart = true
    let byKey = secondWhenConnected || mirrorWhenConnected     // a key asked for a layout: that one, not the remembered one
    DispatchQueue.main.async { LayoutMemory.connected(name, byKey: byKey) }
    if secondWhenConnected {
        secondWhenConnected = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { makeSecondDisplay() }
    }
    if mirrorWhenConnected {
        mirrorWhenConnected = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { forceOntoIMac(onlyOn: true); say(L("Everything is on %@.", name)) }
    } else if speakSteps {   // connected by ⌘⌥F1: say how to mirror (a Mac with a broken screen sees nothing yet)
        speakSteps = false
        say(L("Connected to %@. Press Command F1 to mirror your screen onto it.", name))
    }
    disks.setHost(address)
    input.setHost(address, kind: kind)
    DispatchQueue.main.async { menuBar.setLink(kind: kind, address: address, name: name) }
}
menuBar.onDisks = { if !previewMode { disks.update($0) } }

// The Mac's own brightness keys change the iMac while the pointer is on the iMac's screen.
// (System-defined event subtype 8 = media keys; key 2 = brightness up, 3 = down.)
// Sound output for ⌘⌥F1: the iMac's speakers (the Revive Display sound device), and back to the one used before.
enum SoundOutput {
    static let reviveUID = "com.revivedisplay.audio.device"
    /// The iMac's sound device; the build under the old ID still has that version's sound driver.
    private static func imac() -> AudioDeviceID? {
        device(uid: reviveUID) ?? (Handover.isBridge ? device(uid: Handover.oldID.replacingOccurrences(of: "wolfdisplay", with: "wolfos.audio.device")) : nil)
    }
    private static var before: String?
    private static var beforeIn: String?
    /// Until when a change of the default devices is the app's own doing (LayoutMemory remembers only the user's).
    private(set) static var ownChangeUntil = 0.0
    private static func ownChange() { ownChangeUntil = ProcessInfo.processInfo.systemUptime + 2 }
    /// Which side has the speakers and the microphone now (true = the iMac). nil: the iMac's sound device isn't there.
    static func sides() -> (out: Bool, mic: Bool)? {
        guard let revive = imac() else { return nil }
        return (defaultOutput() == revive, defaultInput() == revive)
    }
    /// What was remembered for this iMac ("imac" / "mac" / nil = nothing remembered: left alone). Only ever moves a side TO
    /// the iMac; a side remembered as the Mac's own is simply left where macOS has it.
    static func applyRemembered(out: String?, mic: String?, tries: Int = 20) {
        guard out == "imac" || mic == "imac" else { return }
        guard let revive = imac() else {
            if tries > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { applyRemembered(out: out, mic: mic, tries: tries - 1) } }
            return
        }
        ownChange()
        if out == "imac", defaultOutput() != revive { before = uid(of: defaultOutput()); setOutput(revive); log("sound: speakers to the iMac, as last time") }
        if mic == "imac", defaultInput() != revive { beforeIn = uid(of: defaultInput()); setInput(revive); log("sound: microphone to the iMac, as last time") }
    }
    /// Tells LayoutMemory when the default speakers or microphone change and the app didn't do it (the user in the Sound
    /// menu or in System Settings, or macOS for headphones that connect).
    static func watch() {
        for sel in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultInputDevice] {
            var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, .main) { _, _ in
                if ProcessInfo.processInfo.systemUptime > ownChangeUntil { LayoutMemory.soundChanged() }
            }
        }
    }

    private static func defaultInput() -> AudioDeviceID {
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                           mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0); var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &id)
        return id
    }
    private static func setInput(_ d: AudioDeviceID) {
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                           mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var id = d
        AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &id)
    }

    private static func defaultOutput() -> AudioDeviceID {
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                           mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0); var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &id)
        return id
    }
    private static func uid(of d: AudioDeviceID) -> String? {
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                                           mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var u: CFString = "" as CFString; var size = UInt32(MemoryLayout<CFString>.size)
        guard AudioObjectGetPropertyData(d, &a, 0, nil, &size, &u) == noErr else { return nil }
        return u as String
    }
    private static func device(uid: String) -> AudioDeviceID? {
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                                           mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var cf = uid as CFString; var id = AudioDeviceID(0); var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let r = withUnsafePointer(to: &cf) { p in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, UInt32(MemoryLayout<CFString>.size), p, &size, &id)
        }
        return r == noErr && id != 0 ? id : nil
    }
    private static func setOutput(_ d: AudioDeviceID) {
        for sel in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultSystemOutputDevice] {
            var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var id = d
            AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &id)
        }
    }
    /// To the iMac's speakers (remembering what played before).
    /// The iMac's sound device appears only once its display shows a picture (it starts its sound then), so this
    /// waits for it (up to 10 s) instead of giving up.
    static func toIMac(tries: Int = 20) {
        guard let revive = imac() else {
            if tries > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { toIMac(tries: tries - 1) } }
            else { log("sound: the iMac's sound device didn't appear") }
            return
        }
        ownChange()
        let now = defaultOutput()
        if now != revive { before = uid(of: now) }
        setOutput(revive)
        // the microphone stays the Mac's own when that was chosen for this iMac (Mike, 2026-12-25: dictation went dead)
        if LayoutMemory.microphoneStaysOnMac { log("sound: speakers to the iMac (the microphone stays the Mac's own, as chosen)"); return }
        let nowIn = defaultInput()
        if nowIn != revive { beforeIn = uid(of: nowIn) }
        setInput(revive)
        log("sound: speakers and microphone to the iMac")
    }
    /// Back to the output used before ⌘⌥F1 (if it's still there).
    static func back() {
        ownChange()
        if let b = before, let d = device(uid: b) { setOutput(d) }
        if let b = beforeIn, let d = device(uid: b) { setInput(d) }
        before = nil; beforeIn = nil
        log("sound: speakers and microphone back to the Mac's own")
    }
}

SoundOutput.watch()

/// No iMac found: back to standby, unless it answered while the sentence was being said (seen 2026-12-23: the iMac was back
/// after 2 seconds, and the app disconnected it 7 seconds later).
func giveUpSearching() {
    guard started, !sender.isConnected else { log("the iMac answered after all: staying connected"); return }
    appActions.stopToStandby()
}

/// ⌘⌥F1 (also ⌘⌥ + brightness down): everything onto the iMac, for a MacBook whose own screen is broken or dark.
/// All other screens mirror the iMac's (it becomes the main screen); pressed again, mirroring is switched off.
/// A sound confirms it, since you may not see anything.
/// `onlyOn`: after connecting, only switch mirroring on (macOS may already have restored it: then don't toggle it off).
/// ⌘⌥F1: only while the app isn't open (closed: the helper opens it; standby): open it and connect, the iMac as a
/// second screen. Connected already: nothing (no mirroring, no quitting; Mike, 2026-12-18). Mirroring is ⌘F1.
func hotkeyConnect() {
    if previewMode { previewNote("⌘⌥F1 would connect to the iMac."); return }
    if started { log("⌘⌥F1: already connected, nothing to do (⌘F1 mirrors)"); return }
    speakSteps = true
    log("⌘⌥F1: connecting")
    say(L("Searching for your iMac with Revive Display."))
    startReviveDisplay()
    DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
        guard started, !sender.isConnected else { return }
        NSSound(named: "Basso")?.play()
        say(L("No iMac with Revive Display found. Check that the iMac shows Ready and is on the same network, or plug in an Ethernet or Thunderbolt cable, then press Command Option F1 again."))
        AutoPicture.shared.noteFailure()
        DispatchQueue.main.asyncAfter(deadline: .now() + 9) { giveUpSearching() }   // after the sentence
    }
}

/// ⌘⌥F2 (Mike, 2026-12-22): connects if needed and adds the iMac as the second display, never the main one. Always the same
/// result, however often it's pressed (⌘F1 switches mirroring on as well as off).
func useAsSecondDisplay() {
    if previewMode { previewNote("⌘⌥F2 would connect and use the iMac as a second display, with nothing mirrored."); return }
    asSecondDisplay = true
    mirrorWhenConnected = false
    if started && sender.isConnected { makeSecondDisplay(); return }
    secondWhenConnected = true
    hotkeyConnect()          // opens the connection; already searching: nothing, onLink does the rest
}

/// Nothing mirrors the iMac's screen (or the other way round), the Mac's own screens are back at their own resolution, and
/// one of them is the main one. A Mac without a screen of its own: the iMac stays its only one.
func makeSecondDisplay() {
    guard started, asSecondDisplay else { return }
    let card = HDMIOutput.display()
    func screens() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16); var n: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &n)
        return Array(ids.prefix(Int(n)))
    }
    let tied = screens().filter { let m = CGDisplayMirrorsDisplay($0); return m != kCGNullDirectDisplay && ($0 == displayID || m == displayID || m == card) }
    if !tied.isEmpty {
        var cfg: CGDisplayConfigRef?
        CGBeginDisplayConfiguration(&cfg)
        for d in tied { CGConfigureDisplayMirrorOfDisplay(cfg, d, kCGNullDirectDisplay) }
        let ok = CGCompleteDisplayConfiguration(cfg, .forSession) == .success
        log("⌘⌥F2: \(ok ? "mirroring off" : "couldn't switch mirroring off")")
        guard ok else { NSSound(named: "Basso")?.play(); return }
        SoundOutput.back()
    }
    // the screens need a moment after mirroring before they can be moved
    DispatchQueue.main.asyncAfter(deadline: .now() + (tied.isEmpty ? 0 : 1)) {
        guard started, asSecondDisplay else { return }
        restoreModesAfterMirroring()
        let own = screens().filter { $0 != displayID && $0 != card && CGDisplayIsActive($0) != 0 && CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }
        guard CGMainDisplayID() == displayID || CGMainDisplayID() == card else { log("⌘⌥F2: the iMac is the second display"); return }
        // a monitor before the MacBook's built-in screen
        guard let main = own.first(where: { CGDisplayIsBuiltin($0) == 0 }) ?? own.first else { log("⌘⌥F2: this Mac has no other screen, the iMac stays the main one"); return }
        // the main screen is the one at 0,0: move all of them by the same amount, so their arrangement stays
        let o = CGDisplayBounds(main).origin
        var cfg: CGDisplayConfigRef?
        CGBeginDisplayConfiguration(&cfg)
        for d in screens() where CGDisplayMirrorsDisplay(d) == kCGNullDirectDisplay {
            let b = CGDisplayBounds(d).origin
            CGConfigureDisplayOrigin(cfg, d, Int32(b.x - o.x), Int32(b.y - o.y))
        }
        let ok = CGCompleteDisplayConfiguration(cfg, .forSession) == .success
        log("⌘⌥F2: \(ok ? "the Mac's own screen is the main one, the iMac the second" : "couldn't change the main screen")")
        if ok { LayoutMemory.layoutChanged() }
        if !ok { NSSound(named: "Basso")?.play() }
    }
}

/// Mirroring gave the Mac's own screens the iMac's resolution: put back what they had, if macOS didn't already.
func restoreModesAfterMirroring() {
    for (id, mode) in modesBeforeMirroring where CGDisplayIsOnline(id) != 0 && CGDisplayMirrorsDisplay(id) == kCGNullDirectDisplay {
        guard let now = CGDisplayCopyDisplayMode(id), now.ioDisplayModeID != mode.ioDisplayModeID else { continue }
        var cfg: CGDisplayConfigRef?
        CGBeginDisplayConfiguration(&cfg)
        CGConfigureDisplayWithDisplayMode(cfg, id, mode, nil)
        log("screen \(id): \(CGCompleteDisplayConfiguration(cfg, .forSession) == .success ? "back to" : "couldn't go back to") \(mode.width)×\(mode.height)")
    }
    modesBeforeMirroring = [:]
}

/// When ⌘F1 last switched mirroring (it acts once a second at most, whatever the keyboard sends).
var lastMirrorSwitch = 0.0
func forceOntoIMac(onlyOn: Bool = false) {
    if !onlyOn {
        let t = ProcessInfo.processInfo.systemUptime
        if t - lastMirrorSwitch < 1 { log("⌘F1 again within a second: ignored"); return }
        lastMirrorSwitch = t
    }
    if previewMode { previewNote("⌘⌥F1 would now put everything on the iMac: the picture mirrored onto it, and the sound and microphone switched to the iMac. Pressed again, mirroring goes off."); return }
    speakSteps = true
    if !started || !sender.isConnected {          // standby or not connected yet: connect first, then mirror (onLink)
        log("⌘⌥F1: connecting first")
        mirrorWhenConnected = true
        secondWhenConnected = false; asSecondDisplay = false
        cue("Tink")
        say(L("Searching for your iMac with Revive Display."))
        startReviveDisplay()
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
            guard mirrorWhenConnected, !sender.isConnected else { return }
            // Don't leave the Mac with an extra screen that shows nothing (Mike's MacBook looked frozen,
            // 2026-12-14): back to standby, which removes it. ⌘⌥F1 tries again.
            NSSound(named: "Basso")?.play()
            say(L("No iMac with Revive Display found. Check that the iMac shows Ready and is on the same network, or plug in an Ethernet or Thunderbolt cable, then press Command Option F1 again."))
            AutoPicture.shared.noteFailure()
            DispatchQueue.main.asyncAfter(deadline: .now() + 9) { giveUpSearching() }   // after the sentence
        }
        return
    }
    var ids = [CGDirectDisplayID](repeating: 0, count: 16); var n: UInt32 = 0
    CGGetOnlineDisplayList(16, &ids, &n)
    let others = ids.prefix(Int(n)).filter { $0 != displayID }
    let mirrored = others.contains { CGDisplayMirrorsDisplay($0) == displayID }
    // Mirroring off with an HDMI capture card plugged in: the iMac would keep showing the stream, now empty (its
    // screen is a hidden copy), and never the HDMI picture. Hand the iMac over to HDMI instead (2026-12-17).
    if mirrored && !onlyOn && HDMIOutput.display() != nil {
        log("⌘⌥F1: mirroring off with a capture card: the iMac shows HDMI (Automatic off)")
        PictureSource.automatic = false      // chosen by hand
        say(L("Back to HDMI."))
        cue("Pop")
        switchToHDMI()
        return
    }
    if onlyOn && mirrored {
        log("⌘⌥F1: already mirrored onto the iMac")
        SoundOutput.toIMac(); cue("Glass")
        return
    }
    asSecondDisplay = false
    if !mirrored {
        let card = HDMIOutput.display()          // its mode is the app's own business (HDMIOutput.applySaved)
        modesBeforeMirroring = [:]
        for d in others where d != card { modesBeforeMirroring[d] = CGDisplayCopyDisplayMode(d) }
    }
    var cfg: CGDisplayConfigRef?
    CGBeginDisplayConfiguration(&cfg)
    for d in others { CGConfigureDisplayMirrorOfDisplay(cfg, d, mirrored ? kCGNullDirectDisplay : displayID) }
    // .forSession: macOS must not remember a mirror set with the iMac's (virtual) screen in it
    let ok = CGCompleteDisplayConfiguration(cfg, .forSession) == .success
    log(ok ? (mirrored ? "⌘⌥F1: mirroring off" : "⌘⌥F1: everything on the iMac (mirrored)") : "⌘⌥F1: couldn't change the displays")
    if ok { if mirrored { SoundOutput.back() } else { SoundOutput.toIMac() } }   // the sound goes along
    if ok { LayoutMemory.layoutChanged() }
    if ok && mirrored { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { restoreModesAfterMirroring() } }
    if ok && mirrored { say(L("Back to your Mac's own screen.")) }
    if !ok { NSSound(named: "Basso")?.play() }   // only a failure makes a sound (Glass/Pop pinged at every switch)
}

let brightnessTap: CFMachPort? = {
    let mask = CGEventMask(1 << 14) | CGEventMask(1 << 10)   // systemDefined (media keys) + keyDown (F1)
    let callback: CGEventTapCallBack = { _, type, event, _ in
        // macOS switches a slow tap off: switch it on again (and never be slow: own thread, see below)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let t = brightnessTapPort, !stoppingKeys { CGEvent.tapEnable(tap: t, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        if stoppingKeys { return Unmanaged.passUnretained(event) }
        // ⌘⌥F1, as a function key (keyboards set to standard F-keys, or fn ⌘⌥F1 on the Touch Bar: fn may be held) …
        if type == .keyDown {
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            // ⌃⌥⌘ + / ⌃⌥⌘ − (also the keypad's): Sound Delay 10 ms later / earlier, while watching (Mike, 2026-12-17)
            let f = event.flags
            if f.contains(.maskControl) && f.contains(.maskAlternate) && f.contains(.maskCommand) && !f.contains(.maskShift),
               [24, 69, 27, 78].contains(code) {
                let up = code == 24 || code == 69
                DispatchQueue.main.async { menuBar.nudgeSoundDelay(up ? 10 : -10) }
                return nil
            }
            if let s = reviveShortcuts.first(where: { $0.matches(code, nil, event.flags) }) {
                // a held key repeats: ⌘F1 switched mirroring on, off and on again within 2 s (2026-12-25 04:01 and 04:02)
                if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return nil }
                if s.second {
                    DispatchQueue.main.async { useAsSecondDisplay() }
                } else if s.mirror {   // ⌘F1: ours only while connected to the iMac, else macOS's own mirroring
                    guard started, sender.isConnected else { return Unmanaged.passUnretained(event) }
                    DispatchQueue.main.async { forceOntoIMac() }
                } else {
                    DispatchQueue.main.async { hotkeyConnect() }
                }
                return nil
            }
            return Unmanaged.passUnretained(event)
        }
        guard type.rawValue == 14, let ns = NSEvent(cgEvent: event), ns.subtype.rawValue == 8 else {
            return Unmanaged.passUnretained(event)
        }
        let key = (ns.data1 & 0xFFFF0000) >> 16
        let down = ((ns.data1 & 0xFF00) >> 8) == 0xA && (ns.data1 & 0x1) == 0     // not a held key's repeats
        guard key == 2 || key == 3 else { return Unmanaged.passUnretained(event) }
        // … or as the brightness-down key with ⌘⌥
        if let s = reviveShortcuts.first(where: { $0.matches(nil, key, event.flags) }) {
            if s.second {
                if down { DispatchQueue.main.async { useAsSecondDisplay() } }
            } else if s.mirror {
                guard started, sender.isConnected else { return Unmanaged.passUnretained(event) }
                if down { DispatchQueue.main.async { forceOntoIMac() } }
            } else if down {
                DispatchQueue.main.async { hotkeyConnect() }
            }
            return nil
        }
        // With ⌘ / ⌥ / ⌃ held it's a macOS shortcut (⌘F1 = mirror displays on/off, ⌥ = Displays settings):
        // leave it to macOS.
        if !ns.modifierFlags.intersection([.command, .option, .control]).isEmpty { return Unmanaged.passUnretained(event) }
        // Mirrored: both screens are in the same place, so the pointer is always "on the iMac". The keys then stay
        // with the Mac's own screen (the iMac: menu slider, or the iMac keyboard's brightness keys).
        if CGDisplayIsInMirrorSet(displayID) != 0 { return Unmanaged.passUnretained(event) }
        let pointer = CGEvent(source: nil)?.location ?? .zero
        guard started, CGDisplayBounds(displayID).contains(pointer) else { return Unmanaged.passUnretained(event) }
        if down { DispatchQueue.main.async { menuBar.adjust(key == 2 ? 6 : -6) } }
        return nil                                    // the Mac's own screen stays as it is
    }
    guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                      eventsOfInterest: mask, callback: callback, userInfo: nil) else {
        log("brightness keys: not available (allow Accessibility for this app)")
        return nil
    }
    // Its own thread and run loop: a busy or stuck main thread (quitting, a dialog, ejecting drives) must never hold
    // up the Mac's keyboard. On the main run loop it did: only the pointer moved until a forced restart (Mike, 2026-12-15).
    brightnessTapPort = tap
    let t = Thread {
        CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        CFRunLoopRun()
    }
    t.name = "Revive Display keys"
    t.qualityOfService = .userInteractive
    t.start()
    return tap
}()
nonisolated(unsafe) var brightnessTapPort: CFMachPort?
/// Set first thing when quitting: the key hook lets everything through and is switched off.
nonisolated(unsafe) var stoppingKeys = false
func releaseKeyHook() {
    stoppingKeys = true
    if let t = brightnessTapPort { CGEvent.tapEnable(tap: t, enable: false) }
}
/// Quitting may never hang (a hung app with a key hook froze the Mac's keyboard): after 8 s it ends hard, and macOS
/// cleans up the hook and the display itself.
func quitDeadline() {
    DispatchQueue.global().asyncAfter(deadline: .now() + 8) {
        log("stopping took too long: quitting now")
        comeBackIfWanted()      // a hard end must still come back in standby (2026-12-18: the iMac hung, the drives
        exit(0)                 // couldn't be ejected, the app ended and never came back)
    }
}
/// After quitting for "Stop" (standby) or a new picture setting: start again. Once, from whichever end comes first.
private let comeBackLock = NSLock()
nonisolated(unsafe) private var cameBack = false
func comeBackIfWanted() {
    comeBackLock.lock(); defer { comeBackLock.unlock() }
    guard !cameBack else { return }
    cameBack = true
    let args: String
    if relaunchConnected { args = "" }                        // a setting that needs a new picture (Decoding): connected
    else if relaunchInStandby { args = " --args --standby --stopped" }  // "Stop": in standby, listening for ⌘⌥F1
    else { return }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", "sleep 1; open -g -n \"$0\"\(args)", Bundle.main.bundlePath]   // -g: stays in the background
    try? p.run()
}
let pipeline = Pipeline(sender: sender)

/// Screen Recording permission: ask macOS, explain it once, and wait until it's given (instead of quitting).
@MainActor func explainScreenRecording() {
    NSApp.activate(ignoringOtherApps: true)
    let a = NSAlert()
    a.icon = NSImage(systemSymbolName: "rectangle.dashed.badge.record", accessibilityDescription: nil)
    a.messageText = L("Revive Display needs Screen Recording")
    a.informativeText = L("To show your Mac's screen on the iMac, switch on Revive Display in System Settings ▸ Privacy & Security ▸ Screen & System Audio Recording. Revive Display starts by itself once it's allowed (macOS may ask to reopen it).\n\nAlso allow it under Accessibility, so the iMac's keyboard and mouse work.")
    a.addButton(withTitle: L("Open Settings"))
    a.addButton(withTitle: L("Later"))
    if a.runModal() == .alertFirstButtonReturn,
       let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
        NSWorkspace.shared.open(u)
    }
}

func startReviveDisplay() {
    if previewMode { previewNote("Connect Now would add the iMac as a screen and connect."); return }
    guard !started else { return }
    if Handover.pending && !Handover.leaving { Handover.begin(); return }     // the version before still has the picture
    // first start: nothing connects until macOS allows Screen Recording and Accessibility (Setup.swift)
    if !FirstSetup.done {
        menuBar.setStandby(true)
        disks.setEnabled(false)
        FirstSetup.show { afterSetup() }
        return
    }
    started = true
    menuBar.askPasswordIfNeeded()     // in standby the password isn't asked: now it is
    PictureSource.current = .network
    menuBar.refreshSource()
    startHDMIFallbackWatch()
    if !options.captureMain {
        guard let vd = makeVirtualDisplay(options) else {
            // Seen 2026-12-24 23:02: the Mac locked with its screens asleep, a key on the iMac asked for it, macOS refused
            // the display and the app ended for good (no menu, no standby). Now: back to standby, which tries again by
            // itself for 5 minutes once the Mac's screens are on (ConnectRetry).
            log("macOS refused to add the display (the Mac's screens are asleep?): back to standby, trying again by itself")
            ConnectRetry.noteGaveUp()
            appActions.stopToStandby()
            return
        }
        virtualDisplay = vd
        displayID = vd.displayID
        log("added display \"\(options.name)\" (\(options.width)×\(options.height) @ \(options.fps) Hz, id \(displayID))")
    }
    input.start()
    // No iMac within 35 s (opened by hand, or after a restart of the app): don't leave the Mac with an extra screen
    // that shows nothing (it made the MacBook look frozen, 2026-12-14). Back to standby; ⌘⌥F1 tries again.
    // ⌘⌥F1's own 30 s check speaks first; a Mac without its own screen (mini, Studio) keeps the display and waits.
    linkedSinceStart = false
    DispatchQueue.main.asyncAfter(deadline: .now() + 35) {
        // "never linked", not "not linked this second": at 35 s the app was moving from Wi-Fi to the cable (a better link is
        // there: moving), was between the two for a moment and threw a working connection away (2026-12-25 04:11:06).
        guard started, !sender.isConnected, !linkedSinceStart, !headless, !mirrorWhenConnected else { return }
        log("no iMac found in 35 s: removing the iMac screen again (standby)")
        AutoPicture.shared.noteFailure()
        ConnectRetry.noteGaveUp()           // standby keeps trying for 5 minutes (ConnectRetry.swift)
        appActions.stopToStandby()
    }
    disks.setEnabled(UserDefaults.standard.object(forKey: "OpenDrives") as? Bool ?? true)
    menuBar.setStandby(false)
    Task { await startCapture() }
}

/// Every display macOS knows, with what matters for capturing the iMac's one (mirror sets, active or not).
func displayState(_ label: String) {
    var on = [CGDirectDisplayID](repeating: 0, count: 16); var n: UInt32 = 0
    CGGetOnlineDisplayList(16, &on, &n)
    var act = [CGDirectDisplayID](repeating: 0, count: 16); var m: UInt32 = 0
    CGGetActiveDisplayList(16, &act, &m)
    let active = Set(act.prefix(Int(m)))
    let parts = on.prefix(Int(n)).map { id -> String in
        let b = CGDisplayBounds(id)
        return "\(id)\(id == displayID ? "*" : ""){builtin=\(CGDisplayIsBuiltin(id)) active=\(active.contains(id)) mirrorOf=\(CGDisplayMirrorsDisplay(id)) set=\(CGDisplayIsInMirrorSet(id)) main=\(CGDisplayIsMain(id)) at=\(Int(b.origin.x)),\(Int(b.origin.y)) \(Int(b.width))x\(Int(b.height))}"
    }
    log("displays (\(label)): " + parts.joined(separator: " "))
}

func startCapture() async {
    if !CGPreflightScreenCaptureAccess() {
        log("Screen Recording not allowed yet: asking")
        _ = CGRequestScreenCaptureAccess()
        await MainActor.run { explainScreenRecording() }
        while !CGPreflightScreenCaptureAccess() { try? await Task.sleep(nanoseconds: 2_000_000_000) }
        log("Screen Recording allowed")
    }
    // macOS may restore a remembered mirror set in which the iMac's screen is the hidden copy of the Mac's own
    // screen: screen capture can't see a hidden copy (2026-12-15). Take it out; ⌘⌥F1 mirrors onto it again.
    if CGDisplayMirrorsDisplay(displayID) != kCGNullDirectDisplay {
        var cfg: CGDisplayConfigRef?
        CGBeginDisplayConfiguration(&cfg)
        CGConfigureDisplayMirrorOfDisplay(cfg, displayID, kCGNullDirectDisplay)
        let ok = CGCompleteDisplayConfiguration(cfg, .forSession) == .success
        log("the iMac's screen was a hidden mirror copy: \(ok ? "made its own screen again" : "couldn't change that")")
        displayState("after un-mirroring")
    } else {
        displayState("at capture start")
    }
    do {
        var display: SCDisplay?
        // A new display takes a moment to show up for screen capture. Sometimes (after a restart of the app while the
        // Mac's other screens were mirrored, 2026-12-17) it never does: a display change nudges macOS, then we look
        // again; after three rounds, back to standby instead of a dead app.
        for round in 1...3 {
            for _ in 0..<50 {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                display = content.displays.first { $0.displayID == displayID }
                if display != nil { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            if display != nil { break }
            displayState("round \(round): capture can't see the iMac's display")
            let seen = (try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false))?.displays.map { $0.displayID } ?? []
            log("screen capture lists displays \(seen) (also off-screen ones)")
            var cfg: CGDisplayConfigRef?
            CGBeginDisplayConfiguration(&cfg)
            if CGDisplayMirrorsDisplay(displayID) != kCGNullDirectDisplay { CGConfigureDisplayMirrorOfDisplay(cfg, displayID, kCGNullDirectDisplay) }
            let b = CGDisplayBounds(displayID)
            CGConfigureDisplayOrigin(cfg, displayID, Int32(b.origin.x) + (round == 2 ? 1 : 0), Int32(b.origin.y))   // a real change
            log("nudging the display configuration: \(CGCompleteDisplayConfiguration(cfg, .forSession) == .success ? "done" : "failed")")
        }
        guard let display else {
            log("screen capture can't see the display: back to standby")
            DispatchQueue.main.async { appActions.stopToStandby() }
            return
        }
        let mode = CGDisplayCopyDisplayMode(displayID)
        let w = mode?.pixelWidth ?? display.width, h = mode?.pixelHeight ?? display.height
        try await pipeline.start(display: display, width: w, height: h, fps: options.fps, mbps: options.mbps)
        log("capturing \(w)×\(h); \(options.mbps) Mbit/s H.264")
        sender.start()
    } catch {
        log("screen capture failed: \(error)")
        log("allow it in System Settings ▸ Privacy & Security ▸ Screen & System Audio Recording, then start again")
        await MainActor.run { explainScreenRecording() }
        exit(1)
    }
}

/// A Mac with no screen of its own and none plugged in (Mac mini, Mac Studio, Mac Pro, or a MacBook whose screen
/// is gone): nothing to wait for, so it connects at login and the iMac is its screen.
let headless: Bool = {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16); var n: UInt32 = 0
    CGGetOnlineDisplayList(16, &ids, &n)
    // a built-in screen, or a real monitor (a known maker; macOS's stand-in display has none)
    let real = ids.prefix(Int(n)).contains { CGDisplayIsBuiltin($0) != 0 || ![0, 0x756E6B6E].contains(CGDisplayVendorNumber($0)) }
    return !real
}()
/// First start: macOS hasn't allowed everything yet. Standby (the HDMI picture stays), the setup walks through it.
let needsSetup = !previewMode && !FirstSetup.done
if !previewMode { HDMIOutput.repairSource() }   // before the picture source decides how to start
let handingOver = Handover.unfinished()
DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { Updater.shared.sayIfJustUpdated() }
if !previewMode && !handingOver && !Handover.isBridge {
    OldName.clean()
    HotkeyHelper.install()                   // ⌘⌥F1 also opens the app when it's closed
}
if Handover.isBridge { DispatchQueue.main.asyncAfter(deadline: .now() + 6) { Handover.offer() } }
if handingOver {
    log("handover: the version before keeps the picture until this one may take over")
    disks.setEnabled(false)
    menuBar.setStandby(true)
    DispatchQueue.main.async { Handover.begin() }
} else if needsSetup {
    log("first start: setup before anything connects")
    disks.setEnabled(false)
    menuBar.setStandby(true)
    if PictureSource.current == .hdmi {
        HDMIOutput.startWatching()
        for delay in [1.5, 6.0] { DispatchQueue.main.asyncAfter(deadline: .now() + delay) { if !started && PictureSource.current == .hdmi { HDMIOutput.settle() } } }
    }
    DispatchQueue.main.async { FirstSetup.show { afterSetup() } }
} else if previewMode {
    log("preview: menu only, with a pretend iMac")
    if CommandLine.arguments.contains("--setup") { FirstSetup.show {} }   // to look at the first-start window
} else if CommandLine.arguments.contains("--hotkey-second") {
    log("opened by ⌘⌥F2: connecting, the iMac as the second display")
    DispatchQueue.main.async { useAsSecondDisplay() }
} else if CommandLine.arguments.contains("--hotkey") {
    log("opened by ⌘⌥F1: connecting (⌘F1 mirrors)")
    DispatchQueue.main.async { hotkeyConnect() }
} else if launchedAtLogin && headless {
    log("opened at login with no screen attached: connecting at once")
    speakSteps = true
    mirrorWhenConnected = true          // nothing to mirror: the sound and microphone go along, "Everything is on …"
    cue("Tink")
    say(L("Searching for your iMac with Revive Display."))
    startReviveDisplay()
} else if launchedAtLogin || PictureSource.current == .hdmi {
    // standby: nothing sent. With HDMI as the picture source the capture card carries the picture: its output mode is
    // set (a moment later: the screen may still be coming up).
    log(PictureSource.current == .hdmi ? "standby: picture source is HDMI" : "standby (opened at login): ⌘⌥F1 or Connect Now in the menu connects")
    disks.setEnabled(false)
    menuBar.setStandby(true)
    if PictureSource.current != .hdmi && !previewMode {
        // "Connect at Login" (off by default; Mike, 2026-12-24: when the Mac starts the app connects by itself only if that
        // option is checked, otherwise the iMac stays a plain Thunderbolt screen). Not after "Stop Revive Display".
        if launchedAtLogin && !CommandLine.arguments.contains("--stopped") && UserDefaults.standard.bool(forKey: "ConnectAtLogin") {
            ConnectRetry.shared.startAtLogin()
        } else {
            ConnectRetry.shared.startIfWanted()   // after a start that found no iMac
        }
    }
    if PictureSource.current == .hdmi && !previewMode {
        HDMIOutput.startWatching()
        startInputForHDMI()
        for delay in [1.5, 6.0] { DispatchQueue.main.asyncAfter(deadline: .now() + delay) { if !started && PictureSource.current == .hdmi { HDMIOutput.settle() } } }
    }
} else {
    startReviveDisplay()
}

// The Mac locks (sleep, screen saver, ⌃⌘Q): the lock screen can't be captured, so the iMac shows the "locked"
// card and it is said out loud; unlocked: the live picture again.
func macDidLock(_ how: String) {
    guard !macLocked else { return }
    log("Mac locked\(how): showing the lock screen copy on the iMac")
    macLocked = true
    pipeline.setLocked(true)
    // spoken only when the iMac carries the picture (⌘⌥F1 used, mirrored, or the iMac is the main screen)
    if speakSteps || CGDisplayIsInMirrorSet(displayID) != 0 || CGMainDisplayID() == displayID {
        say(L("Your Mac is locked. Type your password and press Return."))
    }
}
func macDidUnlock(_ how: String) {
    guard macLocked else { return }
    log("Mac unlocked\(how)")
    macLocked = false
    pipeline.setLocked(false)
    if menuBar.asleepWithMac { menuBar.wakeWithMac() }   // its screens are on again, even if macOS didn't say so
}
let lockObservers = [
    DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { _ in macDidLock("") },
    DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { _ in macDidUnlock("") },
]
// macOS's two notices can come in the wrong order or not at all (around display sleep and wake both came within one
// second, 2026-12-23), and the iMac then kept the lock screen copy although the Mac was unlocked: nothing moved until the
// next lock. So the real state is looked at every second; two looks in a row that differ from what we think settle it.
nonisolated(unsafe) var lockDisagrees = 0
let lockStateWatch: Timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
    let really = TypeAhead.screenIsLocked()
    if really == macLocked { lockDisagrees = 0; return }
    lockDisagrees += 1
    guard lockDisagrees >= 2 else { return }
    lockDisagrees = 0
    if really { macDidLock(" (seen, no notice from macOS)") } else { macDidUnlock(" (seen, no notice from macOS)") }
}

// Once every 5 s: frames sent, bit rate, frames skipped because the link was busy.
let statsTimer = DispatchSource.makeTimerSource(queue: .main)
statsTimer.schedule(deadline: .now() + 5, repeating: 5)
statsTimer.setEventHandler {
    let (frames, skipped, delays) = pipeline.stats()
    let mbit = Double(sender.takeSentBytes()) * 8 / 5 / 1_000_000
    if frames > 0 || skipped > 0 {
        var line = String(format: "%.0f fps, %.1f Mbit/s, %d skipped", Double(frames) / 5, mbit, skipped)
        // Like a game's counter (Mike, 2026-12-25): the full rate while nothing is lost (a still picture is sent once a
        // second, which read as "1 fps is pretty bad"), and what really got through while pictures are being skipped.
        menuBar.setFPS(skipped == 0 ? Double(options.fps) : Double(frames) / 5)
        if !delays.isEmpty {   // capture → on the glass (direct output on Revive Display reports it)
            let sorted = delays.sorted()
            line += String(format: "; delay to screen: median %.0f ms, best %.0f, worst %.0f",
                           sorted[sorted.count / 2], sorted.first!, sorted.last!)
            menuBar.setDelay(sorted[sorted.count / 2])
        }
        log(line)
    }
}
statsTimer.resume()

// Stopping (Ctrl-C, kill, or "Stop Revive Display"): eject the iMac's drives, lid sleep back on (clamshell mode),
// then the display goes away.
func stopCleanly() {
    releaseKeyHook()
    quitDeadline()
    log("stopping: ejecting the iMac's drives, then the display goes away")
    input.stop()                                   // let go of any key or button still held from the iMac's keyboard
    disks.ejectAll()
    menuBar.restoreClamshell()
}
var stopSources: [DispatchSourceSignal] = []
for sig in [SIGINT, SIGTERM] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler { DispatchQueue.global().async { stopCleanly(); exit(0) } }
    src.resume()
    stopSources.append(src)
}
// "Stop Revive Display" / ⌘Q: the drives are ejected in the background (no beach ball), then the app quits
// (DockDelegate.applicationShouldTerminate).

app.run()

/// Which link Revive Display uses (menu: Connection ▸). Saved for the next start.
enum ConnectionMode: String, CaseIterable {
    case automatic, thunderbolt, cable, wifi
    var title: String {
        switch self {
        case .automatic: return L("Automatic (Thunderbolt 3, Ethernet cable, Thunderbolt 2, then Wi-Fi)")
        case .thunderbolt: return L("Thunderbolt only")
        case .cable: return L("Ethernet cable only")
        case .wifi: return L("Wi-Fi only")
        }
    }
    static var current: ConnectionMode {
        get { ConnectionMode(rawValue: UserDefaults.standard.string(forKey: "ConnectionMode") ?? "") ?? .automatic }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "ConnectionMode") }
    }
}
