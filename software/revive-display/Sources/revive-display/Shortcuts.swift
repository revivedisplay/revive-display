import CoreGraphics

// In its own file (not main.swift): set up on first use, so the menu can list it before main.swift gets here.
/// The app's own keyboard shortcuts, defined in one place (matched in the event tap below, listed in the menu).
struct ReviveShortcut {
    let keys: String        // as shown in the menu
    let what: String
    /// ⌘F1: mirror onto the connected iMac (else macOS's own mirroring); all others: open the app and connect
    var mirror = false
    /// ⌘⌥F2: connect if needed, and the iMac is the second display: nothing mirrored, the Mac's own screen is the main one
    var second = false
    let matches: (_ keyCode: Int64?, _ mediaKey: Int?, _ flags: CGEventFlags) -> Bool
}
let reviveShortcuts: [ReviveShortcut] = {
    let cmdOpt: (CGEventFlags) -> Bool = { $0.contains(.maskCommand) && $0.contains(.maskAlternate) && !$0.contains(.maskControl) && !$0.contains(.maskShift) }
    let cmdOnly: (CGEventFlags) -> Bool = { $0.contains(.maskCommand) && !$0.contains(.maskAlternate) && !$0.contains(.maskControl) && !$0.contains(.maskShift) }
    // ⌘⌥F1 opens the app and connects; ⌘F1 mirrors, as macOS's own ⌘F1 does for any display (Mike, 2026-12-18)
    return [
        ReviveShortcut(keys: "⌘⌥F1", what: L("Open Revive Display and connect to the iMac"),
                     matches: { code, _, f in code == 122 && cmdOpt(f) && !f.contains(.maskSecondaryFn) }),
        ReviveShortcut(keys: "fn ⌘⌥F1", what: L("The same, on Touch Bar Macs"),
                     matches: { code, _, f in code == 122 && cmdOpt(f) && f.contains(.maskSecondaryFn) }),
        ReviveShortcut(keys: "⌘⌥ brightness down", what: L("The same, with media keys"),
                     matches: { _, media, f in media == 3 && cmdOpt(f) }),
        ReviveShortcut(keys: "⌘⌥F2", what: L("Connect and use the iMac as a second display"), second: true,
                     matches: { code, _, f in code == 120 && cmdOpt(f) }),
        ReviveShortcut(keys: "⌘⌥ brightness up", what: L("The same, with media keys"), second: true,
                     matches: { _, media, f in media == 2 && cmdOpt(f) }),
        ReviveShortcut(keys: "⌘F1", what: L("Mirror onto the iMac (again: back)"), mirror: true,
                     matches: { code, _, f in code == 122 && cmdOnly(f) }),
        ReviveShortcut(keys: "⌘ brightness down", what: L("The same, with media keys"), mirror: true,
                     matches: { _, media, f in media == 3 && cmdOnly(f) }),
        // listed for reference only (handled in the key watch in main.swift): never match here
        ReviveShortcut(keys: "⌃⌥⌘ +  /  ⌃⌥⌘ −", what: L("Sound Delay 10 ms later / earlier"),
                     matches: { _, _, _ in false }),
    ]
}()
