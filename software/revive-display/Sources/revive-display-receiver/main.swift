// revive-display-receiver: turns a Mac (an iMac still running macOS) into a Revive Display screen.
// It waits on TCP port 47810, announces itself by Bonjour, and shows the stream from revive-display
// full screen, decoded by the Mac's hardware decoder. Esc or ⌘Q quits.
//
//   revive-display-receiver [--window] [--name "Living room iMac"]
import AppKit
import AVFoundation
import CoreMedia
import Foundation
import Network
import ReviveStream

setvbuf(stdout, nil, _IOLBF, 0)

var windowed = false
var serviceName = (Host.current().localizedName ?? "Mac") + " (Revive Display)"
do {
    var args = CommandLine.arguments.dropFirst().makeIterator()
    while let a = args.next() {
        switch a {
        case "--window": windowed = true
        case "--name": serviceName = args.next() ?? serviceName
        default:
            print("usage: revive-display-receiver [--window] [--name <name shown to Macs>]")
            exit(a == "-h" || a == "--help" ? 0 : 2)
        }
    }
}

// MARK: - Decoding and showing

/// Turns frames (NAL units) into sample buffers for AVSampleBufferDisplayLayer, which decodes them in
/// hardware and shows each one the moment it arrives.
final class FrameRenderer {
    let layer = AVSampleBufferDisplayLayer()
    private var format: CMVideoFormatDescription?
    private var sps: Data?
    private var pps: Data?
    private(set) var shown = 0

    init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
    }

    func reset() {
        format = nil
        sps = nil
        pps = nil
        layer.flushAndRemoveImage()
    }

    func show(_ nals: [Data]) {
        var units: [Data] = []
        var paramsChanged = false
        for nal in nals {
            guard let h = nal.first else { continue }
            switch h & 0x1F {
            case 7: if nal != sps { sps = nal; paramsChanged = true }
            case 8: if nal != pps { pps = nal; paramsChanged = true }
            case 9: break
            default: units.append(nal)
            }
        }
        if paramsChanged || format == nil, let sps, let pps { makeFormat(sps, pps) }
        guard let format, !units.isEmpty else { return }   // wait for the first key frame

        let total = units.reduce(0) { $0 + 4 + $1.count }
        var avcc = Data(capacity: total)
        for u in units {
            var len = UInt32(u.count).bigEndian
            withUnsafeBytes(of: &len) { avcc.append(contentsOf: $0) }
            avcc.append(u)
        }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: total,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: total,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block else { return }
        let copied = avcc.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: total)
        }
        guard copied == noErr else { return }
        var sample: CMSampleBuffer?
        var size = total
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                        sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
              let sample else { return }
        if let att = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(att) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(att, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        if layer.status == .failed {
            log("decoder error: \(layer.error.map { "\($0)" } ?? "?"); starting over")
            layer.flush()
        }
        layer.enqueue(sample)
        shown += 1
    }

    private func makeFormat(_ sps: Data, _ pps: Data) {
        var fd: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { s in
            pps.withUnsafeBytes { p in
                let pointers = [s.bindMemory(to: UInt8.self).baseAddress!, p.bindMemory(to: UInt8.self).baseAddress!]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: 2,
                                                                           parameterSetPointers: pointers, parameterSetSizes: sizes,
                                                                           nalUnitHeaderLength: 4, formatDescriptionOut: &fd)
            }
        }
        guard status == noErr, let fd else {
            log("can't read the stream's format (\(status))")
            return
        }
        let dim = CMVideoFormatDescriptionGetDimensions(fd)
        if format == nil || CMVideoFormatDescriptionGetDimensions(format!).width != dim.width {
            log("stream: \(dim.width)×\(dim.height) H.264")
        }
        format = fd
    }
}

// MARK: - Network

final class Receiver {
    private let q = DispatchQueue(label: "revive.display.receiver")
    private let renderer: FrameRenderer
    private let splitter = AnnexBFrameSplitter()
    private var listener: NWListener?
    private var current: NWConnection?
    var onStreaming: ((Bool) -> Void)?

    init(renderer: FrameRenderer) {
        self.renderer = renderer
        splitter.onFrame = { [weak renderer] nals in renderer?.show(nals) }
    }

    func start(name: String) throws {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let l = try NWListener(using: NWParameters(tls: nil, tcp: tcp), on: NWEndpoint.Port(rawValue: ReviveStream.port)!)
        l.service = NWListener.Service(name: name, type: ReviveStream.bonjourType)
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.stateUpdateHandler = { state in
            if case .failed(let e) = state { log("can't listen on port \(ReviveStream.port): \(e)"); exit(1) }
            if case .ready = state { log("waiting for a Mac as \"\(name)\" on port \(ReviveStream.port)") }
        }
        l.start(queue: q)
        listener = l
    }

    private func accept(_ c: NWConnection) {
        current?.cancel()   // a new Mac takes over
        current = c
        splitter.reset()
        renderer.reset()
        log("stream from \(c.endpoint)")
        onStreaming?(true)
        c.start(queue: q)
        read(c)
    }

    private func read(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self, self.current === c else { return }
            if let data, !data.isEmpty { self.splitter.append(data) }
            if isComplete || error != nil {
                log("stream ended")
                c.cancel()
                self.current = nil
                self.renderer.reset()
                self.onStreaming?(false)
            } else {
                self.read(c)
            }
        }
    }
}

// MARK: - Window

final class ScreenWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { NSApp.terminate(nil) } else { super.keyDown(with: event) }   // Esc
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let menu = NSMenu()
let appItem = NSMenuItem()
menu.addItem(appItem)
appItem.submenu = NSMenu()
appItem.submenu!.addItem(withTitle: "Quit Revive Display Receiver", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
app.mainMenu = menu

let screen = NSScreen.main!
let frame = windowed ? NSRect(x: 100, y: 100, width: 1280, height: 720) : screen.frame
let window = ScreenWindow(contentRect: frame, styleMask: windowed ? [.titled, .closable, .resizable, .miniaturizable] : [.borderless],
                          backing: .buffered, defer: false)
window.title = "Revive Display Receiver"
window.backgroundColor = .black
window.isReleasedWhenClosed = false
let content = NSView(frame: NSRect(origin: .zero, size: frame.size))
content.wantsLayer = true
content.layer!.backgroundColor = NSColor.black.cgColor
window.contentView = content

let renderer = FrameRenderer()
renderer.layer.frame = content.bounds
renderer.layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
content.layer!.addSublayer(renderer.layer)

let label = NSTextField(labelWithString: "Revive Display\nWaiting for a Mac…  (\(serviceName))")
label.alignment = .center
label.textColor = NSColor(calibratedWhite: 0.6, alpha: 1)
label.font = .systemFont(ofSize: 22, weight: .semibold)
label.translatesAutoresizingMaskIntoConstraints = false
content.addSubview(label)
NSLayoutConstraint.activate([label.centerXAnchor.constraint(equalTo: content.centerXAnchor),
                             label.centerYAnchor.constraint(equalTo: content.centerYAnchor)])

if !windowed {
    app.presentationOptions = [.hideDock, .hideMenuBar]
}
window.makeKeyAndOrderFront(nil)
app.activate(ignoringOtherApps: true)

let receiver = Receiver(renderer: renderer)
receiver.onStreaming = { on in
    DispatchQueue.main.async {
        label.isHidden = on
        if !windowed { on ? NSCursor.hide() : NSCursor.unhide() }
    }
}
do { try receiver.start(name: serviceName) } catch { log("can't start: \(error)"); exit(1) }

let statsTimer = DispatchSource.makeTimerSource(queue: .main)
var lastShown = 0
statsTimer.schedule(deadline: .now() + 5, repeating: 5)
statsTimer.setEventHandler {
    let n = renderer.shown
    if n != lastShown { log(String(format: "%.0f fps shown", Double(n - lastShown) / 5)) }
    lastShown = n
}
statsTimer.resume()

app.run()
