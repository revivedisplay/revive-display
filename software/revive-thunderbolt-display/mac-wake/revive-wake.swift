// Revive Wake (revive-wake <iMac address> [port 47811]): tells the iMac by UDP when this Mac wakes or sleeps, so tb-display
// connects the moment the Mac wakes and makes no tries while it sleeps. Messages: "revive-mac awake" / "revive-mac asleep".
// A change is sent at once and 5 more times over 4 s (the network may not be up yet right at the wake); the current state
// again every 30 s, so a lost "awake" is made good within 30 s. Awake also when a key or the mouse is used (HIDIdleTime under
// 3 s, and after the sleep began) while it says asleep: run O, 2026-12-24, no wake notification came with the Mac's only screen (the iMac) dark.
// Built as an app (build.sh): macOS lets a background program onto the local network only with the user's OK
// (NSLocalNetworkUsageDescription; run O: the plain binary under launchd sent nothing). LaunchAgent com.wolfcare.revive-wake.
import AppKit
import Darwin
import IOKit

let args = CommandLine.arguments
guard args.count >= 2 else { FileHandle.standardError.write("usage: revive-wake <iMac address> [port]\n".data(using: .utf8)!); exit(2) }
let host = args[1], port = UInt16(args.count > 2 ? args[2] : "47811") ?? 47811
let fd = socket(AF_INET, SOCK_DGRAM, 0)
var to = sockaddr_in(); to.sin_family = sa_family_t(AF_INET); to.sin_port = port.bigEndian
guard inet_pton(AF_INET, host, &to.sin_addr) == 1 else { FileHandle.standardError.write("not an IPv4 address\n".data(using: .utf8)!); exit(2) }

func log(_ s: String) { print("\(Date()) \(s)"); fflush(stdout) }
var state = "awake", gen = 0, lastErr: Int32 = 0, since = Date()
func send(_ s: String) {
    let m = Array("revive-mac \(s)\n".utf8)
    let r = withUnsafePointer(to: &to) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, m, m.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    let e: Int32 = r < 0 ? errno : 0
    if e != lastErr { log(e == 0 ? "sending works" : "NOT sent: \(String(cString: strerror(e)))"); lastErr = e }
}
func change(_ s: String, _ why: String) {
    if s != state { since = Date() }                                    // a repeat (did wake after a wake) is sent again too
    state = s; gen += 1; let g = gen
    log("\(s) (\(why))"); send(s)                                      // at once: at "will sleep" there may be no next turn
    for d in [0.3, 0.8, 1.5, 2.5, 4.0] {
        DispatchQueue.main.asyncAfter(deadline: .now() + d) { if g == gen { send(s) } }
    }
}
func idleSeconds() -> Double? {                                         // time since the last key or mouse use
    let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem")); defer { IOObjectRelease(svc) }
    guard svc != 0, let v = IORegistryEntryCreateCFProperty(svc, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber else { return nil }
    return v.doubleValue / 1e9
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let nc = NSWorkspace.shared.notificationCenter
for (n, s) in [(NSWorkspace.screensDidWakeNotification, "awake"), (NSWorkspace.didWakeNotification, "awake"),
               (NSWorkspace.screensDidSleepNotification, "asleep"), (NSWorkspace.willSleepNotification, "asleep")] {
    nc.addObserver(forName: n, object: nil, queue: .main) { _ in change(s, n.rawValue) }
}
Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in send(state) }
Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
    // only a key or mouse use AFTER "asleep" counts (run P, 2026-12-24: the key press that started the sleep 1 s before
    // made it say awake at once)
    if state == "asleep", let i = idleSeconds(), i < 3, i < Date().timeIntervalSince(since) - 1 { change("awake", "key or mouse used") }
}
change("awake", "start")
app.run()
