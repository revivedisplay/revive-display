import AppKit
import CryptoKit
import ReviveStream

/// "Display only": an iMac shows this Mac's picture as a plain Thunderbolt screen (1920 × 1080, no app). The Thunderbolt
/// cable carries no network then, so nothing on the network says which iMac the cable goes to. Mike, 2026-12-24: plugged
/// into iMac3 like that, the app connected to iMac1 over Wi-Fi and iMac3 went black.
/// The screen itself says it: its maker is "RVD" and its serial number is the first 4 bytes of the SHA-256 of the iMac's
/// name (the iMac's tb-number-test.py, edid()). The name is the one the iMac announces by Bonjour.
enum ThunderboltScreen {
    static let maker: UInt32 = 0x4AC4                 // "RVD"
    private static let nameKey = "ThunderboltIMac", seenKey = "ThunderboltIMacSeen"

    static func number(for name: String) -> UInt32 {
        let d = Array(SHA256.hash(data: Data(name.utf8)).prefix(4))
        let n = UInt32(d[0]) | UInt32(d[1]) << 8 | UInt32(d[2]) << 16 | UInt32(d[3]) << 24
        return n == 0 ? 1 : n
    }

    /// The serial numbers of the iMacs that are this Mac's Thunderbolt screen right now. (1: an iMac with the test
    /// software from before the name was in the screen; it tells nothing, so it is left out.)
    static func attached() -> [UInt32] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).filter { CGDisplayVendorNumber($0) == maker }.map { CGDisplaySerialNumber($0) }.filter { $0 != 1 }
    }

    /// Which of these iMacs (Bonjour names) is this Mac's Thunderbolt screen right now. It is remembered: while this Mac
    /// sleeps the screen is gone, and the iMac must still be told when it wakes (MacAwake).
    static func onCable(among names: [String]) -> String? {
        let numbers = attached()
        guard !numbers.isEmpty, let n = names.first(where: { numbers.contains(number(for: $0)) }) else { return nil }
        if n != UserDefaults.standard.string(forKey: nameKey) { log("display only: the iMac on the Thunderbolt cable is \(n)") }
        UserDefaults.standard.set(n, forKey: nameKey)
        UserDefaults.standard.set(Date(), forKey: seenKey)
        return n
    }

    /// The iMac said that this Mac is the one on its Thunderbolt cable ("tbmac yes": it compared Thunderbolt ids). Counts
    /// like having seen it as the Thunderbolt screen: a Mac new on the cable has had no display only picture yet, and the
    /// iMac must hear from it when it wakes and sleeps (MacAwake) all the same.
    static func remember(_ name: String) {
        guard !name.isEmpty else { return }
        if name != UserDefaults.standard.string(forKey: nameKey) { log("display only: the iMac on the Thunderbolt cable is \(name) (it says so)") }
        UserDefaults.standard.set(name, forKey: nameKey)
        UserDefaults.standard.set(Date(), forKey: seenKey)
    }

    /// The iMac last seen as this Mac's Thunderbolt screen, for 14 days after it was last seen ("" after that).
    static var remembered: String {
        guard let seen = UserDefaults.standard.object(forKey: seenKey) as? Date, Date().timeIntervalSince(seen) < 14 * 86400 else { return "" }
        return UserDefaults.standard.string(forKey: nameKey) ?? ""
    }
}
