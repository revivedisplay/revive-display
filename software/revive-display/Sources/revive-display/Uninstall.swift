import AppKit
import ReviveStream

/// "Uninstall Revive Display…": takes Revive Display off this Mac and leaves nothing of it behind. Removes only what
/// Revive Display itself put there:
///   - the app, Revive Display Camera (its camera extension removed first), the sound driver (ReviveAudio.driver);
///   - Open at Login and the ⌘⌥F1 helper (login items / LaunchAgents);
///   - its settings, the saved iMac passwords (Keychain), its caches, saved state and log;
///   - its privacy permissions (Screen Recording, Accessibility…), reset with tccutil;
///   - the iMac's drives are ejected and clamshell mode is switched off first.
/// One administrator password (for the sound driver and the apps in /Applications). Nothing else is touched.
enum Uninstaller {
    static let bundleIDs = ["com.revivedisplay.app", "com.revivedisplay.app.camera", "com.revivedisplay.camera", "com.revivedisplay.camera.extension"]
        + (Handover.isBridge ? [Handover.oldID] : [])

    static func run() {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = L("Uninstall Revive Display?")
        a.informativeText = L("Revive Display, its sound driver, its camera, its login items, its settings, the saved iMac passwords and its log are removed from this Mac. Nothing else is touched.\n\nYou'll be asked for an administrator password.")
        a.addButton(withTitle: L("Uninstall")); a.addButton(withTitle: L("Cancel"))
        guard a.runModal() == .alertFirstButtonReturn else { return }
        if previewMode { previewNote("Revive Display would now be removed from this Mac, with everything it added."); return }
        log("uninstall: starting")
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path

        // 1. the camera extension (only its own app may remove it), before that app is deleted: ours, and the one of the
        //    separate camera app used for testing until 0.65
        CameraExtension.shared.remove()
        let camera = "/Applications/Revive Display Camera.app"
        if fm.fileExists(atPath: camera) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: camera + "/Contents/MacOS/" + ((Bundle(path: camera)?.object(forInfoDictionaryKey: "CFBundleExecutable") as? String) ?? "ReviveCamera"))
            p.arguments = ["--remove"]
            try? p.run()
            let until = Date().addingTimeInterval(60)
            while p.isRunning && Date() < until { RunLoop.current.run(until: Date().addingTimeInterval(0.2)) }
            if p.isRunning { p.terminate() }
            log("uninstall: camera extension removed")
        }

        // 2. this user's part, no password needed
        disks.ejectAll()
        menuBar.restoreClamshell()
        try? LoginItem.set(false)
        let uid = getuid()
        for label in [HotkeyHelper.label, "com.revivedisplay.app.login"] + (Handover.isBridge ? ["\(Handover.oldID).hotkey", "\(Handover.oldID).login"] : []) {
            _ = shell("/bin/launchctl", ["bootout", "gui/\(uid)/\(label)"])
            try? fm.removeItem(atPath: "\(home)/Library/LaunchAgents/\(label).plist")
        }
        // The key hook goes BEFORE the permissions are reset. Taking Accessibility away from an app whose key hook is
        // still on makes macOS hold every key press and click for it: the whole Mac froze on the last dialog and had
        // to be switched off by force (Mike's MacBook, 2026-12-23). The ⌘⌥F1 helper's hook ended with the bootout above.
        releaseKeyHook()
        if let t = brightnessTapPort { CFMachPortInvalidate(t) }      // gone for good, not only switched off
        for item in ReviveKeychain.all() { ReviveKeychain.delete(item.account) }
        for id in bundleIDs { _ = shell("/usr/bin/tccutil", ["reset", "All", id]) }
        for id in bundleIDs {
            for p in ["Library/Caches/\(id)", "Library/HTTPStorages/\(id)", "Library/HTTPStorages/\(id).binarycookies",
                      "Library/Saved Application State/\(id).savedState", "Library/Application Support/\(id)",
                      "Library/WebKit/\(id)", "Library/Containers/\(id)"] {
                try? fm.removeItem(atPath: "\(home)/\(p)")
            }
        }
        let myID = Bundle.main.bundleIdentifier ?? "com.revivedisplay.app"
        UserDefaults.standard.removePersistentDomain(forName: myID)

        // 3. the apps and the sound driver (administrator password)
        let me = Bundle.main.bundlePath
        let apps = ["/Applications/Revive Display.app", camera, me].filter { $0.hasSuffix(".app") && fm.fileExists(atPath: $0) }
        let rm = (apps + ["/Library/Audio/Plug-Ins/HAL/ReviveAudio.driver"] + (Handover.isBridge ? ["/Library/Audio/Plug-Ins/HAL/WolfOSAudio.driver"] : [])).map { "'\($0.replacingOccurrences(of: "'", with: "'\\''"))'" }.joined(separator: " ")
        let cmd = "/bin/rm -rf \(rm); /usr/bin/killall -9 coreaudiod 2>/dev/null; exit 0"
        var err: NSDictionary?
        NSAppleScript(source: "do shell script \"\(cmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\" with prompt \"Revive Display wants to remove its sound driver and apps.\" with administrator privileges")?
            .executeAndReturnError(&err)
        if let err, (err[NSAppleScript.errorNumber] as? Int) != -128 {
            log("uninstall: \(err[NSAppleScript.errorMessage] ?? err)")
        }
        let cancelled = (err?[NSAppleScript.errorNumber] as? Int) == -128

        // 4. after this app has quit: its settings file and its log (the app could still write them while running)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 2; /usr/bin/defaults delete \(myID) 2>/dev/null; rm -f \"$HOME/Library/Preferences/\(myID).plist\" \"$HOME/Library/Logs/Revive Display.log\""]
        try? p.run()

        let done = NSAlert()
        done.messageText = cancelled ? L("Revive Display is partly removed") : L("Revive Display is removed from this Mac")
        done.informativeText = cancelled
            ? L("The sound driver and the apps are still there: open Uninstall Revive Display… again and type the administrator password.")
            : L("Everything it added is cleaned up.")
        done.runModal()
        releaseKeyHook()
        exit(0)
    }

    private static func shell(_ path: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }
}
