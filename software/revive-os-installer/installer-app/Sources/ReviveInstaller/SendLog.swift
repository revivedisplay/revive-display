// "Send the Log to the Developer…" on the page of an install that stopped: the installer's log, the list of this Mac's
// disks and a few lines about this Mac, zipped and uploaded to revivedisplay.com/api/send-logs, which emails the zip to the
// developer (the same way as "Send Logs To Dev…" in the Revive Display app). No mail program is opened. Nothing is sent
// before the user's click on Send. (A user's install stopped on Catalina and his log never arrived, 2027-01-01.)
// Only calls macOS 10.15.0 has: the installer runs on Catalina.
import AppKit

enum SendLog {
    static let endpoint = URL(string: "https://revivedisplay.com/api/send-logs")!

    /// "Send the log to the developer?" with a note field. nil = Cancel.
    static func askNote() -> String? {
        let a = NSAlert()
        a.messageText = L("Send the log to the developer?")
        a.informativeText = L("The installer's log and the list of this Mac's disks go to the developer, to find the problem. What happened? (optional)")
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

    /// The lines about this Mac and this install (also the email's text).
    static func about(reason: String, target: String?) -> String {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let lines = [
            "Revive Display installer \(appVersion())",
            "Mac: \(realModel), macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            "Onto: \(target == "internal" ? "this Mac's own disk" : target == nil ? "nothing chosen" : "an external drive")",
            "Stopped with: \(reason)",
            "Language: \(Bundle.main.preferredLocalizations.first ?? "en")",
        ]
        return lines.joined(separator: "\n")
    }

    /// The zip: about.txt, installer.log (its last 2 MB) and disks.txt. nil if it couldn't be made.
    static func makeZip(about: String) -> URL? {
        let fm = FileManager.default
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH.mm"
        let name = "Revive Display installer log \(f.string(from: Date()))"
        let folder = fm.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        try? fm.removeItem(at: folder)
        guard (try? fm.createDirectory(at: folder, withIntermediateDirectories: true)) != nil else { return nil }
        try? about.write(to: folder.appendingPathComponent("about.txt"), atomically: true, encoding: .utf8)
        if let h = FileHandle(forReadingAtPath: logPath) {
            let size = h.seekToEndOfFile()
            h.seek(toFileOffset: size > 2_000_000 ? size - 2_000_000 : 0)
            try? h.readDataToEndOfFile().write(to: folder.appendingPathComponent("installer.log"))
            h.closeFile()
        } else {
            try? "no log at \(logPath)\n".write(to: folder.appendingPathComponent("installer.log"), atomically: true, encoding: .utf8)
        }
        try? run("/usr/sbin/diskutil", ["list"]).1.write(to: folder.appendingPathComponent("disks.txt"), atomically: true, encoding: .utf8)
        let zip = fm.temporaryDirectory.appendingPathComponent(name + ".zip")
        try? fm.removeItem(at: zip)
        let code = run("/usr/bin/ditto", ["-c", "-k", "--norsrc", "--noextattr", "--keepParent", folder.path, zip.path]).0
        try? fm.removeItem(at: folder)
        return code == 0 && fm.fileExists(atPath: zip.path) ? zip : nil
    }

    /// Uploads the zip. `done` on the main thread: nil = sent, otherwise why not (in the user's language).
    static func upload(zip: URL, note: String, about: String, done: @escaping (String?) -> Void) {
        guard let data = try? Data(contentsOf: zip) else { done(L("The log couldn't be collected.")); return }
        // headers must be plain ASCII: everything else percent-encoded (the server decodes it)
        let ascii = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~ ")
        let enc = { (s: String) in s.addingPercentEncoding(withAllowedCharacters: ascii)?.replacingOccurrences(of: " ", with: "%20") ?? "" }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue("application/zip", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "X-Revive-Logs")
        req.setValue(enc("Installer \(appVersion()) · \(realModel)"), forHTTPHeaderField: "X-Revive-Title")
        req.setValue(enc(String(note.prefix(2000))), forHTTPHeaderField: "X-Revive-Note")
        req.setValue(enc(String(about.prefix(1500))), forHTTPHeaderField: "X-Revive-About")
        URLSession.shared.uploadTask(with: req, from: data) { _, resp, error in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            DispatchQueue.main.async {
                if error == nil, code == 200 { done(nil); return }
                done(error?.localizedDescription ?? (code == 429 ? L("Too many sent in the last hour. Try again later.")
                                                                 : L("The server answered %@.", String(code))))
            }
        }.resume()
    }
}
