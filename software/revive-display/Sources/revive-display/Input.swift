// Keyboard and mouse plugged into the iMac (Revive Display revive-input, TCP 47830) → typed and clicked on this Mac.
// Needs Accessibility permission (System Settings ▸ Privacy & Security ▸ Accessibility) for the app that
// runs revive-display (Terminal while testing).
import ApplicationServices
import IOKit.pwr_mgt
import AppKit
import Foundation
import Network
import ReviveStream

final class InputForwarder {
    private let q = DispatchQueue(label: "revive.display.input")
    private let host: String?
    private var conn: NWConnection?
    private var buf = Data()
    private var flags: CGEventFlags = []
    private var dx = 0.0, dy = 0.0
    private var held = Set<UInt16>()                       // mouse buttons down (Linux codes)
    private var keysDown = Set<CGKeyCode>()                // keys we pressed and haven't released yet
    private var lastClick: (button: UInt16, time: TimeInterval, count: Int64) = (0, 0, 0)
    private let source = CGEventSource(stateID: .hidSystemState)

    init(host: String?) { self.host = host }

    private var running = false
    func start() {
        guard !running else { return }   // started in HDMI standby and again when the picture connects: one connection
        running = true
        let trusted = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
        if !trusted {
            log("keyboard/mouse from the iMac: allow this app in System Settings ▸ Privacy & Security ▸ Accessibility")
        }
        q.async { self.connect() }
    }

    /// The iMac's address on the picture's link: keyboard/mouse move there (Connection ▸ in the menu).
    private var linkAddress: String?
    private var linkKey: String?
    /// The picture's link (kind + address): the keyboard and mouse follow it. The kind counts too: over a cable and
    /// over Wi-Fi the iMac is the same "Home.local" (see MenuBar.setLink).
    func setHost(_ a: String, kind: String = "") {
        q.async {
            let key = "\(kind)|\(a)"
            guard key != self.linkKey else { return }
            self.linkKey = key
            self.linkAddress = a
            UserDefaults.standard.set(a, forKey: "LastInputAddress")     // HDMI mode (no picture link) goes back to it
            UserDefaults.standard.set(kind, forKey: "LastInputKind")
            if let c = self.conn { log("keyboard/mouse: moving to \(a)"); self.retry(c) }
        }
    }

    private func connect() {
        if let a = linkAddress {
            let h = a.hasPrefix("[") ? String(a.dropFirst().dropLast()) : a
            openEncryptedOrPlain(host: h, address: a)
            return
        }
        if let host {
            openEncryptedOrPlain(host: host, address: host)
        } else {
            // No guessing by Bonjour: keyboard/mouse connect only to the iMac the picture's link chose (setHost).
            // Anything on the network could answer as "_reviveinput._tcp" and type on this Mac (security audit 2026-12-15).
            q.asyncAfter(deadline: .now() + 1) { [weak self] in self?.connect() }
        }
    }

    /// Encrypted (TLS 1.3 on 47831) when the iMac offers it, plain (47830) when it doesn't (docs/plan-encryption.md).
    private func openEncryptedOrPlain(host h: String, address a: String) {
        let plan = SecureLinks.shared.planHost(a, plainPort: 47830)
        open(.hostPort(host: NWEndpoint.Host(h), port: NWEndpoint.Port(rawValue: plan.port)!), interface: nil, plan: plan)
    }

    private func open(_ endpoint: NWEndpoint, interface: NWInterface?, plan: SecureLinks.Plan) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        // A quiet connection (nobody typing) never noticed a dead link: keyboard and mouse came back only after macOS
        // gave up on it, 40 s after the network did (2026-12-18). Keepalive: dead within about 3 s.
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 1
        tcp.keepaliveInterval = 1
        tcp.keepaliveCount = 2
        let params = SecureLinks.shared.parameters(for: plan, tcp: tcp)
        if let interface { params.requiredInterface = interface }
        let c = NWConnection(to: endpoint, using: params)
        conn = c
        buf.removeAll()
        c.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                log("keyboard/mouse: connected to the iMac\(plan.useTLS ? " (encrypted)" : "")")
                SecureLinks.shared.opened(plan)
                self.read(c)
            case .failed, .waiting:
                SecureLinks.shared.failed(plan)
                self.retry(c)
            default: break
            }
        }
        c.start(queue: q)
        // An attempt made while the link is down can hang for over a minute (TCP's own connect timeout): keyboard and
        // mouse came back 53 s after the picture (2026-12-18). Not through within 4 s: start again.
        q.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, self.conn === c, c.state != .ready else { return }
            SecureLinks.shared.failed(plan)
            self.retry(c)
        }
    }

    /// The picture's link died: keyboard and mouse start again too, at once (they ride the same link).
    func restart() {
        q.async {
            guard self.running else { return }
            if let c = self.conn { log("keyboard/mouse: the picture's link is gone: reconnecting"); self.retry(c) }
        }
    }

    /// One reconnect per lost connection (the state handler and the reader can both see the same loss).
    private func retry(_ c: NWConnection) {
        guard conn === c else { return }
        releaseAll()
        stopLocalPointer()     // the next iMac (or this one again) says itself whether it draws the pointer
        conn = nil
        c.cancel()
        q.asyncAfter(deadline: .now() + 2) { [weak self] in self?.connect() }
    }

    private func read(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self else { return }
            if let data {
                self.buf.append(data)
                while self.buf.count >= 8 {
                    let r = [UInt8](self.buf.prefix(8))
                    self.buf.removeFirst(8)
                    let type = UInt16(r[0]) << 8 | UInt16(r[1])
                    let code = UInt16(r[2]) << 8 | UInt16(r[3])
                    let value = Int32(bitPattern: UInt32(r[4]) << 24 | UInt32(r[5]) << 16 | UInt32(r[6]) << 8 | UInt32(r[7]))
                    self.handle(type, code, value)
                }
                self.flushMove()                           // everything that arrived together: one pointer event
            }
            if done || error != nil {
                if self.conn === c { log("keyboard/mouse: the iMac closed the connection") }
                self.retry(c)
            } else {
                self.read(c)
            }
        }
    }

    // MARK: The pointer, drawn by the iMac (2026-12-17)
    // The mouse is on the iMac, so the iMac moves its own (hardware) pointer at once and the picture leaves the
    // pointer out. Here: where the pointer really is after each movement ("pos x y seq w h", points of the iMac's
    // screen, seq = how many of its movements we have applied) and when the Mac's own trackpad moves it, "hide"
    // when it leaves the iMac's screen, and its shape when it changes. Text lines back on this connection.

    private var localPointer = false
    private var moveSeq: UInt32 = 0
    private var pointerShown = false
    private var lastShape = 0
    private var shapeTimer: DispatchSourceTimer?
    private var monitor: Any?

    private func sendLine(_ line: String) {
        conn?.send(content: Data((line + "\n").utf8), completion: .idempotent)
    }

    private func reportPointer() {
        let b = CGDisplayBounds(displayID), p = cursor()
        if b.contains(p) {
            sendLine(String(format: "pos %.2f %.2f %u %.0f %.0f", p.x - b.minX, p.y - b.minY, moveSeq, b.width, b.height))
            if !pointerShown { pointerShown = true; lastShape = 0 }   // shape again when it comes back
        } else if pointerShown {
            sendLine("hide"); pointerShown = false
        }
    }

    private func startLocalPointer() {
        localPointer = true; moveSeq = 0; pointerShown = false; lastShape = 0
        log("pointer: drawn by the iMac")
        pointerOnIMac = true
        pipeline.setShowsCursor(false)
        reportPointer()
        DispatchQueue.main.async {
            // the Mac's own trackpad moving the pointer over the iMac's screen
            self.monitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]) { [weak self] _ in
                self?.q.async { self?.reportPointer() }
            }
        }
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now(), repeating: .milliseconds(50))
        t.setEventHandler { [weak self] in self?.sendShapeIfChanged() }
        t.resume()
        shapeTimer = t
    }

    private func stopLocalPointer() {
        guard localPointer else { return }
        localPointer = false
        pointerOnIMac = false
        pipeline.setShowsCursor(true)
        shapeTimer?.cancel(); shapeTimer = nil
        DispatchQueue.main.async { if let m = self.monitor { NSEvent.removeMonitor(m); self.monitor = nil } }
        log("pointer: back in the picture")
    }

    /// The pointer's shape (arrow, text cursor, hand …), sharp at about the iMac panel's scale.
    private func sendShapeIfChanged() {
        guard pointerShown else { return }
        DispatchQueue.main.async {
            guard let c = NSCursor.currentSystem else { return }
            let img = c.image
            let key = (img.tiffRepresentation?.hashValue ?? 0) ^ Int(c.hotSpot.x * 1000 + c.hotSpot.y)
            self.q.async {
                guard key != self.lastShape else { return }
                self.lastShape = key
                let ppp: CGFloat = 2.5                      // pixels per point: about the panel's scale (2x - 2.5x)
                let w = Int((img.size.width * ppp).rounded(.up)), h = Int((img.size.height * ppp).rounded(.up))
                guard w > 0, h > 0, w <= 256, h <= 256,
                      let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                      let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
                ctx.interpolationQuality = .high
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
                guard let data = ctx.data else { return }
                let b64 = Data(bytes: data, count: w * h * 4).base64EncodedString()   // B G R A, premultiplied
                self.sendLine(String(format: "shape %d %d %.2f %.2f %.2f ", w, h, c.hotSpot.x, c.hotSpot.y, ppp) + b64)
            }
        }
    }

    // MARK: Linux input events → macOS events

    /// The Mac's screens are asleep (it locked and went dark, or just dimmed): a key, a click or the mouse on the iMac wakes
    /// them, as on the Mac's own keyboard. Typed keys that are only passed on don't: the password typed on the iMac at the
    /// lock screen copy went nowhere, and the copy showed dots as if it worked (Mike, 2026-12-23: 22 s of typing, nothing).
    /// true = they were asleep (the key that woke them isn't typed, as on a Mac).
    private var lastWake = Date.distantPast
    private var activity: IOPMAssertionID = 0
    private func wakeMacIfAsleep() -> Bool {
        // (macOS's own notice counts too: with the iMac as the main screen the two checks after it said "awake")
        guard macScreensAsleep || CGDisplayIsAsleep(CGMainDisplayID()) != 0 || CGDisplayIsAsleep(displayID) != 0 else { return false }
        macScreensAsleep = false                // woken here: only this one key is kept back
        if Date().timeIntervalSince(lastWake) > 1 {
            lastWake = Date()
            let r = IOPMAssertionDeclareUserActivity("Revive Display: a key or the mouse on the iMac" as CFString, kIOPMUserActiveLocal, &activity)
            log("a key or the mouse on the iMac: waking this Mac's screens" + (r == kIOReturnSuccess ? "" : " (macOS refused: \(r))"))
        }
        return true
    }

    private func handle(_ type: UInt16, _ code: UInt16, _ value: Int32) {
        // (mouse movement in whole reports, keys and buttons when pressed)
        let isKey = type == 0x01 && !(code >= 0x110 && code <= 0x117)
        if type == 0x01 && value == 1, wakeMacIfAsleep() {
            // Not locked: the key that wakes the screens isn't typed, as on a Mac. Locked: it is the password's first
            // character, and everything typed in the next moment is kept and typed in order once the lock screen is
            // there. Typed straight through, the first characters fell into the waking screen and the password was
            // wrong: three tries to get in (Mike, 2026-12-23).
            guard isKey, macLocked else { return }
            holdUntil = Date().addingTimeInterval(1.5)
        }
        if isKey, Date() < holdUntil || !keptKeys.isEmpty {
            countDots(code, value)                          // the dots show at once
            keptKeys.append((code, value))
            if !flushPlanned {
                flushPlanned = true
                q.asyncAfter(deadline: .now() + max(0.05, holdUntil.timeIntervalSinceNow)) { [weak self] in
                    guard let self else { return }
                    let keys = self.keptKeys
                    self.keptKeys = []; self.flushPlanned = false; self.holdUntil = .distantPast
                    for (c, v) in keys { self.key(c, v, counted: true); usleep(12_000) }
                    log("\(keys.filter { $0.1 == 1 }.count) keys typed on the iMac while this Mac's screens woke: typed into the lock screen now")
                }
            }
            return
        }
        if type == 0x02 && (code == 0x00 || code == 0x01) && abs(value) > 2 { _ = wakeMacIfAsleep() }
        switch type {
        case 0x02:                                         // EV_REL
            switch code {
            case 0x00: dx += Double(value)                 // REL_X
            case 0x01: dy += Double(value)                 // REL_Y
            case 0x08: notchV += value                     // REL_WHEEL: whole notches
            case 0x06: notchH += value                     // REL_HWHEEL
            case 0x0b: fineV += value; fineWheel = true    // REL_WHEEL_HI_RES: 1/120 of a notch (iMac system after 0.70)
            case 0x0c: fineH += value; fineWheel = true    // REL_HWHEEL_HI_RES
            default: break
            }
        case 0x7e:                                         // from revive-input after 0.70: when the report happened (µs)
            if code == 2 { stamp = UInt32(bitPattern: value) }
        case 0x00: report()                                // EV_SYN: one report complete
        case 0x7f:                                         // from revive-input: 1 = this iMac draws its own pointer
            if code == 1 && !localPointer { startLocalPointer() }
        case 0x01:                                         // EV_KEY
            // value 2 = the kernel's auto-repeat: some mice (Apple Optical USB Mouse) repeat a held button like a key.
            // A repeat is not a new press: posting it as one let go of every drag after a moment (Mike, 2026-12-14).
            if code >= 0x110 && code <= 0x117 { if value != 2 { flushMove(); button(mapped(code, down: value != 0), down: value != 0) } }
            else { key(code, value) }
        default: break
        }
    }

    // MARK: Mouse: speed, acceleration, scrolling (Mouse.swift does the arithmetic)

    private var feel = MouseSettings.feel
    /// Mouse on the iMac ▸ changed in the menu.
    func mouseSettingsChanged() { q.async { self.feel = MouseSettings.feel; self.sideways = self.feel } }

    private var notchV: Int32 = 0, notchH: Int32 = 0, fineV: Int32 = 0, fineH: Int32 = 0
    private var fineWheel = false                          // this iMac sends the fine wheel values (then the notches repeat them)
    private var stamp: UInt32?
    private var lastMoveAt = 0.0, lastWheelAt = 0.0        // ms

    /// One report from the mouse: its movement and wheel, with the time since the one before.
    private func report() {
        let hasMove = dx != 0 || dy != 0
        let v = fineWheel ? fineV : notchV &* 120, h = fineWheel ? fineH : notchH &* 120
        // the iMac's own clock when it sends it: the network bunches reports up and the speed would jump
        let now = stamp.map { Double($0) / 1000 } ?? ProcessInfo.processInfo.systemUptime * 1000
        func since(_ t: Double) -> Double { let d = now - t; return d >= 0 && d < 1000 ? d : 1000 }   // (the clock wraps)
        if hasMove {
            let (mx, my) = feel.move(dx: dx, dy: dy, ms: since(lastMoveAt))
            moveX += mx; moveY += my
            lastMoveAt = now
            if localPointer { moveSeq &+= 1 }              // the same count as the iMac's revive-input
        }
        if v != 0 || h != 0 {
            flushMove()
            let ms = since(lastWheelAt)
            if v != 0 { scroll(feel.wheel(v, ms: ms), vertical: true) }
            if h != 0 { scroll(sideways.wheel(-h, ms: ms), vertical: false) }   // Linux: + is right; macOS: + is left
            lastWheelAt = now
        }
        dx = 0; dy = 0; notchV = 0; notchH = 0; fineV = 0; fineH = 0; stamp = nil
    }

    /// Main and secondary button swapped (for the left hand). A button let go is always the one that went down, also when
    /// the setting changed in between.
    private var pressedAs: [UInt16: UInt16] = [:]
    private func mapped(_ code: UInt16, down: Bool) -> UInt16 {
        if !down { return pressedAs.removeValue(forKey: code) ?? code }
        let to: UInt16 = MouseSettings.swapButtons && code <= 0x111 ? (code == 0x110 ? 0x111 : 0x110) : code
        pressedAs[code] = to
        return to
    }

    /// Keys typed on the iMac's own lock screen while the Mac was waking (TypeAhead): played into the lock screen
    /// now, a little apart, as if typed live. Only while the Mac is locked: never into an app.
    func replay(_ keys: [(UInt16, Int32)]) {
        q.async {
            for (code, value) in keys {
                guard TypeAhead.screenIsLocked() else { log("type-ahead: the Mac is not locked, not typing"); return }
                self.key(code, value)
                usleep(12_000)
            }
            log("type-ahead: \(keys.filter { $0.1 == 1 }.count) keys typed into the lock screen")
        }
    }

    private func cursor() -> CGPoint { CGEvent(source: nil)?.location ?? .zero }

    /// The frames of this Mac's active displays. Asking macOS for them on every mouse report cost 1.2 ms on average and
    /// up to 15 ms now and then (measured 2026-12-17): the pointer stuttered. Now asked once, and again only when the
    /// display layout changes.
    private static let framesLock = NSLock()
    private static var framesCache: [CGRect] = []
    private static var framesWatching = false
    private static func refreshFrames() {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        let frames = ids.prefix(Int(count)).map { CGDisplayBounds($0) }
        framesLock.lock(); framesCache = frames; framesLock.unlock()
    }
    private static func displayFrames() -> [CGRect] {
        framesLock.lock()
        let watching = framesWatching
        if !watching { framesWatching = true }
        framesLock.unlock()
        if !watching {
            refreshFrames()
            CGDisplayRegisterReconfigurationCallback({ _, flags, _ in
                if !flags.contains(.beginConfigurationFlag) { InputForwarder.refreshFrames() }
            }, nil)
        }
        framesLock.lock(); defer { framesLock.unlock() }
        return framesCache
    }

    /// Keeps the pointer on a screen (any of this Mac's displays, including the iMac's).
    private func clamp(_ p: CGPoint) -> CGPoint {
        let frames = Self.displayFrames()
        if frames.contains(where: { $0.contains(p) }) { return p }
        // nearest point on the nearest screen
        var best = p, bestDist = Double.infinity
        for f in frames {
            let c = CGPoint(x: min(max(p.x, f.minX), f.maxX - 1), y: min(max(p.y, f.minY), f.maxY - 1))
            let d = hypot(c.x - p.x, c.y - p.y)
            if d < bestDist { bestDist = d; best = c }
        }
        return best
    }

    /// Movement worked out but not posted yet, in points.
    private var moveX = 0.0, moveY = 0.0
    /// Where our last event put the pointer, with the part of a point that is left over. macOS takes a moment to report a
    /// new position: adding a fast mouse's next movement to the old one lost part of the way.
    private var at: (exact: CGPoint, posted: CGPoint, time: TimeInterval)?
    private var deltaX = 0.0, deltaY = 0.0

    /// The pointer's position now: ours while we are moving it, macOS's when something else moved it (the Mac's trackpad).
    private func here() -> CGPoint {
        let real = cursor()
        guard let a = at else { return real }
        if ProcessInfo.processInfo.systemUptime - a.time < 0.05 { return a.exact }
        return abs(real.x - a.posted.x) < 1 && abs(real.y - a.posted.y) < 1 ? a.exact : real
    }

    private func flushMove() {
        guard moveX != 0 || moveY != 0 else { return }
        let from = here()
        let exact = clamp(CGPoint(x: from.x + moveX, y: from.y + moveY))
        deltaX += moveX; deltaY += moveY
        moveX = 0; moveY = 0
        let to = CGPoint(x: exact.x.rounded(.down), y: exact.y.rounded(.down))
        let ix = deltaX.rounded(.towardZero), iy = deltaY.rounded(.towardZero)
        deltaX -= ix; deltaY -= iy
        let old = at?.posted
        at = (exact, to, ProcessInfo.processInfo.systemUptime)
        if ix == 0 && iy == 0 && old == to { return }      // less than a point so far: kept for the next one
        let type: CGEventType, mb: CGMouseButton
        if held.contains(0x110) { type = .leftMouseDragged; mb = .left }
        else if held.contains(0x111) { type = .rightMouseDragged; mb = .right }
        else if !held.isEmpty { type = .otherMouseDragged; mb = .center }
        else { type = .mouseMoved; mb = .left }
        if let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: to, mouseButton: mb) {
            e.setIntegerValueField(.mouseEventDeltaX, value: Int64(ix))
            e.setIntegerValueField(.mouseEventDeltaY, value: Int64(iy))
            // A drag needs the click state of its press, or macOS reads it as a plain move and the
            // dragged window, file or selection is let go (Mike, 2026-12-14: drags didn't stay clicked).
            if !held.isEmpty { e.setIntegerValueField(.mouseEventClickState, value: max(1, lastClick.count)) }
            if mb == .center, let c = held.first(where: { $0 > 0x111 }) { e.setIntegerValueField(.mouseEventButtonNumber, value: Int64(c - 0x110)) }
            e.flags = flags
            e.post(tap: .cghidEventTap)
        }
        if localPointer { reportPointer() }
    }

    private func button(_ code: UInt16, down: Bool) {
        let p = here(), at = CGPoint(x: p.x.rounded(.down), y: p.y.rounded(.down))
        let (mb, downType, upType): (CGMouseButton, CGEventType, CGEventType) = {
            switch code {
            case 0x110: return (.left, .leftMouseDown, .leftMouseUp)
            case 0x111: return (.right, .rightMouseDown, .rightMouseUp)
            default: return (.center, .otherMouseDown, .otherMouseUp)
            }
        }()
        if down {
            held.insert(code)
            let now = ProcessInfo.processInfo.systemUptime
            let count = (lastClick.button == code && now - lastClick.time < NSEvent.doubleClickInterval) ? lastClick.count + 1 : 1
            lastClick = (code, now, count)
        } else {
            held.remove(code)
        }
        if let e = CGEvent(mouseEventSource: source, mouseType: down ? downType : upType, mouseCursorPosition: at, mouseButton: mb) {
            e.setIntegerValueField(.mouseEventClickState, value: lastClick.count)
            if mb == .center { e.setIntegerValueField(.mouseEventButtonNumber, value: Int64(code - 0x110)) }
            e.flags = flags
            e.post(tap: .cghidEventTap)
        }
    }

    private var sideways = MouseSettings.feel              // the sideways wheel keeps its own leftovers

    private func scroll(_ s: MouseFeel.Scroll, vertical: Bool) {
        let units: CGScrollEventUnit, n: Int32
        switch s {
        case .none: return
        case .lines(let v): units = .line; n = v
        case .pixels(let v): units = .pixel; n = v
        }
        if let e = CGEvent(scrollWheelEvent2Source: source, units: units, wheelCount: 2,
                           wheel1: vertical ? n : 0, wheel2: vertical ? 0 : n, wheel3: 0) {
            e.flags = flags
            e.post(tap: .cghidEventTap)
        }
    }

    private static let modifierFlag: [UInt16: CGEventFlags] = [
        42: .maskShift, 54: .maskShift, 29: .maskControl, 97: .maskControl,
        56: .maskAlternate, 100: .maskAlternate, 125: .maskCommand, 126: .maskCommand,
    ]

    /// Brightness keys on the iMac's keyboard change the iMac's own screen.
    var onBrightnessKey: ((Double) -> Void)?

    /// Lets go of every key, modifier and mouse button this Mac was told is held. Without it, a link that ends
    /// while a key on the iMac's keyboard is down leaves that key (⌘, ⌥, a mouse button…) pressed for the whole Mac,
    /// even after Revive Display quits: keys and clicks act strangely until a restart (Mike's MacBook, 2026-12-14).
    private func releaseAll() {
        for vk in keysDown { post(vk, down: false, type: nil) }
        keysDown.removeAll()
        let mods: [(CGEventFlags, CGKeyCode)] = [(.maskCommand, 0x37), (.maskShift, 0x38), (.maskAlternate, 0x3A), (.maskControl, 0x3B)]
        for (f, vk) in mods where flags.contains(f) { flags.remove(f); post(vk, down: false, type: .flagsChanged) }
        for code in held {
            let (mb, up): (CGMouseButton, CGEventType) = code == 0x110 ? (.left, .leftMouseUp) : code == 0x111 ? (.right, .rightMouseUp) : (.center, .otherMouseUp)
            if let e = CGEvent(mouseEventSource: source, mouseType: up, mouseCursorPosition: cursor(), mouseButton: mb) { e.post(tap: .cghidEventTap) }
        }
        held.removeAll(); pressedAs.removeAll()
        dx = 0; dy = 0; moveX = 0; moveY = 0; notchV = 0; notchH = 0; fineV = 0; fineH = 0
        fineWheel = false; stamp = nil; at = nil           // the next iMac may be another one
    }

    /// The app is stopping: release everything, then close the link.
    func stop() {
        q.sync {
            running = false
            releaseAll()
            conn?.cancel()
            conn = nil
        }
    }

    /// The top row of an Apple keyboard on the iMac (hid_apple fnmode=1, as on a Mac: the symbols first, fn + key = F1–F12).
    /// Alone, a key does what its symbol shows; with ⌘, ⌥ or ⌃ held it is the F-key, so ⌘F1 (mirroring), ⌘⌥F1 and
    /// ⌘F5 (VoiceOver) work from the iMac's keyboard as on the Mac's own.
    private static let topRow: [UInt16: (media: Int32?, special: CGKeyCode?, fkey: CGKeyCode)] = [
        120: (nil, 0xA0, 0x63),    // KEY_SCALE: Mission Control / F3
        204: (nil, 0x83, 0x76),    // KEY_DASHBOARD: Launchpad / F4
        165: (18, nil, 0x62),      // previous track / F7     (NX_KEYTYPE_PREVIOUS)
        164: (16, nil, 0x64),      // play/pause / F8         (NX_KEYTYPE_PLAY)
        163: (17, nil, 0x65),      // next track / F9         (NX_KEYTYPE_NEXT)
        113: (7, nil, 0x6D),       // mute / F10              (NX_KEYTYPE_MUTE)
        114: (1, nil, 0x67),       // volume down / F11       (NX_KEYTYPE_SOUND_DOWN)
        115: (0, nil, 0x6F),       // volume up / F12         (NX_KEYTYPE_SOUND_UP)
        161: (14, nil, 0x6F),      // eject                   (NX_KEYTYPE_EJECT)
    ]

    /// A media key as the Mac's own keyboard sends it (system-defined event): volume, play, eject…
    private func mediaKey(_ nx: Int32, down: Bool) {
        let data1 = Int((nx << 16) | ((down ? 0xA : 0xB) << 8))
        let ev = NSEvent.otherEvent(with: .systemDefined, location: .zero,
                                    modifierFlags: NSEvent.ModifierFlags(rawValue: down ? 0xA00 : 0xB00),
                                    timestamp: 0, windowNumber: 0, context: nil, subtype: 8, data1: data1, data2: -1)
        ev?.cgEvent?.post(tap: .cghidEventTap)
    }

    /// ⌘⌥Esc from the iMac's keyboard: macOS takes Force Quit only from a real keyboard, not from posted events, so the
    /// app presses Apple menu ▸ Force Quit… itself (Accessibility; found by its ⌘⌥⎋ shortcut, so in any language).
    private func openForceQuit() {
        DispatchQueue.main.async {
            guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
            let app = AXUIElementCreateApplication(pid)
            func children(_ e: AXUIElement) -> [AXUIElement] {
                var v: CFTypeRef?
                guard AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &v) == .success else { return [] }
                return (v as? [AXUIElement]) ?? []
            }
            var bar: CFTypeRef?
            guard AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute as CFString, &bar) == .success,
                  let appleMenu = children(bar as! AXUIElement).first else { log("⌘⌥Esc: no menu bar to find Force Quit in"); return }
            for menu in children(appleMenu) {
                for item in children(menu) {
                    var ch: CFTypeRef?, vk: CFTypeRef?, glyph: CFTypeRef?
                    AXUIElementCopyAttributeValue(item, kAXMenuItemCmdCharAttribute as CFString, &ch)
                    AXUIElementCopyAttributeValue(item, kAXMenuItemCmdVirtualKeyAttribute as CFString, &vk)
                    AXUIElementCopyAttributeValue(item, kAXMenuItemCmdGlyphAttribute as CFString, &glyph)
                    let isEsc = (ch as? String) == "\u{1B}" || (vk as? Int) == 53 || (glyph as? Int) == 27   // kMenuEscapeGlyph
                    if isEsc {
                        AXUIElementPerformAction(item, kAXPressAction as CFString)
                        log("⌘⌥Esc from the iMac keyboard: Force Quit opened")
                        return
                    }
                }
            }
            var titles: [String] = []
            for menu in children(appleMenu) { for item in children(menu) {
                var t: CFTypeRef?, c: CFTypeRef?, v: CFTypeRef?, g: CFTypeRef?
                AXUIElementCopyAttributeValue(item, kAXTitleAttribute as CFString, &t)
                AXUIElementCopyAttributeValue(item, kAXMenuItemCmdCharAttribute as CFString, &c)
                AXUIElementCopyAttributeValue(item, kAXMenuItemCmdVirtualKeyAttribute as CFString, &v)
                AXUIElementCopyAttributeValue(item, kAXMenuItemCmdGlyphAttribute as CFString, &g)
                titles.append("\((t as? String) ?? "-")[\(String(describing: c)) \(String(describing: v)) \(String(describing: g))]")
            } }
            log("⌘⌥Esc: Force Quit item not found; Apple menu: \(titles.joined(separator: ", "))")
        }
    }

    private var lockedDots = 0
    /// Keys kept back while a locked Mac's screens wake (see handle).
    private var holdUntil = Date.distantPast
    private var keptKeys: [(UInt16, Int32)] = []
    private var flushPlanned = false

    /// The lock screen copy on the iMac (main.swift): a dot per character typed, as in the real password field.
    private func countDots(_ code: UInt16, _ value: Int32) {
        if macLocked && value == 1 {
            switch code {
            case 14: lockedDots = max(0, lockedDots - 1)                       // Backspace
            case 1, 28, 96: lockedDots = 0                                     // Esc, Return, keypad Enter
            case 2...13, 16...27, 30...41, 43...53, 57, 71...83: lockedDots += 1
            default: break
            }
            pipeline.setLockedDots(lockedDots)
        } else if !macLocked && lockedDots != 0 { lockedDots = 0 }
    }

    private func key(_ code: UInt16, _ value: Int32, counted: Bool = false) {
        if !counted { countDots(code, value) }
        if code == 1 && value == 1 && flags.contains(.maskCommand) && flags.contains(.maskAlternate)
            && !flags.contains(.maskControl) && !flags.contains(.maskShift) {
            openForceQuit()                                // KEY_ESC with ⌘⌥ (see openForceQuit)
            return
        }
        let withModifier = !flags.intersection([.maskCommand, .maskAlternate, .maskControl]).isEmpty
        // ⌥ alone with a brightness or volume key opens that settings pane, as on a Mac's own keyboard
        // (⌘⌥F1 etc. stay F-keys: ⌥ with ⌘ or ⌃ is not this)
        let optionOnly = flags.contains(.maskAlternate) && !flags.contains(.maskCommand) && !flags.contains(.maskControl)
        if optionOnly && [224, 225, 113, 114, 115].contains(code) {
            if value == 1 {
                let pane = (code == 224 || code == 225) ? "com.apple.Displays-Settings.extension" : "com.apple.Sound-Settings.extension"
                log("⌥ + \(pane.contains("Displays") ? "brightness" : "volume") key from the iMac keyboard: opening \(pane)")
                DispatchQueue.main.async {
                    if let url = URL(string: "x-apple.systempreferences:\(pane)") { NSWorkspace.shared.open(url) }
                }
            }
            return
        }
        if code == 224 || code == 225 {                    // KEY_BRIGHTNESSDOWN / KEY_BRIGHTNESSUP (F1 / F2)
            if withModifier {                              // ⌘F1, ⌘⌥F1 …: the F-key
                let vk: CGKeyCode = code == 224 ? 0x7A : 0x78
                if value == 0 { keysDown.remove(vk) } else { keysDown.insert(vk) }
                post(vk, down: value != 0, type: nil, repeat: value == 2)
            } else if value != 0 {
                onBrightnessKey?(code == 225 ? 6 : -6)     // the iMac's own screen
            }
            return
        }
        if let t = Self.topRow[code] {
            if withModifier || (t.media == nil && t.special == nil) {
                if value == 0 { keysDown.remove(t.fkey) } else { keysDown.insert(t.fkey) }
                post(t.fkey, down: value != 0, type: nil, repeat: value == 2)
            } else if let nx = t.media {
                if value != 2 { mediaKey(nx, down: value == 1) }
            } else if let sp = t.special {
                if value == 0 { keysDown.remove(sp) } else { keysDown.insert(sp) }
                post(sp, down: value != 0, type: nil)
            }
            return
        }
        guard let vk = keymap[code] else { return }
        if code == 58 {                                     // Caps Lock: toggles on press
            if value == 1 {
                if flags.contains(.maskAlphaShift) { flags.remove(.maskAlphaShift) } else { flags.insert(.maskAlphaShift) }
                post(vk, down: true, type: .flagsChanged)
            }
            return
        }
        if let f = Self.modifierFlag[code] {
            if value != 0 { flags.insert(f) } else { flags.remove(f) }
            post(vk, down: value != 0, type: .flagsChanged)
            return
        }
        if value == 0 { keysDown.remove(vk) } else { keysDown.insert(vk) }
        post(vk, down: value != 0, type: nil, repeat: value == 2)
    }

    private func post(_ vk: CGKeyCode, down: Bool, type: CGEventType?, repeat: Bool = false) {
        guard let e = CGEvent(keyboardEventSource: source, virtualKey: vk, keyDown: down) else { return }
        if let type { e.type = type }
        if `repeat` { e.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        // As a real Apple keyboard sends them: F-keys and the navigation keys carry the fn flag (arrows also
        // "numeric pad"), so macOS's own shortcuts match exactly (⌘F5 VoiceOver, ⌘F1 mirroring, …).
        var f = flags
        if type == nil {
            if Self.fnKeys.contains(vk) { f.insert(.maskSecondaryFn) }
            if (0x7B...0x7E).contains(vk) { f.insert(.maskNumericPad) }
        }
        e.flags = f
        e.post(tap: .cghidEventTap)
    }
    private static let fnKeys: Set<CGKeyCode> = [
        0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D, 0x67, 0x6F,   // F1–F12
        0x69, 0x6B, 0x71, 0x6A, 0x40, 0x4F, 0x50, 0x5A,                           // F13–F20
        0x7B, 0x7C, 0x7D, 0x7E, 0x73, 0x77, 0x74, 0x79, 0x75, 0x72,               // arrows, home/end, page, del, help
    ]
}

/// Linux key codes (linux/input-event-codes.h) → macOS virtual key codes (Carbon kVK_…).
let keymap: [UInt16: CGKeyCode] = [
    30: 0x00, 31: 0x01, 32: 0x02, 33: 0x03, 35: 0x04, 34: 0x05, 44: 0x06, 45: 0x07, 46: 0x08, 47: 0x09,
    86: 0x0A, 48: 0x0B, 16: 0x0C, 17: 0x0D, 18: 0x0E, 19: 0x0F, 21: 0x10, 20: 0x11,
    2: 0x12, 3: 0x13, 4: 0x14, 5: 0x15, 7: 0x16, 6: 0x17, 13: 0x18, 10: 0x19, 8: 0x1A, 12: 0x1B, 9: 0x1C, 11: 0x1D,
    27: 0x1E, 24: 0x1F, 22: 0x20, 26: 0x21, 23: 0x22, 25: 0x23, 28: 0x24, 38: 0x25, 36: 0x26, 40: 0x27, 37: 0x28,
    39: 0x29, 43: 0x2A, 51: 0x2B, 53: 0x2C, 49: 0x2D, 50: 0x2E, 52: 0x2F, 15: 0x30, 57: 0x31, 41: 0x32, 14: 0x33,
    1: 0x35, 126: 0x36, 125: 0x37, 42: 0x38, 58: 0x39, 56: 0x3A, 29: 0x3B, 54: 0x3C, 100: 0x3D, 97: 0x3E,
    187: 0x40, 83: 0x41, 55: 0x43, 78: 0x45, 69: 0x47, 115: 0x48, 114: 0x49, 113: 0x4A, 98: 0x4B, 96: 0x4C,
    74: 0x4E, 188: 0x4F, 189: 0x50, 117: 0x51, 82: 0x52, 79: 0x53, 80: 0x54, 81: 0x55, 75: 0x56, 76: 0x57,
    77: 0x58, 71: 0x59, 190: 0x5A, 72: 0x5B, 73: 0x5C,
    63: 0x60, 64: 0x61, 65: 0x62, 61: 0x63, 66: 0x64, 67: 0x65, 87: 0x67, 183: 0x69, 186: 0x6A, 184: 0x6B,
    68: 0x6D, 88: 0x6F, 185: 0x71, 110: 0x72, 102: 0x73, 104: 0x74, 111: 0x75, 62: 0x76, 107: 0x77, 60: 0x78,
    109: 0x79, 59: 0x7A, 105: 0x7B, 106: 0x7C, 108: 0x7D, 103: 0x7E,
]
