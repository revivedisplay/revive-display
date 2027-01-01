// Revive Disk on the Mac: drives plugged into the iMac appear in Finder like local drives, read and write.
// The iMac passes each whole drive through unchanged (share "Disks": one raw image file per drive); this opens
// it with macOS's own disk-image tool, so macOS mounts and writes the drive itself (APFS, HFS+, exFAT…).
//
// Safety: a drive the user ejected in Finder is not opened again until it is unplugged and plugged in again;
// quitting Revive Display ejects every drive cleanly first (data flushed), never by force.
import AppKit
import Foundation
import Network
import NetFS
import ReviveStream

final class DiskManager {
    private let q = DispatchQueue(label: "revive.display.disks")
    private var host: String
    private var share: String?                    // where "Disks" is mounted on this Mac
    private var attached: [String: String] = [:]  // drive name → /dev/diskN (the whole drive)
    private var ejectedByUser = Set<String>()     // left alone until unplugged
    private var lastAnnounced = Set<String>()
    /// Set when the app is quitting: nothing new is opened or mounted from then on (a refresh already queued behind the
    /// eject re-opened the iMac's drive list during the quit, 2026-12-17).
    private let closingLock = NSLock()
    private var closingFlag = false
    private var closing: Bool { closingLock.lock(); defer { closingLock.unlock() }; return closingFlag }

    init(host: String) { self.host = host }

    /// The iMac's address on the link the picture uses. Only switched while no drive of it is open here.
    func setHost(_ h: String) {
        q.async {
            guard h != self.host, self.attached.isEmpty else { return }
            if let s = self.share { _ = Self.run("/usr/sbin/diskutil", ["unmount", s]); self.share = nil }
            self.host = h
        }
    }

    private var enabled = true
    /// Drives ▸ Open … on this Mac: off = eject them all and open none.
    func setEnabled(_ on: Bool) {
        q.async {
            self.enabled = on
            if !on && !self.attached.isEmpty { log("drives: switched off in the menu")
                // from another queue: ejectAll waits for this one, and waiting for itself ended the app (crash, 0.65)
                DispatchQueue.global().async { self.ejectAll(forQuit: false) }
            }
        }
    }

    /// The iMac is about to go away (shut down, restart, update): eject everything now and don't open the drives again
    /// for a minute (the list from before would otherwise open them again within seconds). Waits until they're out.
    func closeBeforeIMacGoesAway() {
        q.sync { self.enabled = false }
        ejectAll(forQuit: false)
        q.asyncAfter(deadline: .now() + 60) {
            self.enabled = UserDefaults.standard.object(forKey: "OpenDrives") as? Bool ?? true
        }
    }

    /// The iMac's current list of drives (from revive-control "disks").
    func update(_ names: [String]) {
        q.async { if self.enabled && !self.closing { self.sync(Set(names)) } }
    }

    private func sync(_ names: Set<String>) {
        // The iMac gone: touching the share (or asking hdiutil about it) can block for a minute, and a quit waits for this queue.
        guard !closing, Self.reachable(host) else { return }
        // Unplugged on the iMac: forget it (macOS has already lost the drive; detach what is left).
        for (name, dev) in attached where !names.contains(name) {
            log("drive \"\(name)\" was unplugged on the iMac")
            _ = hdiutil(["detach", dev, "-force"])
            attached[name] = nil
        }
        ejectedByUser = ejectedByUser.intersection(names)
        // Ejected in Finder: don't open it again by ourselves.
        let present = attachedDevices()
        for (name, dev) in attached where !present.contains(dev) {
            log("drive \"\(name)\" was ejected on this Mac: left alone until it is plugged in again")
            attached[name] = nil
            ejectedByUser.insert(name)
        }
        let new = names.subtracting(attached.keys).subtracting(ejectedByUser)
        if new != lastAnnounced { lastAnnounced = new; if !new.isEmpty { log("drives on the iMac to open: \(new.sorted())") } }
        guard !new.isEmpty else { return }
        // Never twice: a drive still attached from an earlier run (or over another link) is taken over, not
        // opened again (two copies of one disk on one Mac would destroy it).
        for name in new.sorted() {
            if let dev = Self.existingAttachment(of: name) {
                attached[name] = dev
                log("drive \"\(name)\" was still open here (\(dev)): using that")
            }
        }
        let rest = new.subtracting(attached.keys)
        guard !rest.isEmpty, !closing, let base = mountShare() else { return }
        for name in rest.sorted() {
            let image = "\(base)/\(name)/\(name).dmg"
            guard FileManager.default.fileExists(atPath: image) else { log("not found: \(image)"); continue }
            // Read-only unless the user allowed changes (Mike, 2026-12-18): a link that drops while the Mac writes
            // damages the drive (Data Internal on iMac2: catalog errors). Reading can't hurt anything.
            let writable = DiskManager.writable
            let out = hdiutil(["attach", "-imagekey", "diskimage-class=CRawDiskImage", "-plist"]
                              + (writable ? [] : ["-readonly"]) + [image])
            if let dev = wholeDisk(fromPlist: out) {
                attached[name] = dev
                log("drive \"\(name)\" opened as \(dev)\(writable ? "" : " (read-only)")")
                // macOS mounts a while later: then close macOS's own helper volumes on it again
                q.asyncAfter(deadline: .now() + 6) { [weak self] in self?.hideHelperVolumes(of: dev, drive: name) }
            } else {
                log("drive \"\(name)\" could not be opened")
                ejectedByUser.insert(name)          // don't retry every 3 s
            }
        }
    }

    /// The iMac's drives open read-only unless this is on (menu: Allow Changes on the iMac's Drives).
    static var writable: Bool {
        get { UserDefaults.standard.bool(forKey: "DrivesWritable") }
        set { UserDefaults.standard.set(newValue, forKey: "DrivesWritable") }
    }

    /// Ejects every drive cleanly (flushes all data first). Called when Revive Display quits.
    func ejectAll(forQuit: Bool = true) {
        if forQuit { closingLock.lock(); closingFlag = true; closingLock.unlock(); Self.killRunning() }
        q.sync {
            // The iMac gone (cable pulled, restarted): every tool would wait out its timeout in turn and the quit's 8 s
            // deadline would kill the app before anything is detached. Then straight to the forced detach, short timeouts.
            let up = (attached.isEmpty && share == nil) || Self.reachable(host)
            if !up { log("drives: the iMac doesn't answer, detaching by force") }
            let t = up ? 10.0 : 3.0
            // All drives at once, each: its volumes first (also those macOS shows as a separate inner disk, e.g.
            // an APFS container's "… - Data"), through diskutil, which asks Spotlight & co. to let go; then detach.
            let group = DispatchGroup()
            let lock = NSLock()
            var results: [String] = []
            for (name, dev) in attached {
                group.enter()
                DispatchQueue.global().async {
                    // normal eject first (writes everything out); if something (often Spotlight indexing the
                    // drive) still holds it after ~10 s, by force
                    if !up {   // the drive is already gone with the iMac: one forced detach is enough (each step could wait out its timeout)
                        let r = Self.run("/usr/bin/hdiutil", ["detach", dev, "-force"], timeout: 3)
                        lock.lock()
                        results.append(r.contains("ejected") ? "drive \"\(name)\" ejected"
                                       : "drive \"\(name)\": eject it in Finder (\(r.trimmingCharacters(in: .whitespacesAndNewlines)))")
                        lock.unlock()
                        group.leave()
                        return
                    }
                    let inners = Self.innerDisks(of: dev)
                    var ok = up
                    if up { for inner in inners { ok = Self.run("/usr/sbin/diskutil", ["unmountDisk", inner], timeout: t).contains("successful") && ok } }
                    if !ok { for inner in inners { _ = Self.run("/usr/sbin/diskutil", ["unmountDisk", "force", inner], timeout: t) } }
                    if !up || !Self.run("/usr/sbin/diskutil", ["unmountDisk", dev], timeout: t).contains("successful") {
                        _ = Self.run("/usr/sbin/diskutil", ["unmountDisk", "force", dev], timeout: t)
                    }
                    var r = up ? Self.run("/usr/bin/hdiutil", ["detach", dev], timeout: t) : ""
                    if !r.contains("ejected") { r = Self.run("/usr/bin/hdiutil", ["detach", dev, "-force"], timeout: t) }
                    lock.lock()
                    results.append(r.contains("ejected") ? "drive \"\(name)\" ejected"
                                   : "drive \"\(name)\": eject it in Finder (\(r.trimmingCharacters(in: .whitespacesAndNewlines)))")
                    lock.unlock()
                    group.leave()
                }
            }
            if group.wait(timeout: .now() + (up ? 30 : 4)) == .timedOut { log("drives: still ejecting: eject the rest in Finder (they are taken over on the next start, never opened twice)") }
            results.forEach { log($0) }
            attached.removeAll()
            // and the share itself: the iMac allows one connection, a leftover one would lock out the next start
            if let s = share {
                if !up { _ = Self.run("/usr/sbin/diskutil", ["unmount", "force", s], timeout: 2) }
                else if !Self.run("/usr/sbin/diskutil", ["unmount", s], timeout: t).contains("successful") {
                    _ = Self.run("/usr/sbin/diskutil", ["unmount", "force", s], timeout: t)
                }
                share = nil
            }
        }
    }

    /// The iMac's file sharing (port 445) answers within `timeout` seconds.
    static func reachable(_ host: String, timeout: Double = 1.5) -> Bool {
        let c = NWConnection(host: NWEndpoint.Host(host), port: 445, using: .tcp)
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

    /// /dev/diskN of an attached image of this drive ("…/<name>/<name>.dmg" on any Revive Disk share), if any.
    static func existingAttachment(of name: String) -> String? {
        let info = run("/usr/bin/hdiutil", ["info"])
        var lastPath: String?
        for line in info.split(separator: "\n") {
            if line.hasPrefix("image-path") { lastPath = line.components(separatedBy: ": ").dropFirst().joined(separator: ": ") }
            else if line.hasPrefix("/dev/disk"), let p = lastPath, p.hasSuffix("/\(name)/\(name).dmg") {
                lastPath = nil
                return String(line.split(separator: "\t").first ?? "").trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    /// An iMac's macOS disk holds macOS's own helper volumes too (Preboot, Recovery, VM, Update, and tiny ones such as
    /// "iMacSSD 15.x.x"). On its own Mac they're hidden; opened over the network Finder showed them. They're closed
    /// again; the System and Data volumes and ordinary volumes of 100 MB and up stay (Mike, 2026-12-18).
    private func hideHelperVolumes(of dev: String, drive: String) {
        for container in Self.innerDisks(of: dev) {
            let out = Self.run("/usr/sbin/diskutil", ["apfs", "list", "-plist", container], timeout: 10)
            guard let data = out.data(using: .utf8),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let containers = plist["Containers"] as? [[String: Any]] else { continue }
            for c in containers {
                for v in (c["Volumes"] as? [[String: Any]]) ?? [] {
                    guard let id = v["DeviceIdentifier"] as? String else { continue }
                    let roles = (v["Roles"] as? [String]) ?? []
                    let used = (v["CapacityInUse"] as? Int) ?? 0
                    // the System volume stays: Finder shows the disk through it ("iMacSSD"), and keeps "- Data" out of
                    // its sidebar (with System hidden the iMac's SSD was gone from Finder, 2026-12-18)
                    let keep = roles.contains("Data") || roles.contains("System") || (roles.isEmpty && used >= 100_000_000)
                    if keep { continue }
                    let r = Self.run("/usr/sbin/diskutil", ["unmount", id], timeout: 10)
                    if r.contains("unmounted") {
                        log("drive \"\(drive)\": hid macOS's \(roles.first ?? "helper") volume \"\((v["Name"] as? String) ?? id)\"")
                    }
                }
            }
        }
    }

    /// Disks macOS made on top of `dev` (synthesized APFS containers whose physical store is dev).
    static func innerDisks(of dev: String) -> [String] {
        let base = dev.replacingOccurrences(of: "/dev/", with: "")
        var out: [String] = [], current: String?
        for line in run("/usr/sbin/diskutil", ["list"]).split(separator: "\n") {
            if line.hasPrefix("/dev/disk") { current = line.split(separator: " ").first.map(String.init) }
            else if let c = current, line.contains("Physical Store \(base)s") || line.hasSuffix("Physical Store \(base)") {
                if !out.contains(c) { out.append(c) }
            }
        }
        return out
    }

    private static let runningLock = NSLock()
    private static var running: [Process] = []
    /// Quitting: whatever disk tool is still running (a refresh stuck on a dead share) is stopped, so the drive queue is free.
    static func killRunning() {
        runningLock.lock(); let ps = running; runningLock.unlock()
        for p in ps where p.isRunning { p.terminate() }
    }

    /// Runs a tool and returns its output; stops it after `timeout` seconds (a stuck eject must never hang us).
    @discardableResult
    static func run(_ tool: String, _ args: [String], timeout: Double = 60) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out; p.standardError = out
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        guard (try? p.run()) != nil else { return "" }
        runningLock.lock(); running.append(p); runningLock.unlock()
        defer { runningLock.lock(); running.removeAll { $0 === p }; runningLock.unlock() }
        if done.wait(timeout: .now() + timeout) == .timedOut { p.terminate(); _ = done.wait(timeout: .now() + 2) }
        let d = out.fileHandleForReading.availableData
        return String(data: d, encoding: .utf8) ?? ""
    }

    // MARK: helpers

    /// Mounts smb://<host>/Disks as guest (hidden from the Finder sidebar), or reuses an existing mount.
    private func mountShare() -> String? {
        if let s = share, FileManager.default.fileExists(atPath: s) { return s }
        if let existing = existingShareMount() { share = existing; return existing }
        guard let url = URL(string: "smb://\(host)/Disks") else { return nil }
        let open: NSMutableDictionary = [kNetFSUseGuestKey: true]
        let mount: NSMutableDictionary = [kNetFSMountFlagsKey: MNT_DONTBROWSE]
        var points: Unmanaged<CFArray>?
        log("opening the iMac's drive list \(url.absoluteString)")
        open[kNAUIOptionKey] = kNAUIOptionNoUI          // never a login dialog
        let r = NetFSMountURLSync(url as CFURL, nil, nil, nil, open, mount, &points)
        if r == 0 || r == EEXIST, let path = (points?.takeRetainedValue() as? [String])?.first ?? existingShareMount() {
            share = path
            return path
        }
        log("can't open the iMac's drive list (smb://\(host)/Disks): error \(r)")
        return nil
    }

    private func existingShareMount() -> String? {
        var stats: UnsafeMutablePointer<statfs>?
        let n = getmntinfo(&stats, MNT_NOWAIT)
        guard n > 0, let stats else { return nil }
        for i in 0..<Int(n) {
            var s = stats[i]
            let from = withUnsafePointer(to: &s.f_mntfromname) { String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)) }
            let on = withUnsafePointer(to: &s.f_mntonname) { String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)) }
            if from.lowercased().contains(host.lowercased()) && from.hasSuffix("/Disks") { return on }
        }
        return nil
    }

    private func attachedDevices() -> Set<String> {
        let out = hdiutil(["info", "-plist"])
        guard let data = out.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let images = plist["images"] as? [[String: Any]] else { return [] }
        var devs = Set<String>()
        for img in images {
            for e in img["system-entities"] as? [[String: Any]] ?? [] {
                if let d = e["dev-entry"] as? String { devs.insert(d) }
            }
        }
        return devs
    }

    private func wholeDisk(fromPlist out: String) -> String? {
        guard let data = out.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]] else { return nil }
        let devs = entities.compactMap { $0["dev-entry"] as? String }
        return devs.min { $0.count < $1.count }     // /dev/diskN rather than /dev/diskNsM
    }

    @discardableResult
    private func hdiutil(_ args: [String]) -> String {
        Self.run("/usr/bin/hdiutil", args, timeout: 20)
    }
}
