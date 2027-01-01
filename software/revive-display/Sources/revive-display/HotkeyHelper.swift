import AppKit
import ReviveStream
import Foundation

/// ⌘⌥F1 must work even when Revive Display is closed (Mike: "it should open it"), while ⌘Q really quits the app.
/// So a tiny part of the same program runs in the background (a per-user LaunchAgent: the app's own executable with
/// --hotkey-helper): no window, no menu, no Dock icon, only an event tap for ⌘⌥F1 and ⌘⌥F2. If the app isn't running, it opens
/// it with --hotkey (connect and put everything on the iMac); if it is running, the app handles the key itself.
/// Same executable = same code signature, so it uses the app's Accessibility permission.
enum HotkeyHelper {
    static let label = "com.revivedisplay.app.hotkey"
    static var plist: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    /// Called by the app at every start: writes the LaunchAgent (pointing at this app) and loads it if needed.
    static func install() {
        guard let exe = Bundle.main.executablePath, Bundle.main.bundlePath.hasSuffix(".app") else { return }
        let want: [String: Any] = [
            "Label": label,
            "ProgramArguments": [exe, "--hotkey-helper"],
            "RunAtLoad": true,
            "KeepAlive": true,
            "ProcessType": "Interactive",
            // changes with every version: an update loads the new helper too (else the old one ran on until the next login,
            // and didn't know new shortcuts)
            "EnvironmentVariables": ["REVIVE_VERSION": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"],
        ]
        let fm = FileManager.default
        var changed = true
        if let d = try? Data(contentsOf: plist),
           let have = try? PropertyListSerialization.propertyList(from: d, format: nil) as? NSDictionary {
            changed = !have.isEqual(to: want)
        }
        if changed {
            try? fm.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard let data = try? PropertyListSerialization.data(fromPropertyList: want, format: .xml, options: 0),
                  (try? data.write(to: plist, options: .atomic)) != nil else { log("⌘⌥F1 helper: couldn't write \(plist.path)"); return }
        }
        let uid = getuid()
        let loaded = run("/bin/launchctl", ["print", "gui/\(uid)/\(label)"]) == 0
        if loaded && changed { _ = run("/bin/launchctl", ["bootout", "gui/\(uid)/\(label)"]) }
        if !loaded || changed {
            var r = run("/bin/launchctl", ["bootstrap", "gui/\(uid)", plist.path])
            for _ in 0..<8 where r != 0 {       // just unloaded: launchd needs a moment before it takes it again
                usleep(250_000)
                r = run("/bin/launchctl", ["bootstrap", "gui/\(uid)", plist.path])
            }
            log(r == 0 ? "⌘⌥F1 helper: running (opens Revive Display when it's closed)" : "⌘⌥F1 helper: couldn't start (\(r))")
        }
    }

    @discardableResult
    private static func run(_ tool: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    private static var appRunning: Bool {
        let me = ProcessInfo.processInfo.processIdentifier
        return NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "com.revivedisplay.app")
            .contains { $0.processIdentifier != me && !$0.isTerminated }
    }

    private static var lastOpen = Date.distantPast
    private static func openApp(second: Bool) {
        guard Date().timeIntervalSince(lastOpen) > 5 else { return }    // one press, one start
        lastOpen = Date()
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.arguments = [second ? "--hotkey-second" : "--hotkey"]
        cfg.activates = false
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: cfg) { _, _ in }
    }

    /// The background part: never returns.
    static func run() -> Never {
        let mask = CGEventMask(1 << 14) | CGEventMask(1 << 10)   // systemDefined (media keys) + keyDown
        let callback: CGEventTapCallBack = { _, type, event, _ in
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let t = HotkeyHelper.tap { CGEvent.tapEnable(tap: t, enable: true) }
                return Unmanaged.passUnretained(event)
            }
            var hit: ReviveShortcut?
            if type == .keyDown {
                let code = event.getIntegerValueField(.keyboardEventKeycode)
                hit = reviveShortcuts.first { !$0.mirror && $0.matches(code, nil, event.flags) }   // ⌘F1 stays macOS's
            } else if type.rawValue == 14, let ns = NSEvent(cgEvent: event), ns.subtype.rawValue == 8 {
                let key = (ns.data1 & 0xFFFF0000) >> 16
                let down = ((ns.data1 & 0xFF00) >> 8) == 0xA
                if down && (key == 2 || key == 3) { hit = reviveShortcuts.first { !$0.mirror && $0.matches(nil, key, event.flags) } }
            }
            guard let hit, !HotkeyHelper.appRunning else { return Unmanaged.passUnretained(event) }
            DispatchQueue.main.async { HotkeyHelper.openApp(second: hit.second) }
            return nil
        }
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: mask, callback: callback, userInfo: nil) else {
            // no Accessibility permission (yet): try again in a minute (launchd keeps us alive)
            sleep(60)
            exit(1)
        }
        tap = t
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, t, 0), .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        CFRunLoopRun()
        exit(0)
    }
    static var tap: CFMachPort?
}
