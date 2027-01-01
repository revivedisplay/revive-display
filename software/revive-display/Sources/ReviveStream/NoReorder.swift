import Foundation

/// Says in the stream that pictures come in the order they are shown ("bitstream restriction", H.264 Annex E).
///
/// The encoder's normal mode (4 slices, since 0.65) leaves this out, although it never reorders. A strict decoder then
/// waits for up to 12 more pictures before it shows one: the iMac's older picture program did (2026-12-23).
/// Apple's low-latency mode writes it by itself.
public enum NoReorder {
    /// The same parameter set with the note added. Anything unexpected, or a set that already has such notes: unchanged.
    public static func mark(_ sps: Data) -> Data {
        let raw = [UInt8](sps)
        guard raw.count > 4, raw[0] & 0x1f == 7 else { return sps }
        var bytes: [UInt8] = []                             // without the emulation prevention bytes (00 00 03)
        var zeros = 0
        for b in raw {
            if zeros >= 2 && b == 3 { zeros = 0; continue }
            bytes.append(b)
            zeros = b == 0 ? zeros + 1 : 0
        }
        var r = Bits(bytes)
        _ = r.u(8)
        let profile = r.u(8)
        _ = r.u(16)                                         // constraints, level
        _ = r.ue()                                          // id
        if [100, 110, 122, 244, 44, 83, 86, 118, 128].contains(profile) {
            if r.ue() == 3 { _ = r.u(1) }                   // colour format
            _ = r.ue(); _ = r.ue(); _ = r.u(1)              // bit depths, bypass
            if r.u(1) == 1 { return sps }                   // scaling lists: not from Apple's encoder
        }
        _ = r.ue()                                          // frame number length
        switch r.ue() {                                     // picture order
        case 0: _ = r.ue()
        case 2: break
        default: return sps
        }
        let refs = r.ue()
        _ = r.u(1); _ = r.ue(); _ = r.ue()                  // gaps, width, height
        if r.u(1) == 0 { _ = r.u(1) }                       // frames only
        _ = r.u(1)
        if r.u(1) == 1 { for _ in 0..<4 { _ = r.ue() } }    // cropping
        let vuiAt = r.pos
        guard r.u(1) == 0, !r.bad, refs <= 16 else { return sps }

        var w = Array(r.bits[0..<vuiAt])
        func u(_ v: Int, _ n: Int) { for i in stride(from: n - 1, through: 0, by: -1) { w.append(UInt8(v >> i & 1)) } }
        func ue(_ v: Int) { let n = Int.bitWidth - (v + 1).leadingZeroBitCount; u(0, n - 1); u(v + 1, n) }
        u(1, 1)                                             // notes follow
        u(0, 8)                                             // aspect, overscan, video, chroma, timing, 2 x HRD, pic_struct: none
        u(1, 1)                                             // bitstream restriction
        u(1, 1); ue(2); ue(1); ue(16); ue(16)               // the standard's defaults: motion vectors, sizes
        ue(0)                                               // pictures out of order: none
        ue(max(refs, 1))                                    // pictures kept
        u(1, 1)
        while w.count % 8 != 0 { w.append(0) }

        var out = Data()
        zeros = 0
        for i in stride(from: 0, to: w.count, by: 8) {
            let b = w[i..<(i + 8)].reduce(UInt8(0)) { $0 << 1 | $1 }
            if zeros >= 2 && b <= 3 { out.append(3); zeros = 0 }
            out.append(b)
            zeros = b == 0 ? zeros + 1 : 0
        }
        return out
    }

    private struct Bits {
        let bits: [UInt8]
        var pos = 0
        var bad = false
        init(_ bytes: [UInt8]) { bits = bytes.flatMap { b in (0..<8).map { b >> (7 - UInt8($0)) & 1 } } }
        mutating func u(_ n: Int) -> Int {
            guard pos + n <= bits.count else { bad = true; return 0 }
            var v = 0
            for _ in 0..<n { v = v << 1 | Int(bits[pos]); pos += 1 }
            return v
        }
        mutating func ue() -> Int {
            var n = 0
            while !bad && u(1) == 0 { n += 1; if n > 31 { bad = true } }
            return bad ? 0 : (1 << n) - 1 + u(n)
        }
    }
}
