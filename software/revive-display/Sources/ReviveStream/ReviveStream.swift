// Shared by the Revive Display sender and receiver: the stream format and a few helpers.
import Foundation

public enum ReviveStream {
    /// TCP port of every Revive Display receiver (Revive Display: revive-display-rx.socket).
    public static let port: UInt16 = 47810
    /// Bonjour service type receivers advertise.
    public static let bonjourType = "_revivedisplay._tcp"
    /// H.264 start code; every NAL unit in the stream begins with it.
    public static let startCode: [UInt8] = [0, 0, 0, 1]
    /// Access unit delimiter NAL. The sender puts one after every frame, so a receiver knows a frame is
    /// complete as soon as it arrives (instead of waiting for the next frame to start).
    public static let accessUnitDelimiter: [UInt8] = [0, 0, 0, 1, 0x09, 0xF0]
}

public func log(_ message: String) {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss"
    FileHandle.standardError.write("\(f.string(from: Date())) \(message)\n".data(using: .utf8)!)
}

/// Splits an incoming H.264 Annex-B byte stream into access units (frames).
/// Feed it bytes as they arrive; it calls `onFrame` with the NAL units (without start codes) of every
/// complete frame, as soon as the delimiter after it (or the start of the next frame) has arrived.
public final class AnnexBFrameSplitter {
    public var onFrame: (([Data]) -> Void)?
    private var buffer = Data()
    private var pending: [Data] = []

    public init() {}

    public func reset() {
        buffer.removeAll(keepingCapacity: true)
        pending.removeAll()
    }

    public func append(_ bytes: Data) {
        buffer.append(bytes)
        var starts: [Int] = []
        buffer.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let p = raw.bindMemory(to: UInt8.self)
            var i = 0
            while i + 3 < p.count {
                if p[i] == 0 && p[i + 1] == 0 && p[i + 2] == 0 && p[i + 3] == 1 {
                    starts.append(i)
                    i += 4
                } else {
                    i += 1
                }
            }
        }
        guard starts.count >= 1 else {
            if buffer.count > 64 << 20 { buffer.removeAll() } // garbage: no start code in 64 MB
            return
        }
        // Every NAL between two start codes is complete.
        let base = buffer.startIndex
        for k in 0..<(starts.count - 1) {
            let from = base + starts[k] + 4, to = base + starts[k + 1]
            if to > from { handle(nal: buffer.subdata(in: from..<to)) }
        }
        // The last start code begins a NAL that is still arriving; if it is a delimiter (or a new
        // parameter set), the frame before it is finished already.
        let lastStart = base + starts[starts.count - 1]
        if lastStart + 4 < buffer.endIndex {
            let type = buffer[lastStart + 4] & 0x1F
            if type == 9 || type == 7 { flush() }
        }
        buffer = buffer.subdata(in: lastStart..<buffer.endIndex)
    }

    private func handle(nal: Data) {
        guard let header = nal.first else { return }
        let type = header & 0x1F
        switch type {
        case 9:                       // access unit delimiter: frame done
            flush()
        case 7:                       // SPS starts a new frame
            flush()
            pending.append(nal)
        case 1, 5:                    // slice: a slice with first_mb_in_slice == 0 starts a new frame
            if nal.count > 1, nal[nal.startIndex + 1] & 0x80 != 0, pending.contains(where: { isSlice($0) }) {
                flush()
            }
            pending.append(nal)
        default:
            pending.append(nal)
        }
    }

    private func isSlice(_ nal: Data) -> Bool {
        guard let h = nal.first else { return false }
        let t = h & 0x1F
        return t == 1 || t == 5
    }

    private func flush() {
        guard pending.contains(where: { isSlice($0) }) else { return }
        let frame = pending
        pending.removeAll()
        onFrame?(frame)
    }
}
