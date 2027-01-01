import Compression
import AppKit
import CryptoKit
import Network
import Security
import ReviveStream

/// Check for Updates: Revive Display and the iMac's Revive Display. Offer only: nothing is downloaded or installed until the
/// user clicks (Mike: never force updates; checking can be switched off).
/// One Update button (Mike, 2026-12-24): the Mac app first, then the iMac. The order, the note kept across the app's
/// relaunch and the failure rules are in UpdatesFlow.swift; this file does the work of each part.
/// Trust: the release manifest (revive-display-update.json) must carry a valid signature from the Revive Display update key
/// (reviveos/keys/revive-update-private.pem, made by reviveos/make-update.sh); every download must match its SHA-256 from
/// that manifest; the new Revive Display must be signed by team 5J73UL97J2; the iMac checks signature + SHA-256 again.
final class Updater {
    static let shared = Updater()
    static let releases = URL(string: "https://github.com/revivedisplay/revive-display-releases/releases")!
    /// Testing: `-UpdateBaseURL file:///…/release-0.32/` at launch reads a local release (still signature-checked).
    private let base = UserDefaults.standard.string(forKey: "UpdateBaseURL").flatMap(URL.init(string:))
        ?? URL(string: "https://github.com/revivedisplay/revive-display-releases/releases/latest/download/")!
    /// Public half of the update key (PKCS#1, DER).
    private let publicKeyDER = "MIIBCgKCAQEAwTvKyJmKg01W+KUx/r9Z6uqZIHwvIGPrWdmJH3/V37mQFijBviWCwz8DpRrorJdAeb1hHn0RwqUrOuly2BiKqUpx77ciSNjksb03L0Nm4WyCnTX4jeLupwVXmekOVPEqGh2Ex2UbQaVFn9EaVA4h9m4M1I9wQ7y+mYE0mHdvyr2l7pgC+aT+OFKJqXHAEiRnnKpUYyd+ESPd4FS580wn8tWv2JQzAmTfaYXUJZY9YsNHyge94TEjWogC23VOQNvJZ23PQGr4xao6WyDUNXbFkzoM6UTVpKeDwousBdIR99Z+8gT78yBEgx7Aeq5vHkWHSh5McBXKJx2va1/SLXbcYQIDAQAB"

    /// `xz`: the same file compressed for the download (GitHub takes files up to 2 GB; the iMac system is 3.7 GB):
    /// downloaded and checked, unpacked here, then the unpacked file checked against `sha256` as before.
    final class Item { let version: String; let url: URL; let size: Int; let sha256: String; let xz: Item?
        init(version: String, url: URL, size: Int, sha256: String, xz: Item? = nil) {
            self.version = version; self.url = url; self.size = size; self.sha256 = sha256; self.xz = xz }
    }
    private(set) var reviveOS: Item?
    private(set) var reviveDisplay: Item?
    private(set) var notes = ""
    private(set) var manifest = Data(), signature = Data()
    /// What the menu shows (main thread).
    private(set) var status = L("Not checked yet.")
    private(set) var busy = false
    /// An update the user started is running: its steps also show outside the menu (UpdatePanel). Main thread.
    private var installing = false, failed = false
    /// The last update the user started ended in a failure: the menu keeps saying why and offers "Try Again". Main thread.
    private(set) var lastRunFailed = false
    /// "Step 1 of 2: …" above the status while a click runs (main thread). `shownStatus` is what every view shows.
    private(set) var stepLine: String?
    var shownStatus: String { stepLine.map { $0 + "\n" + status } ?? status }
    /// The small box at the top of the menu has room for the step itself (not for "Updated to …" above it) and the status.
    var progressText: String { stepLine.map { ($0.components(separatedBy: "\n").last ?? $0) + "\n" + status } ?? status }
    private func begin() { installing = true; failed = false; lastRunFailed = false; busy = true; onChange?() }
    private lazy var flow: OneUpdate = {
        let f = OneUpdate(host: self, store: DefaultsUpdateStore()); f.note = { log($0) }; return f
    }()
    /// "started" at click time (main thread): the new app opens the way this one was, in standby or not.
    private var reopenArgs = ""
    /// At the start: this version was just installed by the app itself. And if the click that did it was the one Update
    /// button with an iMac to update too, step 2 goes on now (UpdatesFlow.swift).
    func sayIfJustUpdated() {
        defer { resumePendingUpdate() }
        guard let v = UserDefaults.standard.string(forKey: "JustUpdatedTo") else { return }
        UserDefaults.standard.removeObject(forKey: "JustUpdatedTo")
        guard v == Self.appVersion else { return }
        status = L("Updated to Revive Display %@.", v); onChange?()
        log("updates: now running \(v)")
    }
    var onChange: (() -> Void)?
    /// The version an iMac got and has not been restarted into yet, and when the app sent it the restart. The status
    /// "… has Revive Display 0.73. Restart it to use it." stayed in the menu after the restart (Mike, 2026-12-25): the iMac
    /// says its new version right after the install already, so the version alone can't tell. A restart sent by the app, and
    /// the iMac answering again afterwards, can.
    private var waitsForRestart: String?
    private var restartSentAt: Date?
    func noteRestartSent() { DispatchQueue.main.async { self.restartSentAt = Date() } }
    /// The settings connection is up (again) and the iMac says its version. Main thread.
    func imacAnswers(version v: String) {
        guard let w = waitsForRestart, w == v, let t = restartSentAt, Date().timeIntervalSince(t) > 8, !busy else { return }
        waitsForRestart = nil; restartSentAt = nil
        status = L("You have the latest version.")          // the menu says "Everything is up to date." for it
        log("updates: the iMac is back with Revive Display \(v)")
        onChange?()
    }
    var onIMacUpdated: ((String) -> Void)?

    var checkAutomatically: Bool {
        get { UserDefaults.standard.object(forKey: "CheckForUpdates") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "CheckForUpdates") }
    }
    static var appVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }

    /// Test builds are called 0.71.1b, 0.71.2b, … and the public version after them 0.72: only the numbers count.
    static func isNewer(_ a: String, than b: String) -> Bool { UpdateVersion.isNewer(a, than: b) }
    var reviveDisplayUpdate: Item? {
        // the build under the old ID has this version's installer inside: that is its update (Handover)
        if Handover.isBridge { return Item(version: Self.appVersion, url: Bundle.main.bundleURL, size: 0, sha256: "") }
        return reviveDisplay.flatMap { Self.isNewer($0.version, than: Self.appVersion) ? $0 : nil }
    }
    func reviveOSUpdate(imacVersion: String?) -> Item? {
        guard let w = reviveOS, let v = imacVersion else { return nil }
        return v == "unknown" || Self.isNewer(w.version, than: v) ? w : nil
    }

    private func set(_ s: String, busy b: Bool = false) {
        DispatchQueue.main.async {
            self.status = s; self.busy = b
            if self.installing {
                // no window of its own (Mike, 2026-12-25: "this window I don't want to see"): the menu shows every step
                if !b { self.installing = false; self.lastRunFailed = self.failed; self.failed = false; self.stepLine = nil }
            }
            self.onChange?()
        }
    }

    // MARK: check

    /// At start (8 s after launch) and every hour after: a check if the last one is over 20 hours old.
    func startAutomaticChecks() {
        let t = Timer(timeInterval: 3600, repeats: true) { [weak self] _ in self?.checkIfDue() }
        RunLoop.main.add(t, forMode: .common)
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in self?.checkIfDue() }
    }
    private func checkIfDue() {
        guard checkAutomatically, !busy else { return }
        let last = UserDefaults.standard.double(forKey: "LastUpdateCheck")
        if Date().timeIntervalSince1970 - last > 20 * 3600 || base.isFileURL { check() }
    }

    func check() {
        DispatchQueue.main.async { self.lastRunFailed = false }
        set(L("Checking for updates…"), busy: true)
        Task {
            do {
                try await loadManifest()
                DispatchQueue.main.async {
                    self.set(self.reviveDisplayUpdate.map { L("Update available: %@", "Revive Display \($0.version)") } ?? L("You have the latest version."))
                    // test mode only (local release folder): -UpdateTestInstall YES presses the Update button once, as the
                    // user would: the offered Revive Display, and the iMac too if one is connected and has an update
                    if self.base.isFileURL, UserDefaults.standard.bool(forKey: "UpdateTestInstall") { DispatchQueue.main.async { self.updateAll() } }
                }
            } catch {
                log("updates: \(error)")
                // Nothing is published at the address (the server says "not found"): there is no update. That is not a
                // failed check (Mike, 2026-12-25: "it shouldn't say couldn't check when it just doesn't find a new update").
                if (error as? Fail)?.text == L("No update has been published yet.") { set(L("You have the latest version.")); return }
                set(L("Couldn't check for updates. %@", (error as? Fail)?.text ?? error.localizedDescription))
            }
        }
    }

    /// The signed list from the server (or the local test folder), checked; what is in it is kept for the offers. Throws Fail.
    /// (The same code the check always had: only moved, so the one Update button can also check after the app reopened.)
    private func loadManifest() async throws {
        var r = URLRequest(url: base.appendingPathComponent("revive-display-update.json")); r.cachePolicy = .reloadIgnoringLocalCacheData
        var rs = URLRequest(url: base.appendingPathComponent("revive-display-update.json.sig")); rs.cachePolicy = .reloadIgnoringLocalCacheData
        let (m, resp) = try await URLSession.shared.data(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? (base.isFileURL ? 200 : 0)
        guard code == 200 else { throw Fail(code == 404 ? L("No update has been published yet.") : L("The server answered %@.", String(code))) }
        let (sig, _) = try await URLSession.shared.data(for: rs)
        guard verify(m, sig) else { throw Fail(L("The update list isn't signed by Revive Display.")) }
        guard let j = try JSONSerialization.jsonObject(with: m) as? [String: Any] else { throw Fail(L("The update list can't be read.")) }
        func item(_ k: String) -> Item? {
            guard let d = j[k] as? [String: Any], let v = d["version"] as? String, let u = (d["url"] as? String).flatMap(URL.init(string:)),
                  let n = d["size"] as? Int, let h = d["sha256"] as? String else { return nil }
            var packed: Item?
            if let x = d["xz"] as? [String: Any], let xu = (x["url"] as? String).flatMap(URL.init(string:)),
               let xn = x["size"] as? Int, let xh = x["sha256"] as? String {
                packed = Item(version: v, url: xu, size: xn, sha256: xh.lowercased())
            }
            return Item(version: v, url: u, size: n, sha256: h.lowercased(), xz: packed)
        }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "LastUpdateCheck")
        let os = item("reviveos"), app = item("revivedisplay"), text = j["notes"] as? String ?? ""
        await MainActor.run {
            self.manifest = m; self.signature = sig
            self.reviveOS = os; self.reviveDisplay = app
            self.notes = text
            log("updates: Revive Display \(self.reviveOS?.version ?? "-"), Revive Display \(self.reviveDisplay?.version ?? "-")")
        }
    }
    struct Fail: Error { let text: String; init(_ t: String) { text = t } }

    private func verify(_ data: Data, _ sig: Data) -> Bool {
        guard let der = Data(base64Encoded: publicKeyDER),
              let key = SecKeyCreateWithData(der as CFData, [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary, nil)
        else { return false }
        return SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, data as CFData, sig as CFData, nil)
    }

    // MARK: download (to ~/Library/Caches/com.revivedisplay.app, checked against the manifest)

    private func download(_ it: Item, what: String) async throws -> URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("com.revivedisplay.app")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(it.url.lastPathComponent)
        if (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? Int) == it.size, try sha256(dest) == it.sha256 { return dest }
        set(L("Downloading %@…", what), busy: true)
        let d = ProgressDelegate { f in self.set(L("Downloading %@… %@", what, "\(Int(f * 100)) %"), busy: true) }
        let src = base.isFileURL ? base.appendingPathComponent(it.url.lastPathComponent) : it.url   // test mode: local folder
        let (tmp, _) = try await URLSession.shared.download(from: src, delegate: d)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tmp, to: dest)
        set(L("Checking %@…", what), busy: true)
        guard try sha256(dest) == it.sha256 else { try? FileManager.default.removeItem(at: dest); throw Fail(L("The download is damaged. Try again.")) }
        return dest
    }
    /// The file itself, or (when the release has it) its compressed copy, unpacked and checked.
    private func fetch(_ it: Item, what: String) async throws -> URL {
        guard let packed = it.xz else { return try await download(it, what: what) }
        let dest = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.revivedisplay.app").appendingPathComponent(it.url.lastPathComponent)
        if (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? Int) == it.size, try sha256(dest) == it.sha256 { return dest }
        // system images of other versions left by earlier updates (3.7 GB each)
        let folder = dest.deletingLastPathComponent()
        for f in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where f.hasSuffix("-root.img") && f != dest.lastPathComponent {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(f))
        }
        let xz = try await download(packed, what: what)
        set(L("Unpacking %@…", what), busy: true)
        try? FileManager.default.removeItem(at: dest)
        FileManager.default.createFile(atPath: dest.path, contents: nil)
        var hash = SHA256(), written = 0, lastPct = -1
        do {
            let out = try FileHandle(forWritingTo: dest); defer { try? out.close() }
            let inp = try FileHandle(forReadingFrom: xz); defer { try? inp.close() }
            let filter = try OutputFilter(.decompress, using: .lzma) { data in
                guard let data else { return }
                out.write(data); hash.update(data: data); written += data.count
                let pct = it.size > 0 ? written * 100 / it.size : 0
                if pct != lastPct { lastPct = pct; self.set(L("Unpacking %@… %@", what, "\(pct) %"), busy: true) }
            }
            while let chunk = try inp.read(upToCount: 4 << 20), !chunk.isEmpty { try filter.write(chunk) }
            try filter.finalize()
        }
        try? FileManager.default.removeItem(at: xz)
        guard written == it.size, hash.finalize().map({ String(format: "%02x", $0) }).joined() == it.sha256 else {
            try? FileManager.default.removeItem(at: dest); throw Fail(L("The download is damaged. Try again."))
        }
        return dest
    }
    private final class ProgressDelegate: NSObject, URLSessionDownloadDelegate {
        let report: (Double) -> Void; var last = -1
        init(_ r: @escaping (Double) -> Void) { report = r }
        func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64, totalBytesWritten w: Int64, totalBytesExpectedToWrite t: Int64) {
            guard t > 0 else { return }
            let p = Int(w * 100 / t); if p != last { last = p; report(Double(w) / Double(t)) }
        }
        func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
    }
    private func sha256(_ url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url); defer { try? h.close() }
        var d = SHA256()
        while let chunk = try h.read(upToCount: 8 << 20), !chunk.isEmpty { d.update(data: chunk) }
        return d.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: the one Update button

    /// The button (main thread). The Mac app first, then the iMac; what is part of this click depends on what is on offer and
    /// whether an iMac is connected (UpdatePlan). The order and the failure rules are in UpdatesFlow.swift.
    func updateAll() {
        if Handover.isBridge { Handover.install(); return }     // the build under the old ID: its own last step, the app only
        if previewMode { previewNote("The update would now be downloaded and installed."); return }
        guard !busy else { return }
        let imac = menuBar.updateTarget
        guard let plan = UpdatePlan.make(appOffer: reviveDisplayUpdate?.version,
                                         imacOffer: imac.flatMap { reviveOSUpdate(imacVersion: $0.version)?.version },
                                         imacName: imac?.name ?? options.name, imacConnected: imac != nil) else { return }
        log("updates: Update clicked: \(plan.steps.map { $0 == .app ? "app \(plan.app ?? "")" : "iMac \(plan.imac ?? "")" }.joined(separator: ", then "))\(plan.imacMissing ? " (no iMac connected)" : "")")
        reopenArgs = started ? "" : " --args --standby"   // back the way it was: in standby if it was
        begin()
        Task { await flow.run(plan) }
    }

    /// At the start of the app (sayIfJustUpdated): step 2 of a click that updated the app first, if its note is still good.
    func resumePendingUpdate() {
        guard !previewMode, !Handover.isBridge, !busy, let m = flow.takePending() else { return }
        log("updates: going on with the iMac (\(m.imacName), \(m.imacVersion)) after the app update to \(m.appVersion)")
        begin()
        Task { await flow.resume(m) }
    }
    private func run(_ tool: String, _ args: [String]) throws {
        let p = Process(); p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
        try p.run(); p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw Fail(L("The new version didn't pass the check (%@).", (tool as NSString).lastPathComponent)) }
    }
}

/// The real work behind the one Update button: each part is the code the two old buttons had, moved here as it was.
extension Updater: UpdateHost {
    var runningVersion: String { Self.appVersion }

    func show(step: String?, text: String, busy b: Bool, failed f: Bool) {
        DispatchQueue.main.async { self.stepLine = step; self.failed = f }      // before the text: the views show both
        set(text, busy: b)
    }

    // MARK: the Mac app (Revive Display itself)

    /// Download, check, install. Nothing is quit here: the app opens again in reopenApp.
    func installApp(version: String) async -> UpdateStepResult {
        guard let it = await MainActor.run(body: { self.reviveDisplayUpdate }) else { return .failed(L("No update has been published yet.")) }
        do {
            let zip = try await download(it, what: "Revive Display \(it.version)")
            set(L("Installing…"), busy: true)
            let dir = zip.deletingLastPathComponent().appendingPathComponent("new-app")
            try? FileManager.default.removeItem(at: dir)
            try run("/usr/bin/ditto", ["-x", "-k", zip.path, dir.path])
            let app = dir.appendingPathComponent("Revive Display.app")
            try run("/usr/bin/codesign", ["--verify", "--deep", "--strict",
                                          "-R=identifier \"com.revivedisplay.app\" and anchor apple generic and certificate leaf[subject.OU] = \"5J73UL97J2\"", app.path])
            let here = Bundle.main.bundleURL
            // The installer puts the app in Applications as root, so it can't replace itself as the user: every
            // update failed with "You don't have permission" (2026-12-21, the Air). Then macOS asks for the
            // Mac's password (or Touch ID) once and the copy is made with administrator rights.
            if FileManager.default.isWritableFile(atPath: here.deletingLastPathComponent().path),
               FileManager.default.isWritableFile(atPath: here.path) {
                _ = try FileManager.default.replaceItemAt(here, withItemAt: app)
            } else {
                set(L("Installing… (your Mac asks for your password)"), busy: true)
                let q = { (u: URL) in "'" + u.path.replacingOccurrences(of: "'", with: "'\\''") + "'" }
                let cmd = "/bin/rm -rf \(q(here)) && /usr/bin/ditto \(q(app)) \(q(here))"
                let ok = await runAsAdmin(cmd)
                guard ok else { throw Fail(L("The update needs your Mac's password to replace the app.")) }
            }
            return .ok
        } catch {
            log("updates: Revive Display update failed: \(error)")
            return .failed((error as? Fail)?.text ?? error.localizedDescription)
        }
    }

    /// The new app is in place: "Installed … Reopening…", then this one quits and the new one opens.
    func reopenApp(version: String) async -> UpdateStepResult {
        do {
            let here = Bundle.main.bundleURL
            log("updates: Revive Display \(version) installed, reopening")
            UserDefaults.standard.set(version, forKey: "JustUpdatedTo")
            set(L("Installed %@. Reopening…", version), busy: true)      // busy: no second click while it quits
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", "sleep 2; open -n \"$0\"" + reopenArgs, here.path]
            try p.run()
            // With its menu open the app didn't quit (that waited for the menu to close), the button went on working, and
            // every click opened one more copy: 16 of them (Mike, 2026-12-22, 0.62 to 0.63 without a password)
            // … and "Installed" stays to be read for a moment: without a password all of it took a second, and the box
            // showed "0.63 is available" again as if nothing had happened
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            await MainActor.run {
                menuBar.closeMenu()
                RunLoop.main.perform(inModes: [.common, .eventTracking, .modalPanel]) { NSApp.terminate(nil) }
            }
            return .ok
        } catch {
            log("updates: Revive Display reopen failed: \(error)")
            return .failed((error as? Fail)?.text ?? error.localizedDescription)
        }
    }

    func checkForUpdates() async -> UpdateStepResult {
        do { try await loadManifest(); return .ok } catch {
            log("updates: \(error)")
            return .failed((error as? Fail)?.text ?? error.localizedDescription)
        }
    }

    // MARK: the iMac's Revive Display

    /// The iMac that is connected and answering (its version is known from its welcome).
    func connectedIMac() async -> IMacInfo? {
        await MainActor.run { menuBar.updateTarget.map { IMacInfo(name: $0.name, version: $0.version) } }
    }
    func imacOffer(for imac: IMacInfo) async -> String? {
        await MainActor.run { self.reviveOSUpdate(imacVersion: imac.version)?.version }
    }

    /// Downloads the new system, sends it to the iMac on its own connection (the controls keep working), the iMac
    /// checks the signature and checksum and installs it in place (settings kept, rollback possible), then asks to
    /// restart it.
    func updateIMac(name: String, version: String) async -> IMacStepResult {
        guard let it = await MainActor.run(body: { self.reviveOS }), it.version == version,
              let endpoint = menuBar.updateEndpoint else {
            return .failed(L("Not connected to %@ yet", name))
        }
        do {
            let img = try await fetch(it, what: "Revive Display \(it.version)")
            try await IMacUpdate(endpoint: endpoint, name: name, image: img, size: it.size, manifest: manifest, signature: signature) {
                self.set($0, busy: true)
            }.run()
            try? FileManager.default.removeItem(at: img)       // 3.7 GB: it stayed in the Mac's caches after every update
            log("updates: \(name) has Revive Display \(it.version), restart needed")
            DispatchQueue.main.async { self.waitsForRestart = it.version; self.restartSentAt = nil; self.onIMacUpdated?(it.version) }     // not offered again before its restart
            return .updated(it.version)
        } catch {
            log("updates: \(name) update failed: \(error)")
            if let f = error as? Fail, f.text.hasPrefix("not newer than ") {      // it has this version already
                DispatchQueue.main.async { self.onIMacUpdated?(it.version) }
                return .alreadyCurrent
            }
            if let f = error as? Fail, f.text.hasPrefix("not enough space") {
                // systems up to 0.67 keep a copy that leaves no room for a second update; it goes with a new install
                return .failed(L("There isn't enough space on %@ for this update. Start macOS on it, open the newest \"Install Revive Display OS\" from revivedisplay.com, remove Revive Display there and install it again. After that, updates work every time.", name))
            }
            return .failed(L("Couldn't update %@. %@", name, (error as? Fail)?.text ?? error.localizedDescription))
        }
    }

    func imacFinished(name: String, version: String) {
        DispatchQueue.main.async {
            let a = NSAlert()
            a.messageText = L("%@ is updated to Revive Display %@", name, version)
            a.informativeText = L("Restart %@ now to use it? Your settings are kept.", name)
            a.addButton(withTitle: L("Restart Now")); a.addButton(withTitle: L("Later"))
            NSApp.activate(ignoringOtherApps: true)
            guard a.runModal() == .alertFirstButtonReturn, let endpoint = menuBar.updateEndpoint else { return }
            IMacUpdate.restart(endpoint: endpoint, name: name)
        }
    }
}

/// The note between step 1 and step 2 (UpdatesFlow.swift), in this app's own settings.
final class DefaultsUpdateStore: UpdateStore {
    private let key = "PendingIMacUpdate"
    func loadPending() -> PendingIMacUpdate? { (UserDefaults.standard.dictionary(forKey: key)).flatMap(PendingIMacUpdate.init(dictionary:)) }
    func savePending(_ p: PendingIMacUpdate) { UserDefaults.standard.set(p.dictionary, forKey: key); UserDefaults.standard.synchronize() }
    func clearPending() { UserDefaults.standard.removeObject(forKey: key); UserDefaults.standard.synchronize() }
}

/// One update conversation with the iMac's control port (revive-control "update"): password, manifest, the image bytes.
final class IMacUpdate {
    let c: NWConnection; let name: String; let image: URL; let size: Int; let manifest: Data; let signature: Data
    let progress: (String) -> Void
    private var buffer = Data()
    init(endpoint: NWEndpoint, name: String, image: URL, size: Int, manifest: Data, signature: Data, progress: @escaping (String) -> Void) {
        // with keepalive: an iMac that loses power or its link mid-update ends the wait within half a minute (without it
        // the app stayed on "installing…" for good and no other update could start)
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true; tcp.keepaliveIdle = 10; tcp.keepaliveInterval = 5; tcp.keepaliveCount = 4
        c = NWConnection(to: endpoint, using: SecureLinks.shared.parameters(forEndpoint: endpoint, name: name, tcp: tcp)); self.name = name; self.image = image; self.size = size     // encrypted when the control connection is (docs/plan-encryption.md)
        self.manifest = manifest; self.signature = signature; self.progress = progress
    }

    func run() async throws {
        defer { c.cancel() }
        c.start(queue: DispatchQueue(label: "revive.display.update"))
        progress(L("Connecting to %@…", name))
        // the welcome: password first if the iMac has one (the Keychain's), until "settings"/"brightness" arrives
        var line = try await readLine()
        while !line.hasPrefix("brightness ") {
            if line.hasPrefix("auth "), line != "auth ok", line != "auth failed" {
                guard let pw = ReviveKeychain.get(name) else { throw Updater.Fail(L("%@'s password isn't known on this Mac.", name)) }
                try await send("auth \(reviveAuthAnswer(password: pw, challenge: String(line.dropFirst(5))))\n")
            } else if line == "auth failed" { throw Updater.Fail(L("Wrong password for %@", name)) }
            line = try await readLine()
        }
        try await send("update \(manifest.map { String(format: "%02x", $0) }.joined()) \(signature.map { String(format: "%02x", $0) }.joined())\n")
        repeat { line = try await readLine() } while !line.hasPrefix("update ")
        guard line == "update ready \(size)" else { throw Updater.Fail(String(line.dropFirst("update refused ".count))) }
        let h = try FileHandle(forReadingFrom: image); defer { try? h.close() }
        var sent = 0, lastPct = -1
        while sent < size, let chunk = try h.read(upToCount: 4 << 20), !chunk.isEmpty {
            try await send(chunk)
            sent += chunk.count
            let p = sent * 100 / size
            if p != lastPct { lastPct = p; progress(L("Sending to %@… %@", name, "\(p) %")) }
        }
        progress(L("%@ is checking and installing the update…", name))
        // An iMac from 0.72.3b on says how far it is ("updating <percent> <step>"): a filling bar. Older ones (0.72 and
        // before) say nothing until the end: for them the time so far is shown and counts up, so it never looks stalled
        // (Mike, 2026-12-23: 6 minutes on a USB stick with nothing moving).
        final class Told: @unchecked Sendable { var percent = false }
        let told = Told(), began = Date(), name = self.name, progress = self.progress
        let clock = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if Task.isCancelled || told.percent { continue }
                let t = Int(Date().timeIntervalSince(began))
                // A bar that fills, from the time alone: fast at first, slower and slower, never full before the iMac says
                // it is done (half after 3 minutes, three quarters after 6, 93 % after 12). An estimate, and it says so.
                let pct = Int(95 * (1 - exp(-Double(t) / 260)))
                progress(L("%@ is installing the update: about %@. This can take 15 minutes. So far: %@", name, "\(pct) %", String(format: "%d:%02d", t / 60, t % 60)))
            }
        }
        defer { clock.cancel() }
        repeat {
            line = try await readLine()
            let p = line.split(separator: " ")
            if p.count >= 2, p[0] == "updating", let pct = Int(p[1]) {
                told.percent = true
                progress(L("%@ is installing the update… %@", name, "\(pct) %"))
            }
        } while !line.hasPrefix("update ")
        guard line.hasPrefix("update done") else { throw Updater.Fail(String(line.dropFirst("update failed ".count))) }
    }

    static func restart(endpoint: NWEndpoint, name: String) {
        let u = IMacUpdate(endpoint: endpoint, name: name, image: URL(fileURLWithPath: "/"), size: 0, manifest: Data(), signature: Data()) { _ in }
        Task {
            defer { u.c.cancel() }
            u.c.start(queue: DispatchQueue(label: "revive.display.restart"))
            var line = try await u.readLine()
            while !line.hasPrefix("brightness ") {
                if line.hasPrefix("auth "), line != "auth ok", line != "auth failed", let pw = ReviveKeychain.get(name) {
                    try await u.send("auth \(reviveAuthAnswer(password: pw, challenge: String(line.dropFirst(5))))\n")
                }
                line = try await u.readLine()
            }
            disks.closeBeforeIMacGoesAway()        // never restart the iMac with its drives still open here
            try await u.send("restart\n")
            log("updates: \(name) restarting")
            Updater.shared.noteRestartSent()
            _ = try? await u.readLine()
        }
    }

    private func send(_ s: String) async throws { try await send(Data(s.utf8)) }
    private func send(_ d: Data) async throws {
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            c.send(content: d, completion: .contentProcessed { e in if let e { k.resume(throwing: e) } else { k.resume() } })
        }
    }
    private func readLine() async throws -> String {
        while true {
            if let nl = buffer.firstIndex(of: 0x0A) {
                let l = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex...nl)
                return l
            }
            let d: Data = try await withCheckedThrowingContinuation { k in
                c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, done, e in
                    if let e { k.resume(throwing: e) }
                    else if let data, !data.isEmpty { k.resume(returning: data) }
                    else if done { k.resume(throwing: Updater.Fail(L("%@ closed the connection.", self.name))) }
                    else { k.resume(returning: Data()) }
                }
            }
            buffer.append(d)
        }
    }
}

/// Runs a shell command as root: macOS asks for the Mac's password (or Touch ID). false = refused or failed.
/// The menu is closed first: an open menu holds the keyboard, and nothing could be typed into macOS's password window
/// (Mike, 2026-12-22, 0.58). In a process of its own: the app, its picture and its key hook go on meanwhile.
func runAsAdmin(_ cmd: String) async -> Bool {
    await MainActor.run { menuBar.closeMenu(); NSApp.activate(ignoringOtherApps: true) }
    try? await Task.sleep(nanoseconds: 400_000_000)
    return await withCheckedContinuation { k in
        DispatchQueue.global().async {
            let p = Process(), err = Pipe()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", "do shell script \"\(cmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\" with administrator privileges"]
            p.standardOutput = FileHandle.nullDevice; p.standardError = err
            guard (try? p.run()) != nil else { k.resume(returning: false); return }
            let said = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            if p.terminationStatus != 0 { log("admin: \(said.trimmingCharacters(in: .whitespacesAndNewlines))") }
            k.resume(returning: p.terminationStatus == 0)
        }
    }
}
