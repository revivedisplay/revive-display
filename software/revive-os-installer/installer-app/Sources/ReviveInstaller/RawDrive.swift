// Raw drive access by the installer app itself, as the logged-in user, when macOS refuses it to the root script
// (install-reviveos: "askapp"). The script hands the device to the user (chown) and asks; the app opens it, writes the
// system image, compares what it wrote, and copies the start-up files. macOS counts this as the app's own access to a
// removable volume and can ask the user about it, which it can't for a root script in the background (2026-12-23:
// "Operation not permitted" on three sticks, macOS 12.7.2).
import CryptoKit
import Foundation

enum RawDrive {
    static let checked = 256 << 20          // the first 256 MB are read back and compared, as the script does

    /// "open /dev/rdisk3s2" or "authopen /dev/rdisk3s2". Only raw disk devices.
    static func parse(_ arg: String) -> (how: String, dev: String)? {
        let p = arg.split(separator: " ", maxSplits: 1).map(String.init)
        guard p.count == 2, p[0] == "open" || p[0] == "authopen",
              p[1].range(of: "^/dev/rdisk[0-9]+(s[0-9]+)?$", options: .regularExpression) != nil else { return nil }
        return (p[0], p[1])
    }

    static func reason() -> String { String(cString: strerror(errno)) }

    /// An open descriptor for the device, or -1 and why not.
    static func openFD(_ how: String, _ dev: String, write: Bool) -> (Int32, String) {
        if how == "open" {
            let fd = open(dev, write ? O_WRONLY : O_RDONLY)
            return fd >= 0 ? (fd, "") : (-1, reason())
        }
        return authopen(dev, flags: write ? O_WRONLY : O_RDONLY)
    }

    /// Apple's authopen opens the file (it asks for the password) and passes the open descriptor back over its
    /// standard output, which must be a socket (authopen -stdoutpipe).
    static func authopen(_ dev: String, flags: Int32, tool: String = "/usr/libexec/authopen") -> (Int32, String) {
        var sv: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sv) == 0 else { return (-1, reason()) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = ["-stdoutpipe", "-o", String(flags), dev]
        p.standardOutput = FileHandle(fileDescriptor: sv[1], closeOnDealloc: false)
        let err = Pipe()
        p.standardError = err
        guard (try? p.run()) != nil else { close(sv[0]); close(sv[1]); return (-1, "authopen didn't start") }
        close(sv[1])
        var fd: Int32 = -1
        var byte: UInt8 = 0
        var control = [UInt8](repeating: 0, count: 64)
        let got: Int = withUnsafeMutablePointer(to: &byte) { b in
            control.withUnsafeMutableBytes { c in
                var iov = iovec(iov_base: UnsafeMutableRawPointer(b), iov_len: 1)
                return withUnsafeMutablePointer(to: &iov) { i in
                    var msg = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: i, msg_iovlen: 1,
                                     msg_control: c.baseAddress, msg_controllen: socklen_t(c.count), msg_flags: 0)
                    var n: Int
                    repeat { n = recvmsg(sv[0], &msg, 0) } while n < 0 && errno == EINTR
                    return n >= 0 ? Int(msg.msg_controllen) : -1
                }
            }
        }
        // one control message: length (4 bytes), level, type, then the descriptor (the header is 12 bytes)
        if got >= 16 {
            control.withUnsafeBytes { c in
                let level = c.load(fromByteOffset: 4, as: Int32.self), type = c.load(fromByteOffset: 8, as: Int32.self)
                if level == SOL_SOCKET && type == SCM_RIGHTS { fd = c.load(fromByteOffset: 12, as: Int32.self) }
            }
        }
        close(sv[0])
        let said = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        p.waitUntilExit()
        if fd >= 0 { return (fd, "") }
        let line = said.split(separator: "\n").first.map(String.init) ?? "authopen gave no access (code \(p.terminationStatus))"
        return (-1, line)
    }

    /// May this app write to the device? Opens it and closes it again; writes nothing.
    static func check(_ arg: String) -> String {
        guard let (how, dev) = parse(arg) else { return "FAIL not a drive: \(arg)" }
        let (fd, why) = openFD(how, dev, write: true)
        guard fd >= 0 else { return "FAIL \(why)" }
        close(fd)
        return "OK"
    }

    /// Writes the image onto the device and compares the first 256 MB. progress: 40 to 85 while writing, 86 while checking.
    static func write(image: String, to arg: String, progress: @escaping (Double) -> Void) -> String {
        guard let (how, dev) = parse(arg) else { return "FAIL not a drive: \(arg)" }
        guard let input = FileHandle(forReadingAtPath: image),
              let size = (try? FileManager.default.attributesOfItem(atPath: image)[.size] as? NSNumber)?.int64Value, size > 0
        else { return "FAIL the system image is missing" }
        defer { try? input.close() }
        let (fd, why) = openFD(how, dev, write: true)
        guard fd >= 0 else { return "FAIL \(why)" }
        _ = fcntl(fd, F_NOCACHE, 1)
        var done: Int64 = 0
        var wanted = SHA256()
        var hashed = 0
        var lastShown = -1.0
        while true {
            var failed: String?
            var end = false
            autoreleasepool {
                var chunk = input.readData(ofLength: 4 << 20)
                if chunk.isEmpty { end = true; return }
                if hashed < checked { let n = min(chunk.count, checked - hashed); wanted.update(data: chunk.prefix(n)); hashed += n }
                if chunk.count % 512 != 0 { chunk.append(Data(count: 512 - chunk.count % 512)) }      // raw devices take whole sectors
                chunk.withUnsafeBytes { raw in
                    var off = 0
                    while off < raw.count {
                        let n = Darwin.write(fd, raw.baseAddress! + off, raw.count - off)
                        if n < 0 { if errno == EINTR { continue }; failed = reason(); return }
                        off += n
                    }
                }
                done += Int64(chunk.count)
            }
            if let failed { close(fd); return "FAIL writing stopped after \(done >> 20) MB: \(failed)" }
            if end { break }
            let pc = (40 + 45 * Double(min(done, size)) / Double(size)).rounded(.down)
            if pc != lastShown { lastShown = pc; progress(pc) }
        }
        _ = fsync(fd)
        close(fd)
        guard done >= size else { return "FAIL only \(done >> 20) of \(size >> 20) MB written" }
        progress(86)
        let (rfd, rwhy) = openFD(how, dev, write: false)
        guard rfd >= 0 else { return "FAIL can't read it back: \(rwhy)" }
        defer { close(rfd) }
        _ = fcntl(rfd, F_NOCACHE, 1)
        var have = SHA256()
        var read = 0
        var buf = [UInt8](repeating: 0, count: 4 << 20)
        while read < hashed {
            let want = min(buf.count, (hashed - read + 511) / 512 * 512)
            let n = buf.withUnsafeMutableBytes { Darwin.read(rfd, $0.baseAddress, want) }
            if n < 0 { if errno == EINTR { continue }; return "FAIL can't read it back: \(reason())" }
            if n == 0 { break }
            let use = min(n, hashed - read)
            have.update(data: Data(buf[0..<use]))
            read += use
        }
        guard read == hashed, wanted.finalize() == have.finalize() else { return "FAIL what was written doesn't match (check failed)" }
        return "OK"
    }

    /// Copies everything inside `from` into the folder `to` (a mounted volume), replacing files that are there.
    static func copyTree(from: String, to: String) -> String {
        let fm = FileManager.default
        guard to.hasPrefix("/Volumes/"), fm.fileExists(atPath: to) else { return "FAIL not a mounted drive: \(to)" }
        guard let items = fm.enumerator(atPath: from) else { return "FAIL nothing to copy" }
        do {
            for case let rel as String in items {
                let src = from + "/" + rel, dst = to + "/" + rel
                var dir: ObjCBool = false
                guard fm.fileExists(atPath: src, isDirectory: &dir) else { continue }
                if dir.boolValue {
                    try fm.createDirectory(atPath: dst, withIntermediateDirectories: true)
                } else {
                    if fm.fileExists(atPath: dst) { try fm.removeItem(atPath: dst) }
                    try fm.copyItem(atPath: src, toPath: dst)
                }
            }
        } catch { return "FAIL \(error.localizedDescription)" }
        return "OK"
    }
}
