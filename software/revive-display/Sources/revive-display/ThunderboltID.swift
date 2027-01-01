import CryptoKit
import Foundation
import IOKit

/// "I am the Mac on your Thunderbolt cable", proved (Mike, 2026-12-25: any Mac hardwired with a cable may connect,
/// whichever Mac it is). In display only the Thunderbolt cable carries no network, so this app reaches the iMac over Wi-Fi
/// or Ethernet, and the iMac must tell the Mac on its cable from every other computer on the network. Until now it went
/// by the address this Mac's wake words came from: a new Mac on the cable was told "busy", and the Mac that had been on
/// the cable before was let in over Wi-Fi.
/// Every Mac has a Thunderbolt id per port ("Domain UUID"), and the iMac sees the id of the Mac on its cable. Only the two
/// know it. This app says the SHA-256 of each of its ids, never an id itself: as the first line of the settings
/// connection ("tbid …", MenuBar) and, shortened, with its wake words (MacAwake). The iMac compares (revive-tb-id).
enum ThunderboltID {
    /// SHA-256 (hex) of each Thunderbolt id of this Mac, the id in lower case without dashes. Empty: none could be read.
    static func hashes() -> [String] {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOThunderboltLocalNode"), &it) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(it) }
        var out: [String] = []
        while true {
            let s = IOIteratorNext(it)
            if s == 0 { break }
            defer { IOObjectRelease(s) }
            guard let v = IORegistryEntryCreateCFProperty(s, "Domain UUID" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String else { continue }
            let id = v.lowercased().filter { $0.isHexDigit }
            guard id.count == 32 else { continue }
            let h = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
            if !out.contains(h) { out.append(h) }
        }
        return Array(out.prefix(8))
    }

    /// The first line of the settings connection: "tbid <hash> …", or "tbid -" when this Mac's ids cannot be read.
    static var line: String { let h = hashes(); return "tbid " + (h.isEmpty ? "-" : h.joined(separator: " ")) }

    /// With the wake words: the first 16 characters of each hash, or "-".
    static var short: String { let h = hashes(); return h.isEmpty ? "-" : h.map { String($0.prefix(16)) }.joined(separator: ",") }
}
