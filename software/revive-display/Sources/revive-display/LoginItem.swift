import Foundation
import ServiceManagement

/// "Open at Login" on every macOS the app runs on (12.3 and later).
/// macOS 13+: SMAppService (the Login Items list in System Settings).
/// macOS 12: a per-user LaunchAgent (~/Library/LaunchAgents/com.revivedisplay.app.login.plist) that opens the app with
/// --standby at login, so it starts in standby exactly like the macOS 13 login item (launchedAtLogin).
enum LoginItem {
    private static let label = "com.revivedisplay.app.login"
    private static var agent: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static var isOn: Bool {
        if #available(macOS 13.0, *) { return SMAppService.mainApp.status == .enabled }
        return FileManager.default.fileExists(atPath: agent.path)
    }

    static func set(_ on: Bool) throws {
        if #available(macOS 13.0, *) {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            return
        }
        if on {
            let plist: [String: Any] = [
                "Label": label,
                "ProgramArguments": ["/usr/bin/open", "-a", Bundle.main.bundlePath, "--args", "--standby"],
                "RunAtLoad": true,
            ]
            try FileManager.default.createDirectory(at: agent.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: agent, options: .atomic)
        } else if FileManager.default.fileExists(atPath: agent.path) {
            try FileManager.default.removeItem(at: agent)
        }
    }
}
