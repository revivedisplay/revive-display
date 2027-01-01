import AppKit
import ReviveStream
import SystemExtensions

/// The iMac's camera as a camera on this Mac ("Shop 2 Camera" in FaceTime, Zoom, Photo Booth …): a camera extension inside
/// this app (Contents/Library/SystemExtensions, built by ../revive-camera). macOS wants the user's OK for it once, so it is
/// asked for the first time an iMac shows this Mac's picture. After that the extension runs by itself and shows the camera
/// only while the iMac's display is connected.
final class CameraExtension: NSObject, OSSystemExtensionRequestDelegate {
    static let shared = CameraExtension()
    static let id = "com.revivedisplay.app.camera"
    enum State { case unknown, needsOK, needsRestart, on, failed }
    private(set) var state = State.unknown { didSet { showState() } }
    /// Sound & Camera ▸ Allow the iMac's Camera…: only there while macOS waits for the OK
    var menuItem: NSMenuItem? { didSet { showState() } }
    /// Sound & Camera ▸ "Restart this Mac to finish the camera update": only there while the camera waits for that restart
    var restartItem: NSMenuItem? { didSet { showState() } }
    private func showState() {
        menuItem?.isHidden = state != .needsOK
        restartItem?.isHidden = state != .needsRestart
    }
    /// An update of the app brought a new camera part and replaced the old one (actionForReplacingExtension).
    private var replaced = false
    private var asked = false
    private var finished: ((Bool) -> Void)?

    private static var isInside: Bool {
        FileManager.default.fileExists(atPath: Bundle.main.bundlePath + "/Contents/Library/SystemExtensions/\(id).systemextension")
    }

    /// Once per start of the app. The same version again changes nothing; after an update the new camera replaces the old one.
    func switchOn() {
        guard !asked, Self.isInside else { return }
        guard Bundle.main.bundlePath.hasPrefix("/Applications/") else { log("camera: only from Applications"); return }
        asked = true
        submit(.activationRequest(forExtensionWithIdentifier: Self.id, queue: .main))
    }

    /// Uninstalling: takes the camera off this Mac (macOS asks for the password). Waits up to `seconds`.
    func remove(wait seconds: TimeInterval = 90) {
        guard Self.isInside else { return }
        var done = false
        finished = { ok in done = true; log("camera: \(ok ? "removed" : "not removed")") }
        submit(.deactivationRequest(forExtensionWithIdentifier: Self.id, queue: .main))
        let until = Date().addingTimeInterval(seconds)
        while !done && Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.2)) }
        finished = nil
    }

    /// `Revive Display --remove-camera`: only that, for the uninstaller in the disk image
    static func removeAndExit() -> Never { shared.remove(); exit(0) }

    @objc func openSettings() {
        let v = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        let pane = v >= 15 ? "com.apple.ExtensionsPreferences?extensionPointIdentifier=com.apple.system_extension.cmio.extension-point-identifier"
                           : "com.apple.preference.security?Security"
        if let u = URL(string: "x-apple.systempreferences:\(pane)") { NSWorkspace.shared.open(u) }
    }

    private func submit(_ r: OSSystemExtensionRequest) {
        r.delegate = self
        OSSystemExtensionManager.shared.submitRequest(r)
    }

    func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        // the same version is left running: replacing it would cut the camera off in the middle of a call
        if existing.bundleVersion == ext.bundleVersion && existing.isEnabled { return .cancel }
        replaced = true
        return .replace
    }

    /// macOS says "done" for a replaced camera part and then does not start the new one until the Mac restarts: the old one
    /// "waits to uninstall on reboot" and the iMac's camera is gone from every app (MacBook Air, macOS 15.8, 2026-12-25,
    /// app 0.65.1b -> 0.66; the app said "camera: on" all the while). macOS's own list says so: asked 3 s after "done".
    private func checkWaitsForRestart() {
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            let p = Process(); let out = Pipe()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/systemextensionsctl"); p.arguments = ["list"]
            p.standardOutput = out; p.standardError = Pipe()
            guard (try? p.run()) != nil else { return }
            let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            p.waitUntilExit()
            let waits = text.split(separator: "\n").contains { $0.contains(Self.id) && $0.contains("waiting to uninstall on reboot") }
            guard waits else { return }
            DispatchQueue.main.async {
                self.state = .needsRestart
                log("camera: the new camera part starts after a restart of this Mac (the one before waits to be removed)")
            }
        }
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        log("camera: waits for the OK in System Settings")
        state = .needsOK
    }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        if let f = finished { f(true); return }
        state = result == .completed ? .on : .needsRestart
        log("camera: \(result == .completed ? "on" : "on after a restart of this Mac")")
        if result == .completed, replaced { checkWaitsForRestart() }
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        if let f = finished { f(false); return }
        if (error as? OSSystemExtensionError)?.code == .requestCanceled { state = .on; log("camera: on"); return }   // same version, see above
        state = .failed
        log("camera: \(error.localizedDescription)")
    }
}
