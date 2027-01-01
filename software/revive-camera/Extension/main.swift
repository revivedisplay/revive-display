// <iMac name> Camera: the FaceTime camera of a Revive Display iMac as a camera on this Mac (CoreMediaIO Camera Extension).
//
// While an app (FaceTime, Zoom, Photo Booth, …) uses the camera, the extension connects to the iMac's camera
// feed (Bonjour _revivecamera._tcp, TCP 47820: the camera's own JPEG frames back to back), decodes the newest
// frame and hands it to macOS 30 times a second. The camera on the iMac (and its light) only runs meanwhile.
import CoreMediaIO
import CoreGraphics
import Foundation
import ImageIO
import IOKit.audio
import Network
import os.log

let log = Logger(subsystem: "com.revivedisplay.app.camera", category: "camera")
let kWidth = 1280
let kHeight = 720
let kFrameRate = 30

// MARK: - Camera feed from the iMac

final class CameraFeed {
    private let q = DispatchQueue(label: "revive.camera.feed")
    private let lock = NSLock()
    private var latest: CGImage?
    private var running = false
    private var conn: NWConnection?
    private var browser: IMacBrowser?
    private var buffer = Data()
    private var generation = 0

    func start() {
        q.async {
            self.running = true
            self.generation += 1
            self.find(self.generation)
        }
    }

    func stop() {
        q.async {
            self.running = false
            self.generation += 1
            self.browser?.cancel(); self.browser = nil
            self.conn?.cancel(); self.conn = nil
            self.buffer.removeAll()
            self.lock.lock(); self.latest = nil; self.lock.unlock()
        }
    }

    /// The newest camera picture (nil while not connected).
    func image() -> CGImage? {
        lock.lock(); defer { lock.unlock() }
        return latest
    }

    /// The link the feed is on ("bridge0" = Thunderbolt, en… = cable or Wi-Fi), to move to a better one.
    private var onInterface: NWInterface?

    /// Rank of a link: Thunderbolt first, then a network cable, then Wi-Fi, then anything else.
    private static func rank(_ i: NWInterface) -> Int {
        if i.name.hasPrefix("bridge") { return 0 }
        switch i.type { case .wiredEthernet: return 1; case .wifi: return 2; default: return 3 }
    }

    private func find(_ gen: Int) {
        guard running, gen == generation else { return }
        let b = IMacBrowser(.camera)
        browser = b
        var found: [NWBrowser.Result] = []
        b.onResults = { results in found = Array(results) }
        b.start(queue: q)
        // collect for a moment (one result per link), then take the best link and make macOS use it
        q.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, gen == self.generation else { return }
            b.cancel()
            let options = found.flatMap { r in r.interfaces.map { (r, $0) } }
            if let best = options.min(by: { Self.rank($0.1) < Self.rank($1.1) }) {
                self.open(best.0.endpoint, best.1, gen)
            } else if let r = found.first {
                self.open(r.endpoint, nil, gen)
            } else {
                log.info("no Revive Display camera found yet, looking again")
                self.q.asyncAfter(deadline: .now() + 1.5) { self.find(gen) }
            }
        }
    }

    /// While on a slower link: look every 10 s whether a better one (Thunderbolt) is there, and move.
    private func watchForBetterLink(_ c: NWConnection, _ gen: Int) {
        q.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, self.running, gen == self.generation, self.conn === c,
                  let now = self.onInterface, Self.rank(now) > 0 else { return }
            let b = IMacBrowser(.camera)
            var better = false
            b.onResults = { results in
                better = results.contains { $0.interfaces.contains { Self.rank($0) < Self.rank(now) } }
            }
            b.start(queue: self.q)
            self.q.asyncAfter(deadline: .now() + 1.5) {
                b.cancel()
                guard self.conn === c else { return }
                if better {
                    log.info("a better link to the camera is there: moving")
                    self.generation += 1
                    c.cancel()
                    self.find(self.generation)
                } else {
                    self.watchForBetterLink(c, gen)
                }
            }
        }
    }

    private func open(_ endpoint: NWEndpoint, _ iface: NWInterface?, _ gen: Int) {
        guard running, gen == generation else { return }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        if let iface { params.requiredInterface = iface }      // really use that link (else macOS picks Wi-Fi)
        onInterface = iface
        let c = NWConnection(to: endpoint, using: params)
        conn = c
        buffer.removeAll()
        c.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                log.info("connected to \(String(describing: endpoint), privacy: .public) over \(iface?.name ?? "any link", privacy: .public)")
                self.read(c, gen)
                self.watchForBetterLink(c, gen)
            case .failed, .waiting:
                guard self.conn === c else { return }      // already given up by the reader: one reconnect, not two
                self.conn = nil
                log.info("camera connection lost, reconnecting")
                c.cancel()
                self.q.asyncAfter(deadline: .now() + 1) { self.find(gen) }
            default:
                break
            }
        }
        c.start(queue: q)
    }

    private func read(_ c: NWConnection, _ gen: Int) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, error in
            guard let self, gen == self.generation else { return }
            if let data { self.take(data) }
            if done || error != nil {
                guard self.conn === c else { return }      // the state handler was first
                self.conn = nil
                c.cancel()
                self.q.asyncAfter(deadline: .now() + 1) { self.find(gen) }
            } else {
                self.read(c, gen)
            }
        }
    }

    /// JPEG frames back to back: each runs from FF D8 to FF D9. Only the newest complete one is decoded.
    private func take(_ data: Data) {
        buffer.append(data)
        var newest: Data?
        while true {
            guard let start = buffer.range(of: Data([0xFF, 0xD8])) else { buffer.removeAll(); break }
            guard let end = buffer.range(of: Data([0xFF, 0xD9]), in: start.upperBound..<buffer.endIndex) else {
                if start.lowerBound > buffer.startIndex { buffer.removeSubrange(buffer.startIndex..<start.lowerBound) }
                break
            }
            newest = buffer.subdata(in: start.lowerBound..<end.upperBound)
            buffer.removeSubrange(buffer.startIndex..<end.upperBound)
        }
        if buffer.count > 8 << 20 { buffer.removeAll() }   // never let garbage pile up
        guard let jpeg = newest,
              let src = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { return }
        lock.lock(); latest = img; lock.unlock()
    }
}

// MARK: - Stream

final class StreamSource: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    let device: CMIOExtensionDevice
    private let format: CMIOExtensionStreamFormat

    init(localizedName: String, streamID: UUID, format: CMIOExtensionStreamFormat, device: CMIOExtensionDevice) {
        self.device = device
        self.format = format
        super.init()
        stream = CMIOExtensionStream(localizedName: localizedName, streamID: streamID, direction: .source,
                                     clockType: .hostTime, source: self)
    }

    var formats: [CMIOExtensionStreamFormat] { [format] }

    var activeFormatIndex: Int = 0

    var availableProperties: Set<CMIOExtensionProperty> { [.streamActiveFormatIndex, .streamFrameDuration] }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let p = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) { p.activeFormatIndex = 0 }
        if properties.contains(.streamFrameDuration) { p.frameDuration = CMTime(value: 1, timescale: Int32(kFrameRate)) }
        return p
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {
        if let i = streamProperties.activeFormatIndex { activeFormatIndex = i }
    }

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool { true }

    func startStream() throws {
        (device.source as? DeviceSource)?.startStreaming()
    }

    func stopStream() throws {
        (device.source as? DeviceSource)?.stopStreaming()
    }
}

// MARK: - Device

final class DeviceSource: NSObject, CMIOExtensionDeviceSource {
    private(set) var device: CMIOExtensionDevice!
    private var streamSource: StreamSource!
    private var users = 0
    var inUse: Bool { users > 0 }
    private var videoFormat: CMFormatDescription!
    private var pool: CVPixelBufferPool!
    private let poolAux: NSDictionary = [kCVPixelBufferPoolAllocationThresholdKey: 5]
    private let feed = CameraFeed()
    private var timer: DispatchSourceTimer?
    private let q = DispatchQueue(label: "revive.camera.frames", qos: .userInteractive)

    init(localizedName: String) {
        super.init()
        device = CMIOExtensionDevice(localizedName: localizedName,
                                     deviceID: UUID(uuidString: "6E1D2B9C-8A0B-4C6B-9F1E-5A0F4E8D7C21")!,
                                     legacyDeviceID: nil, source: self)
        CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: kCVPixelFormatType_32BGRA,
                                       width: Int32(kWidth), height: Int32(kHeight), extensions: nil,
                                       formatDescriptionOut: &videoFormat)
        let attrs: NSDictionary = [
            kCVPixelBufferWidthKey: kWidth,
            kCVPixelBufferHeightKey: kHeight,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary,
        ]
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs, &pool)
        let frame = CMTime(value: 1, timescale: Int32(kFrameRate))
        let format = CMIOExtensionStreamFormat(formatDescription: videoFormat, maxFrameDuration: frame,
                                               minFrameDuration: frame, validFrameDurations: nil)
        streamSource = StreamSource(localizedName: "\(localizedName).Video",
                                    streamID: UUID(uuidString: "A9F3C2D1-7B6E-4F2A-8C5D-3E1B0A9F8D72")!,
                                    format: format, device: device)
        do { try device.addStream(streamSource.stream) } catch { log.error("addStream: \(error.localizedDescription, privacy: .public)") }
    }

    var availableProperties: Set<CMIOExtensionProperty> { [.deviceTransportType, .deviceModel] }

    func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties {
        let p = CMIOExtensionDeviceProperties(dictionary: [:])
        if properties.contains(.deviceTransportType) { p.transportType = kIOAudioDeviceTransportTypeVirtual }
        if properties.contains(.deviceModel) { p.model = "Revive Display iMac camera" }
        return p
    }

    func setDeviceProperties(_ deviceProperties: CMIOExtensionDeviceProperties) throws {}

    func startStreaming() {
        q.async {
            self.users += 1
            guard self.users == 1 else { return }
            self.feed.start()
            let t = DispatchSource.makeTimerSource(flags: .strict, queue: self.q)
            t.schedule(deadline: .now(), repeating: 1.0 / Double(kFrameRate), leeway: .seconds(0))
            t.setEventHandler { [weak self] in self?.sendFrame() }
            t.resume()
            self.timer = t
        }
    }

    func stopStreaming() {
        q.async {
            self.users = max(0, self.users - 1)
            guard self.users == 0 else { return }
            self.timer?.cancel(); self.timer = nil
            self.feed.stop()
        }
    }

    private func sendFrame() {
        var pb: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault, pool, poolAux, &pb) == kCVReturnSuccess,
              let pb else { return }
        draw(into: pb)
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, dataReady: true,
                                                 makeDataReadyCallback: nil, refcon: nil, formatDescription: videoFormat,
                                                 sampleTiming: &timing, sampleBufferOut: &sb) == noErr,
              let sb else { return }
        streamSource.stream.send(sb, discontinuity: [],
                                 hostTimeInNanoseconds: UInt64(timing.presentationTimeStamp.seconds * Double(NSEC_PER_SEC)))
    }

    /// The newest camera picture, filling the frame; dark grey while the iMac isn't reachable.
    private func draw(into pb: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: kWidth, height: kHeight,
                                  bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return }
        if let img = feed.image() {
            ctx.interpolationQuality = .medium
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: kWidth, height: kHeight))
        } else {
            ctx.setFillColor(CGColor(gray: 0.12, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: kWidth, height: kHeight))
        }
    }
}

// MARK: - Provider

final class ProviderSource: NSObject, CMIOExtensionProviderSource {
    private(set) var provider: CMIOExtensionProvider!
    private var deviceSource: DeviceSource!
    /// The camera is named after the iMac ("Shop 2 Camera"): from its Bonjour camera service ("Shop 2 camera"),
    /// remembered for the next start; renamed only while no app uses the camera.
    private var currentName = UserDefaults.standard.string(forKey: "CameraName") ?? "iMac Camera"
    private var nameBrowser: IMacBrowser?
    private let nameQ = DispatchQueue(label: "revive.camera.name")

    init(clientQueue: DispatchQueue?) {
        super.init()
        provider = CMIOExtensionProvider(source: self, clientQueue: clientQueue)
        deviceSource = DeviceSource(localizedName: currentName)
        // The camera exists on this Mac only while the iMac announces it, i.e. while its display is connected
        // (Mike's rule: sound, mic and camera only with the display). Not added until the iMac is seen.
        let b = IMacBrowser(.camera)
        b.onResults = { [weak self] results in
            guard let self else { return }
            var name: String?
            for r in results { if case let .service(n, _, _, _) = r.endpoint { name = n; break } }
            if let name { self.found(name) } else { self.gone() }
        }
        b.start(queue: nameQ)
        nameBrowser = b
    }

    private var added = false

    private func gone() {
        guard added, !deviceSource.inUse else { return }
        do { try provider.removeDevice(deviceSource.device); added = false; log.info("camera removed: the iMac's display is not connected") }
        catch { log.error("remove camera: \(error.localizedDescription, privacy: .public)") }
    }

    private func found(_ service: String) {
        var n = service
        if n.lowercased().hasSuffix(" camera") { n = String(n.dropLast(" camera".count)) }
        let name = "\(n) Camera"
        if !added {
            if name != currentName { deviceSource = DeviceSource(localizedName: name); currentName = name; UserDefaults.standard.set(name, forKey: "CameraName") }
            do { try provider.addDevice(deviceSource.device); added = true; log.info("camera added: \(name, privacy: .public)") }
            catch { log.error("addDevice: \(error.localizedDescription, privacy: .public)") }
            return
        }
        guard name != currentName, !deviceSource.inUse else { return }
        do {
            try provider.removeDevice(deviceSource.device)
            deviceSource = DeviceSource(localizedName: name)   // same device ID: apps keep it as their camera
            try provider.addDevice(deviceSource.device)
            log.info("camera renamed: \(name, privacy: .public)")
            currentName = name
            UserDefaults.standard.set(name, forKey: "CameraName")
        } catch { log.error("rename camera: \(error.localizedDescription, privacy: .public)") }
    }

    func connect(to client: CMIOExtensionClient) throws {}
    func disconnect(from client: CMIOExtensionClient) {}

    var availableProperties: Set<CMIOExtensionProperty> { [.providerManufacturer] }

    func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionProviderProperties {
        let p = CMIOExtensionProviderProperties(dictionary: [:])
        if properties.contains(.providerManufacturer) { p.manufacturer = "Revive Display" }
        return p
    }

    func setProviderProperties(_ providerProperties: CMIOExtensionProviderProperties) throws {}
}

let providerSource = ProviderSource(clientQueue: nil)
CMIOExtensionProvider.startService(provider: providerSource.provider)
CFRunLoopRun()
