// "Send Logs To Dev…": collects this Mac's Revive Display log and the iMac's diagnostics (revive-control "diag"),
// zips them and, after the user's click on Send, uploads the zip to revivedisplay.com/api/send-logs, which emails it
// to the developer. No mail program is opened.
import AppKit
import Foundation
import ReviveStream

enum SendLogs {
    static let address = "info@revivedisplay.com"

    /// - imacDiagnostics: the iMac's report (nil when not connected or it didn't answer).
    static func compose(imacName: String, imacVersion: String?, imacDiagnostics: String?) {
        let fm = FileManager.default
        let stamp: String = {
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH.mm"; return f.string(from: Date())
        }()
        let folder = fm.temporaryDirectory.appendingPathComponent("Revive Display logs \(stamp)", isDirectory: true)
        try? fm.removeItem(at: folder)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)

        let info = summary(imacName: imacName, imacVersion: imacVersion, haveIMac: imacDiagnostics != nil)
        try? info.write(to: folder.appendingPathComponent("about.txt"), atomically: true, encoding: .utf8)
        // the Mac app's log: its last 2 MB is plenty
        let logURL = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/Revive Display.log")
        if let h = try? FileHandle(forReadingFrom: logURL) {
            let size = (try? h.seekToEnd()) ?? 0
            try? h.seek(toOffset: size > 2_000_000 ? size - 2_000_000 : 0)
            if let d = try? h.readToEnd() { try? d.write(to: folder.appendingPathComponent("mac-app.log")) }
            try? h.close()
        }
        if let diag = imacDiagnostics {
            try? diag.write(to: folder.appendingPathComponent("imac-diagnostics.txt"), atomically: true, encoding: .utf8)
        }
        let zip = fm.temporaryDirectory.appendingPathComponent("Revive Display logs \(stamp).zip")
        try? fm.removeItem(at: zip)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-c", "-k", "--norsrc", "--noextattr", "--keepParent", folder.path, zip.path]
        try? p.run(); p.waitUntilExit()

        // Straight to the developer: the app uploads the zip to revivedisplay.com, which emails it (Resend).
        // No mail program involved (Mike, 2026-12-15). The user sees what is sent and can add a note.
        guard let note = askNote(imacName: imacName) else { log("send logs: cancelled"); return }
        if previewMode {
            try? fm.removeItem(at: zip); try? fm.removeItem(at: folder)
            previewNote("The logs would now be sent to the developer. The app then says \"Logs sent. Thank you!\"")
            return
        }
        upload(zip: zip, title: "\(macModel()) · \(imacName)", note: note, about: info)
    }

    static let endpoint = URL(string: "https://revivedisplay.com/api/send-logs")!

    /// "Send logs to the developer?" with a note field (main thread). nil = Cancel.
    private static func askNote(imacName: String) -> String? {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.icon = NSImage(systemSymbolName: "paperplane", accessibilityDescription: nil)
        a.messageText = L("Send logs to the developer?")
        a.informativeText = L("This Mac's Revive Display log and %@'s report go to the developer, to find the problem. What happened? (optional)", imacName)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 320, height: 90))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let text = NSTextView(frame: scroll.bounds)
        text.isRichText = false
        text.font = .systemFont(ofSize: 13)
        text.autoresizingMask = [.width]
        scroll.documentView = text
        a.accessoryView = scroll
        a.addButton(withTitle: L("Send")); a.addButton(withTitle: L("Cancel"))
        a.window.initialFirstResponder = text
        return a.runModal() == .alertFirstButtonReturn ? text.string : nil
    }

    private static func upload(zip: URL, title: String, note: String, about: String) {
        guard let data = try? Data(contentsOf: zip) else {
            ReviveDialogs.info(L("Couldn't send the logs"), L("The logs couldn't be collected.")); return
        }
        // headers must be plain ASCII: everything else percent-encoded (the server decodes it)
        let ascii = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~ ")
        let enc = { (s: String) in s.addingPercentEncoding(withAllowedCharacters: ascii)?.replacingOccurrences(of: " ", with: "%20") ?? "" }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue("application/zip", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "X-Revive-Logs")
        req.setValue(enc(String(title.prefix(120))), forHTTPHeaderField: "X-Revive-Title")
        req.setValue(enc(String(note.prefix(2000))), forHTTPHeaderField: "X-Revive-Note")
        req.setValue(enc(String(about.prefix(1500))), forHTTPHeaderField: "X-Revive-About")
        log("send logs: uploading \(data.count / 1024) KB")
        URLSession.shared.uploadTask(with: req, from: data) { body, resp, error in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            DispatchQueue.main.async {
                if error == nil, code == 200 {
                    log("send logs: sent")
                    ReviveDialogs.info(L("Logs sent. Thank you!"), L("The developer will look into it."))
                    try? FileManager.default.removeItem(at: zip)
                } else {
                    let why = error?.localizedDescription ?? (code == 429 ? L("Too many sent in the last hour. Try again later.") : L("The server answered %@.", String(code)))
                    log("send logs: failed (\(why))")
                    // no mail program: the zip is shown, to send another way if they like
                    NSWorkspace.shared.activateFileViewerSelecting([zip])
                    ReviveDialogs.info(L("Couldn't send the logs"), why + "\n\n" + L("The file \"%@\" is selected in Finder.", zip.lastPathComponent))
                }
            }
        }.resume()
    }

    private static func summary(imacName: String, imacVersion: String?, haveIMac: Bool) -> String {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return """
        Revive Display app \(Updater.appVersion)
        Mac: \(macModel()), macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)
        iMac: \(imacName), Revive Display \(imacVersion ?? "unknown")\(haveIMac ? "" : " (not connected: no iMac report)")
        Language: \(Bundle.main.preferredLocalizations.first ?? "en")
        """
    }

    static func macModel() -> String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &buf, &size, nil, 0)
        return String(cString: buf)
    }
}
