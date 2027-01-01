import Foundation
import ReviveStream

/// Versions up to 0.59 had another ID, so to macOS this app is a new one. At its first
/// start it takes that version's settings over and removes everything it left in this user's account
/// (docs/rename-migration.md). The installer does the same for what belongs to the whole Mac. Nothing found: nothing done.
/// The saved iMac password can't be taken over without a Keychain question from macOS: it is asked for once again.
enum OldName {
    /// The ID of the version before, read from what it left here (its settings file or helper), or from that app itself.
    /// It isn't written in this app (Mike, 2026-12-22). nil: there never was one.
    private static let app: String? = {
        if let id = Bundle(path: Handover.aside)?.bundleIdentifier { return id }
        let lib = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library")
        for (folder, end) in [("Preferences", ".wolfdisplay.plist"), ("LaunchAgents", ".wolfdisplay.hotkey.plist"), ("LaunchAgents", ".wolfdisplay.login.plist")] {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: lib.appendingPathComponent(folder).path)) ?? []
            if let n = names.first(where: { $0.hasSuffix(end) }) { return n.dropLast(end.count) + ".wolfdisplay" }
        }
        return nil
    }()
    private static var ids: [String] {
        guard let app else { return [] }
        let base = app.replacingOccurrences(of: ".wolfdisplay", with: "")
        return [app, base + ".wolfos.camera", base + ".wolfos.camera.extension"]
    }
    /// Not taken over: Open at Login (belongs to the old ID: on again as at a first start), the permissions (given again in
    /// the setup window), and a test server.
    private static let skip: Set = ["OpenAtLoginDefaultApplied", "SetupDone", "UpdateBaseURL", "UpdateTestInstall", "LastUpdateCheck"]

    /// At the start, before anything reads the settings. While the version before still runs (Handover) nothing is removed.
    static func takeSettings() {
        guard let app else { return }
        let old = CFPreferencesCopyMultiple(nil, app as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String: Any] ?? [:]
        guard !old.isEmpty else { return }
        for (k, v) in old where !skip.contains(k) && !k.hasPrefix("NS") && UserDefaults.standard.object(forKey: k) == nil {
            UserDefaults.standard.set(v, forKey: k)
        }
        // it was switched off there: stays off (known only after an update from the menu, macOS tells no other app)
        if old["OpenAtLoginWasOff"] as? Bool == true { UserDefaults.standard.set(true, forKey: "OpenAtLoginDefaultApplied") }
        UserDefaults.standard.removeObject(forKey: "OpenAtLoginWasOff")
        log("settings taken over from the version before")
    }

    /// Everything the version before left in this user's account. Cheap when there is nothing.
    static func clean() {
        guard let app else { return }
        let fm = FileManager.default, home = fm.homeDirectoryForCurrentUser.path
        let there = fm.fileExists(atPath: Handover.aside) || fm.fileExists(atPath: "\(home)/Library/Preferences/\(app).plist")
        // the privacy entries first: macOS only finds them while an app with that ID is still there
        if there { for id in ids { _ = run("/usr/bin/tccutil", ["reset", "All", id]) } }
        if fm.fileExists(atPath: Handover.aside) {
            do { try fm.removeItem(atPath: Handover.aside) } catch { log("the version before couldn't be removed: \(error.localizedDescription)") }
        }
        if there { _ = run("/usr/bin/defaults", ["delete", app]) }
        for label in ["\(app).hotkey", "\(app).login"] {
            let plist = "\(home)/Library/LaunchAgents/\(label).plist"
            guard fm.fileExists(atPath: plist) else { continue }
            _ = run("/bin/launchctl", ["bootout", "gui/\(getuid())/\(label)"])
            try? fm.removeItem(atPath: plist)
        }
        var left = ["Library/Preferences/\(app).plist"]
        for id in ids {
            left += ["Library/Caches/\(id)", "Library/HTTPStorages/\(id)", "Library/HTTPStorages/\(id).binarycookies",
                     "Library/Saved Application State/\(id).savedState", "Library/Application Support/\(id)", "Library/WebKit/\(id)"]
        }
        for p in left where fm.fileExists(atPath: "\(home)/\(p)") { try? fm.removeItem(atPath: "\(home)/\(p)") }
        guard there else { return }
        DispatchQueue.global(qos: .utility).async {
            // each call removes one saved iMac password; a limit, so it can never go round for ever
            for service in ["Wolf Display", "Revive Display type-ahead"] {
                for _ in 0..<50 where run("/usr/bin/security", ["delete-generic-password", "-s", service]) != 0 { break }
            }
            removeCamera()
        }
    }

    /// The camera app under the old name (never in the public installer): only it may remove its own extension.
    private static func removeCamera() {
        let path = "/Applications/Revive Display Camera.app"
        guard let b = Bundle(path: path), b.bundleIdentifier?.hasSuffix(".wolfos.camera") == true, let exe = b.executablePath else { return }
        if run(exe, ["--remove"], timeout: 130) == 0 { try? FileManager.default.removeItem(atPath: path) }
        log("the camera app of the version before: \(FileManager.default.fileExists(atPath: path) ? "still there" : "removed")")
    }

    private static func run(_ tool: String, _ args: [String], timeout: TimeInterval = 20) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return -1 }
        let until = Date().addingTimeInterval(timeout)
        while p.isRunning && Date() < until { usleep(20_000) }
        if p.isRunning { p.terminate(); return -2 }
        return p.terminationStatus
    }
}
