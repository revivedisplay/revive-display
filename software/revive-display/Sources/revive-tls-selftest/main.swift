// Offline test of the encryption: the Mac side (ReviveStream: ReviveTLS, SecureLinks, Network.framework) against the
// iMac's own front program (reviveos revive-tls, run here with Python) and a fake service on loopback.
// Nothing leaves this Mac and nothing touches ~/Library or the Keychain: keys and saved keys live in --work.
//   revive-tls-selftest --python P --front revive-tls --keys revive-tls-keys --fake fake-service.py --tap tap.py --work DIR [--bench]
// Run it with reviveos/test-tls.sh.
import Darwin
import Foundation
import Network
import ReviveStream

// MARK: - arguments and small helpers

var args: [String: String] = [:]
var bench = false
do {
    var i = 1
    let a = CommandLine.arguments
    while i < a.count {
        if a[i] == "--bench" { bench = true; i += 1 }
        else if a[i].hasPrefix("--"), i + 1 < a.count { args[String(a[i].dropFirst(2))] = a[i + 1]; i += 2 }
        else { i += 1 }
    }
}
func need(_ k: String) -> String {
    guard let v = args[k] else { FileHandle.standardError.write(Data("missing --\(k)\n".utf8)); exit(2) }
    return v
}
let python = need("python"), front = need("front"), keysScript = need("keys"), fake = need("fake"), tap = need("tap")
let work = URL(fileURLWithPath: need("work"), isDirectory: true)
try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

var failures = 0, checks = 0
func check(_ ok: Bool, _ what: String, _ detail: String = "") {
    checks += 1
    if ok { print("  ok    \(what)") } else { failures += 1; print("  FAIL  \(what)\(detail.isEmpty ? "" : "  (\(detail))")") }
}
func say(_ s: String) { print("\n== \(s)") }

func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

/// Two ports in a row that nobody listens on (plain n, encrypted n + 1).
func freePair() -> UInt16 {
    func free(_ port: UInt16) -> Bool {
        let s = socket(AF_INET, SOCK_STREAM, 0); defer { close(s) }
        var one: Int32 = 1; setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, 4)
        var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_port = port.bigEndian; a.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } == 0
    }
    for _ in 0..<200 {
        let p = UInt16.random(in: 49300...49900)
        if free(p) && free(p + 1) && free(p + 2) && free(p + 3) { return p }
    }
    fatalError("no free ports")
}

func run(_ exe: String, _ arguments: [String], env: [String: String] = [:], log: String? = nil) -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe); p.arguments = arguments
    p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 }
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    try? p.run()
    let out = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: out, as: UTF8.self))
}

var started: [Process] = []
var spawnCount = 0
func spawn(_ exe: String, _ arguments: [String], env: [String: String] = [:], logName: String) -> Process {
    spawnCount += 1
    let logName = "\(spawnCount)-" + logName
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe); p.arguments = arguments
    p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 }
    let logURL = work.appendingPathComponent(logName)
    FileManager.default.createFile(atPath: logURL.path, contents: nil)
    let h = try? FileHandle(forWritingTo: logURL)
    p.standardOutput = h; p.standardError = h
    try? p.run()
    started.append(p)
    return p
}
func stop(_ p: Process) { if p.isRunning { p.terminate(); p.waitUntilExit() }; started.removeAll { $0 === p } }
func waitListening(_ port: UInt16, upTo: Double = 5) -> Bool {
    let end = Date().addingTimeInterval(upTo)
    while Date() < end {
        let s = socket(AF_INET, SOCK_STREAM, 0); defer { close(s) }
        var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_port = port.bigEndian; a.sin_addr.s_addr = inet_addr("127.0.0.1")
        if withUnsafePointer(to: &a, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }) == 0 { return true }
        usleep(50_000)
    }
    return false
}
func read(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }

// MARK: - the iMac side, started as the units start it

let startLog = work.appendingPathComponent("service-starts.log")

/// An iMac's key (revive-tls-keys, the script that runs on the iMac at its first start).
func makeIMacKey(_ name: String) -> (dir: URL, fingerprint: String, id: String) {
    let dir = work.appendingPathComponent(name)
    try? FileManager.default.removeItem(at: dir)
    let (rc, out) = run("/bin/sh", [keysScript], env: ["REVIVE_TLS_DIR": dir.path])
    if rc != 0 { print("revive-tls-keys failed: \(out)"); exit(1) }
    return (dir, read(dir.appendingPathComponent("fingerprint")).trimmingCharacters(in: .whitespacesAndNewlines),
            read(dir.appendingPathComponent("id")).trimmingCharacters(in: .whitespacesAndNewlines))
}

/// revive-tls on the encrypted port `port`, in front of the fake service, the way revive-control-tls@.service does it.
func startFront(keyDir: URL, port: UInt16, handshakeSeconds: String = "10") -> Process {
    let p = spawn(python, [front, "--listen", "127.0.0.1:\(port)", "--pre", "/usr/bin/true", "--", python, fake],
                  env: ["REVIVE_TLS_DIR": keyDir.path, "FAKE_START_LOG": startLog.path, "REVIVE_TLS_HANDSHAKE_S": handshakeSeconds],
                  logName: "front-\(port).log")
    if !waitListening(port) { print("the front did not start: \(read(work.appendingPathComponent("\(spawnCount)-front-\(port).log")))"); exit(1) }
    return p
}
/// The iMac's plain port (an older iMac has nothing else; a new one keeps it for older apps).
func startPlain(port: UInt16) -> Process {
    let p = spawn(python, [fake, "--listen", "\(port)"], env: ["FAKE_START_LOG": startLog.path], logName: "plain-\(port).log")
    if !waitListening(port) { print("the plain service did not start"); exit(1) }
    return p
}
/// A recorder between a client and a server port: everything that passes is written to a file.
func startTap(listen: UInt16, to target: UInt16, record: String) -> Process {
    let rec = work.appendingPathComponent(record)
    try? FileManager.default.removeItem(at: rec)
    let p = spawn(python, [tap, "\(listen)", "\(target)", rec.path], logName: "tap-\(listen).log")
    if !waitListening(listen) { print("the tap did not start"); exit(1) }
    return p
}

// MARK: - the Mac side: a connection that can be read like a terminal

final class Conn {
    let c: NWConnection
    private let q = DispatchQueue(label: "selftest.conn")
    private let lock = NSLock()
    private var buf = Data()
    private var ended = false
    private let sem = DispatchSemaphore(value: 0)
    private(set) var up = false
    private(set) var failedState = false

    /// Opens to host:port and waits up to `timeout` for the connection to be ready (or to fail).
    init(port: UInt16, params: NWParameters, timeout: Double = 5, onReady: () -> Void = {}, onFail: () -> Void = {}) {
        c = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: params)
        let ready = DispatchSemaphore(value: 0)
        var result = 0     // 1 ready, -1 failed
        let rl = NSLock()
        c.stateUpdateHandler = { [weak self] st in
            if ProcessInfo.processInfo.environment["SELFTEST_DEBUG"] != nil { print("      [conn \(port)] \(st)") }
            rl.lock(); defer { rl.unlock() }
            switch st {
            case .ready: if result == 0 { result = 1; ready.signal() }
            case .failed, .waiting: if result == 0 { result = -1; self?.failedState = true; ready.signal() }
            default: break
            }
        }
        c.start(queue: q)
        if ready.wait(timeout: .now() + timeout) == .timedOut { rl.lock(); if result == 0 { result = -1; failedState = true }; rl.unlock() }
        if result == 1 { up = true; onReady(); receiveLoop() } else { onFail(); c.cancel() }
    }
    private func receiveLoop() {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, error in
            guard let self else { return }
            self.lock.lock()
            if let data { self.buf.append(data) }
            if done || error != nil { self.ended = true }
            self.lock.unlock()
            self.sem.signal()
            if !(done || error != nil) { self.receiveLoop() }
        }
    }
    func send(_ s: String) { send(Data(s.utf8)) }
    func send(_ d: Data) {
        let done = DispatchSemaphore(value: 0)
        c.send(content: d, completion: .contentProcessed { _ in done.signal() })
        _ = done.wait(timeout: .now() + 20)
    }
    func line(timeout: Double = 5) -> String? {
        let end = Date().addingTimeInterval(timeout)
        while true {
            lock.lock()
            if let nl = buf.firstIndex(of: 0x0A) {
                let l = String(decoding: buf[buf.startIndex..<nl], as: UTF8.self)
                buf.removeSubrange(buf.startIndex...nl); lock.unlock(); return l
            }
            let gone = ended; lock.unlock()
            if gone { return nil }
            let left = end.timeIntervalSinceNow
            if left <= 0 || sem.wait(timeout: .now() + left) == .timedOut { return nil }
        }
    }
    func bytes(_ n: Int, timeout: Double = 20) -> Int {
        let end = Date().addingTimeInterval(timeout); var got = 0
        while got < n {
            lock.lock(); let take = min(buf.count, n - got); buf.removeFirst(take); got += take; let gone = ended; lock.unlock()
            if got >= n || gone { break }
            let left = end.timeIntervalSinceNow
            if take == 0, left <= 0 || sem.wait(timeout: .now() + left) == .timedOut { break }
        }
        return got
    }
    /// True once the other side has closed the connection (within `timeout`).
    func closedByPeer(timeout: Double) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            lock.lock(); let gone = ended; lock.unlock()
            if gone { return true }
            _ = sem.wait(timeout: .now() + 0.1)
        }
        return false
    }
    func close() { c.cancel() }
}

func tcpOptions() -> NWProtocolTCP.Options { let t = NWProtocolTCP.Options(); t.noDelay = true; return t }

/// One connection attempt the way the app makes it: a plan from the policy, its parameters, and the two reports.
func connect(_ links: SecureLinks, _ plan: SecureLinks.Plan, timeout: Double = 5) -> Conn {
    Conn(port: plan.port, params: links.parameters(for: plan, tcp: tcpOptions()), timeout: timeout,
         onReady: { links.opened(plan) }, onFail: { links.failed(plan) })
}

func short(_ full: String) -> String { ReviveTLS.shortFingerprint(full) }

// MARK: - the tests

func unitTests() {
    say("key names")
    // a known P-256 point and the value openssl gives for its SubjectPublicKeyInfo
    let (dirA, fpA, _) = makeIMacKey("key-unit")
    let (rc, pubText) = run("/bin/sh", ["-c", "openssl x509 -in '\(dirA.path)/cert.pem' -noout -pubkey | openssl pkey -pubin -outform DER | openssl dgst -sha256 -r | cut -d' ' -f1"])
    check(rc == 0 && pubText.trimmingCharacters(in: .whitespacesAndNewlines) == fpA, "the fingerprint file is the SHA-256 of the certificate's public key", pubText)
    check(ReviveTLS.shortFingerprint(fpA).split(separator: " ").count == 4, "the short form has four groups of four")
    check(ReviveTLS.tlsPort(plain: 47810) == 47811 && ReviveTLS.tlsPort(plain: 47830) == 47831 && ReviveTLS.tlsPort(plain: 47840) == 47841, "TLS ports are the plain ports plus one")
    check(ReviveTLS.secureBonjourType(plain: "_revivedisplay._tcp") == "_revivedisplays._tcp" && "revivecontrols".count <= 15, "the encrypted Bonjour types fit in 15 letters")
    let hp = { (p: UInt16) in NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: p)!) }
    check(ReviveTLS.isEncryptedEndpoint(hp(47841)) && ReviveTLS.isEncryptedEndpoint(hp(47811)) && !ReviveTLS.isEncryptedEndpoint(hp(47840)) && !ReviveTLS.isEncryptedEndpoint(hp(47810)),
          "an endpoint on an encrypted port is told from one on a plain port")
    check(ReviveTLS.isEncryptedEndpoint(.service(name: "iMac", type: "_revivecontrols._tcp", domain: "local", interface: nil)) &&
          !ReviveTLS.isEncryptedEndpoint(.service(name: "iMac", type: "_revivecontrol._tcp", domain: "local", interface: nil)) &&
          !ReviveTLS.isEncryptedEndpoint(.service(name: "iMac", type: "_wolfcontrol._tcp", domain: "local", interface: nil)), "so is a Bonjour service")
}

func testEncryptedWorks() -> (SecureLinks, FileKeyStore, UInt16, (dir: URL, fingerprint: String, id: String)) {
    say("1. encrypted works (TLS 1.3, first meeting with no code, nothing readable on the wire)")
    let key = makeIMacKey("imac-A")
    let p = freePair()
    let realFront = startFront(keyDir: key.dir, port: p + 2)          // the front, hidden behind a recorder on p + 1
    let tapProc = startTap(listen: p + 1, to: p + 2, record: "wire-tls.bin")
    _ = (realFront, tapProc)
    let store = FileKeyStore(file: work.appendingPathComponent("pins.json"))
    let links = SecureLinks(store: store)
    var notices: [SecureLinks.Notice] = []
    links.onNotice = { _, n in notices.append(n) }
    links.noteIMac(address: "127.0.0.1", name: "Test iMac", id: key.id, advertised: true)
    let plan = links.planHost("127.0.0.1", plainPort: p)
    check(plan.useTLS && plan.port == p + 1, "an iMac that offers encryption gets an encrypted plan on the next port")
    let c = connect(links, plan)
    check(c.up, "the TLS 1.3 handshake finishes without a code or a question")
    check(c.line() == "hello fake-service tls", "the iMac speaks first, through the front")
    c.send("env\n")
    let env = c.line() ?? ""
    check(env.contains("REMOTE_ADDR=127.0.0.1") && env.contains("REVIVE_TLS=1"), "the service sees the Mac's address and REVIVE_TLS=1", env)
    c.send("echo SECRET-MARKER-4711 pairing password 12345\n")
    check(c.line() == "echo SECRET-MARKER-4711 pairing password 12345", "text comes back through the encrypted connection")
    let frame = Data(repeating: 0x41, count: 300_000)
    c.send("frame \(frame.count)\n"); c.send(frame)
    check(c.line() == "ack \(frame.count)", "a 300 KB picture frame arrives whole")
    c.send("big 3000000\n")
    let got = c.bytes(3_000_001)
    check(got == 3_000_001, "3 MB come back from the iMac", "\(got)")
    c.close()
    usleep(300_000)
    let pinned = store.pinned(forKey: SecureLinks.pinKey(id: key.id)!)
    check(pinned?.fingerprint == key.fingerprint, "the iMac's key was remembered at the first meeting, and it is the key the iMac made", pinned?.fingerprint ?? "nil")
    check(notices.contains(.encrypted(fingerprint: short(key.fingerprint))), "the Mac says: encrypted")
    let wire = (try? Data(contentsOf: work.appendingPathComponent("wire-tls.bin"))) ?? Data()
    check(wire.count > 3_000_000, "the recorder saw the traffic", "\(wire.count) bytes")
    check(wire.range(of: Data("SECRET-MARKER-4711".utf8)) == nil && wire.range(of: Data("hello fake-service".utf8)) == nil && wire.range(of: Data("pairing password".utf8)) == nil,
          "nothing readable on the wire (the text we sent and the iMac's greeting are not in the recording)")
    let clientHello = wire.prefix(3)
    check(Array(clientHello) == [0x16, 0x03, 0x01], "it starts like a TLS handshake")
    stop(tapProc); stop(realFront)
    return (links, store, p, key)
}

func testSameKeyAgain(_ links: SecureLinks, _ store: FileKeyStore, _ p: UInt16, _ key: (dir: URL, fingerprint: String, id: String)) {
    say("2. the same iMac again: the saved key matches, no question")
    let f = startFront(keyDir: key.dir, port: p + 1)
    let first = store.pinned(forKey: SecureLinks.pinKey(id: key.id)!)?.firstSeen
    let c = connect(links, links.planHost("127.0.0.1", plainPort: p))
    check(c.up && c.line() == "hello fake-service tls", "connects again")
    c.close()
    check(store.pinned(forKey: SecureLinks.pinKey(id: key.id)!)?.firstSeen == first, "the saved key is the same record")
    // the update's own connection (Updates.swift) is made to an endpoint chosen elsewhere: encrypted when that endpoint is
    func hasTLS(_ port: UInt16) -> Bool {
        let ep = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        return links.parameters(forEndpoint: ep, name: "Test iMac", tcp: tcpOptions()).defaultProtocolStack.applicationProtocols.contains { $0 is NWProtocolTLS.Options }
    }
    check(hasTLS(47841) && hasTLS(47811) && !hasTLS(47840) && !hasTLS(47810), "a connection made to a given endpoint (the update) is encrypted exactly when the endpoint is the encrypted port")
    stop(f)
}

func testChangedKey(_ links: SecureLinks, _ store: FileKeyStore, _ p: UInt16, _ old: (dir: URL, fingerprint: String, id: String)) -> (dir: URL, fingerprint: String, id: String) {
    say("3. a changed key is refused, with a message, until the owner accepts it")
    let new = makeIMacKey("imac-B")         // another computer, or the same iMac reinstalled: a new key
    check(new.fingerprint != old.fingerprint, "the new iMac key differs")
    let f = startFront(keyDir: new.dir, port: p + 1)
    var last: SecureLinks.Notice?
    links.onNotice = { _, n in last = n }
    let key = SecureLinks.pinKey(id: old.id)!
    let plan = links.planHost("127.0.0.1", plainPort: p)       // (same id on the Bonjour record: the same name for the iMac)
    let startsBefore = read(startLog).split(separator: "\n").count
    let c = connect(links, plan, timeout: 4)
    check(!c.up, "no connection is made")
    check(last == .keyChanged(oldFingerprint: short(old.fingerprint), newFingerprint: short(new.fingerprint)), "the Mac says the key changed, with both short fingerprints", "\(String(describing: last))")
    check(store.pinned(forKey: key)?.fingerprint == old.fingerprint, "the saved key is not replaced by itself")
    check(read(startLog).split(separator: "\n").count == startsBefore, "no service was started for the refused Mac")
    let again = links.planHost("127.0.0.1", plainPort: p)
    check(again.useTLS, "it does not go to plain either (an iMac whose key we know is never taken plain)")
    check(links.acceptNewKey(forKey: key), "the owner accepts the new key")
    let c2 = connect(links, links.planHost("127.0.0.1", plainPort: p))
    check(c2.up && c2.line() == "hello fake-service tls", "then it connects")
    c2.close()
    check(store.pinned(forKey: key)?.fingerprint == new.fingerprint, "and the new key is the saved one")
    stop(f)
    return new
}

func testNoDowngrade(_ links: SecureLinks, _ p: UInt16, _ key: (dir: URL, fingerprint: String, id: String)) {
    say("4. an iMac that was encrypted is never taken plain (the encrypted port is closed, only the plain one answers)")
    let plain = startPlain(port: p)
    usleep(400_000)                                  // (the start-up probe of startPlain is a connection too)
    let before = read(startLog).components(separatedBy: "plain-listen").count
    var last: SecureLinks.Notice?
    links.onNotice = { _, n in last = n }
    var plans: [Bool] = []
    for _ in 0..<3 {
        let plan = links.planHost("127.0.0.1", plainPort: p)
        plans.append(plan.useTLS)
        let c = connect(links, plan, timeout: 2)
        check(!c.up, "attempt: no connection")
    }
    check(plans == [true, true, true], "every plan stays encrypted")
    check(last == .blockedNotEncrypted, "the Mac says it does not connect without encryption", "\(String(describing: last))")
    check(read(startLog).components(separatedBy: "plain-listen").count == before, "the plain service never saw this Mac")
    links.forget(key: SecureLinks.pinKey(id: key.id)!)
    let p2 = links.planHost("127.0.0.1", plainPort: p)
    check(p2.useTLS, "after \"forget this iMac's key\" the next try is a first meeting again (encrypted first)")
    stop(plain)
}

func testOldIMac() {
    say("5. an older iMac (no encryption): plain, with the notice")
    let p = freePair()
    let plain = startPlain(port: p)
    let tapProc = startTap(listen: p + 2, to: p, record: "wire-plain.bin")
    let store = FileKeyStore(file: work.appendingPathComponent("pins-old.json"))
    let links = SecureLinks(store: store)
    var last: SecureLinks.Notice?
    links.onNotice = { _, n in last = n }
    // (a) Bonjour shows no encrypted twin: plain at once
    links.noteIMac(address: "127.0.0.1", name: "Old iMac", id: nil, advertised: false)
    let plan = links.planHost("127.0.0.1", plainPort: p + 2)
    check(!plan.useTLS && plan.port == p + 2, "an iMac with no encrypted twin in Bonjour gets a plain plan on the old port")
    let c = connect(links, plan)
    check(c.up && c.line() == "hello fake-service plain", "it connects plain, as before")
    c.send("echo SECRET-MARKER-4711\n")
    check(c.line() == "echo SECRET-MARKER-4711", "and works")
    check(last == .plainOldIMac, "the Mac says it is not encrypted because the iMac is old", "\(String(describing: last))")
    c.close(); usleep(300_000)
    let wire = (try? Data(contentsOf: work.appendingPathComponent("wire-plain.bin"))) ?? Data()
    check(wire.range(of: Data("SECRET-MARKER-4711".utf8)) != nil, "(control) on a plain connection the recorder does see the text")
    stop(tapProc)
    // (b) nothing known (a host typed in): encryption is tried first, found closed, and plain is used with another notice
    let l2 = SecureLinks(store: MemoryKeyStore())
    var t = Date(); l2.now = { t }
    l2.onNotice = { _, n in last = n }
    var kinds: [Bool] = []
    for _ in 0..<3 {
        let pl = l2.planHost("127.0.0.1", plainPort: p, fallbackName: "Host", fallbackKey: "id:probe")
        kinds.append(pl.useTLS)
        let cc = connect(l2, pl, timeout: 2)
        if !pl.useTLS { check(cc.up && cc.line() == "hello fake-service plain", "after two tries without an answer it connects plain") }
        cc.close()
    }
    check(kinds == [true, true, false], "two encrypted tries, then plain", "\(kinds)")
    check(last == .plainNotAnswering, "the Mac says the iMac did not answer in encrypted form", "\(String(describing: last))")
    t = t.addingTimeInterval(SecureLinks.fallbackSeconds + 1)
    check(l2.planHost("127.0.0.1", plainPort: p, fallbackName: "Host", fallbackKey: "id:probe").useTLS, "after 90 seconds it asks for encryption again")
    stop(plain)
}

func testStrangers() {
    say("6. older apps and strangers")
    let key = makeIMacKey("imac-C")
    let p = freePair()
    try? FileManager.default.removeItem(at: startLog)
    let f = startFront(keyDir: key.dir, port: p + 1, handshakeSeconds: "2")
    let plain = startPlain(port: p)
    // an older app knows only the plain port: it works, nothing in it changed
    let old = Conn(port: p, params: NWParameters(tls: nil, tcp: tcpOptions()))
    check(old.up && old.line() == "hello fake-service plain", "an older app on the plain port still gets its service")
    old.send("echo from an old app\n")
    check(old.line() == "echo from an old app", "and it works")
    old.close()
    // someone who speaks no TLS on the encrypted port gets nothing, and no service is started for them
    let startsBefore = read(startLog).components(separatedBy: "tls").count
    let stranger = Conn(port: p + 1, params: NWParameters(tls: nil, tcp: tcpOptions()))
    stranger.send("env\n")
    check(stranger.up && stranger.line(timeout: 4) == nil, "plain text to the encrypted port gets no answer")
    check(stranger.closedByPeer(timeout: 4), "and the iMac drops it after the handshake time")
    check(read(startLog).components(separatedBy: "tls").count == startsBefore, "no service was started for it")
    stranger.close()
    // TLS 1.2 only, and TLS 1.3 without the Revive Display application name
    let tool = """
    import ssl, socket, sys
    mode = sys.argv[2]
    c = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT); c.check_hostname = False; c.verify_mode = ssl.CERT_NONE
    if mode == "tls12": c.maximum_version = ssl.TLSVersion.TLSv1_2
    else: c.minimum_version = ssl.TLSVersion.TLSv1_3
    if mode == "alpn": c.set_alpn_protocols(["revive/1"])
    try:
        s = c.wrap_socket(socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=5))
        s.settimeout(3); s.sendall(b"env\\n"); d = s.recv(100)
        print("DATA" if d else "CLOSED")
    except Exception as e:
        print("REFUSED", type(e).__name__)
    """
    let toolFile = work.appendingPathComponent("client.py"); try? tool.write(to: toolFile, atomically: true, encoding: .utf8)
    for (mode, what) in [("tls12", "a TLS 1.2 client"), ("noalpn", "a TLS 1.3 client without the application name")] {
        let (_, out) = run(python, [toolFile.path, "\(p + 1)", mode])
        check(!out.contains("hello fake-service"), "\(what) is not served", out.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    let (_, okOut) = run(python, [toolFile.path, "\(p + 1)", "alpn"])
    check(okOut.contains("DATA"), "(control) a TLS 1.3 client with the application name is served", okOut)
    check(!read(startLog).contains("plain-stdio"), "(no service was ever started without TLS)")
    stop(f); stop(plain)
}

// MARK: - the measurement

func percentile(_ v: [Double], _ p: Double) -> Double { let s = v.sorted(); return s[min(s.count - 1, Int(Double(s.count) * p))] }

func runBench() {
    say("latency and speed on loopback (this Mac, not an iMac)")
    let key = makeIMacKey("imac-bench")
    let p = freePair()
    let f = startFront(keyDir: key.dir, port: p + 1)
    let plain = startPlain(port: p)
    let links = SecureLinks(store: MemoryKeyStore())
    func open(tls: Bool) -> Conn {
        let plan = links.planHost("127.0.0.1", plainPort: tls ? p : p, fallbackName: "bench", fallbackKey: nil)
        if tls { precondition(plan.useTLS) }
        let params = tls ? links.parameters(for: plan, tcp: tcpOptions()) : NWParameters(tls: nil, tcp: tcpOptions())
        let c = Conn(port: tls ? p + 1 : p, params: params)
        precondition(c.up, "bench connection")
        _ = c.line()
        return c
    }
    // pings: 64 bytes there and back through the service
    func pings(_ c: Conn, n: Int) -> [Double] {
        c.send("pingmode\n"); _ = c.line()
        let payload = Data(repeating: 0x50, count: 64)
        var out: [Double] = []
        for i in 0..<(n + 300) {
            let t0 = now()
            c.send(payload)
            _ = c.bytes(64, timeout: 5)
            if i >= 300 { out.append(Double(now() - t0) / 1000) }
        }
        return out
    }
    var plainRounds: [[Double]] = [], tlsRounds: [[Double]] = []
    for _ in 0..<3 {
        let a = open(tls: false); plainRounds.append(pings(a, n: 2000)); a.close()
        let b = open(tls: true); tlsRounds.append(pings(b, n: 2000)); b.close()
    }
    func med(_ rounds: [[Double]], _ p: Double) -> Double { rounds.map { percentile($0, p) }.sorted()[rounds.count / 2] }
    print(String(format: "  ping-pong 64 bytes, microseconds (median of 3 rounds of 2000):"))
    print(String(format: "    plain, straight to the service : p50 %6.0f  p95 %6.0f  p99 %6.0f", med(plainRounds, 0.5), med(plainRounds, 0.95), med(plainRounds, 0.99)))
    print(String(format: "    encrypted, through revive-tls  : p50 %6.0f  p95 %6.0f  p99 %6.0f", med(tlsRounds, 0.5), med(tlsRounds, 0.95), med(tlsRounds, 0.99)))
    let rtt = med(tlsRounds, 0.5) - med(plainRounds, 0.5)
    print(String(format: "    added per round trip: %.0f us; per direction (what a picture or a key press pays): about %.0f us = %.2f ms", rtt, rtt / 2, rtt / 2000))
    let oneWay = rtt / 2 / 1000
    check(oneWay < 1.0, String(format: "the added delay in one direction is under 1 ms on loopback (%.2f ms)", oneWay))

    // a picture frame: send N bytes, wait until the service has all of them
    func frames(_ c: Conn, size: Int, n: Int) -> [Double] {
        let data = Data(repeating: 0x41, count: size)
        var out: [Double] = []
        for i in 0..<(n + 20) {
            let t0 = now()
            c.send("frame \(size)\n"); c.send(data)
            _ = c.line(timeout: 10)
            if i >= 20 { out.append(Double(now() - t0) / 1000) }
        }
        return out
    }
    for size in [60_000, 300_000] {
        var pr: [[Double]] = [], tr: [[Double]] = []
        for _ in 0..<3 {
            let a = open(tls: false); pr.append(frames(a, size: size, n: 150)); a.close()
            let b = open(tls: true); tr.append(frames(b, size: size, n: 150)); b.close()
        }
        let pm = med(pr, 0.5), tm = med(tr, 0.5)
        print(String(format: "  frame of %d KB until the service has it, microseconds: plain p50 %.0f, encrypted p50 %.0f, added %.0f us (%.2f ms)", size / 1000, pm, tm, tm - pm, (tm - pm) / 1000))
    }
    // speed: 200 MB each way
    func speed(_ c: Conn) -> (Double, Double) {
        let size = 200_000_000
        let t0 = now()
        c.send("big \(size)\n")
        _ = c.bytes(size + 1, timeout: 60)
        let down = Double(size) / (Double(now() - t0) / 1e9) / 1e6
        let chunk = Data(repeating: 0x42, count: 1 << 20)
        let t1 = now()
        c.send("frame \(size)\n")
        for _ in 0..<(size / chunk.count) { c.send(chunk) }
        c.send(Data(repeating: 0x42, count: size % chunk.count))
        _ = c.line(timeout: 60)
        let up = Double(size) / (Double(now() - t1) / 1e9) / 1e6
        return (down, up)
    }
    let a = open(tls: false); let (pd, pu) = speed(a); a.close()
    let b = open(tls: true); let (td, tu) = speed(b); b.close()
    print(String(format: "  200 MB, MB/s (Mac to iMac / iMac to Mac): plain %.0f / %.0f, encrypted %.0f / %.0f  (a 5K picture at 100 Mbit/s is 12 MB/s)", pu, pd, tu, td))
    check(min(tu, td) > 40, "the encrypted path moves far more than a picture needs", String(format: "%.0f MB/s", min(tu, td)))
    stop(f); stop(plain)
}

// MARK: - run

print("revive-tls-selftest: the Mac side against revive-tls, on loopback, work folder \(work.path)")
unitTests()
let (links, store, p, keyA) = testEncryptedWorks()
testSameKeyAgain(links, store, p, keyA)
let keyB = testChangedKey(links, store, p, keyA)
testNoDowngrade(links, p, keyB)
testOldIMac()
testStrangers()
if bench { runBench() }
for s in started { stop(s) }
print("\n\(checks - failures) of \(checks) checks passed\(failures == 0 ? "" : ", \(failures) FAILED")")
exit(failures == 0 ? 0 : 1)
