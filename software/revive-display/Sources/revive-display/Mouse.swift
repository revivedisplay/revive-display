import Foundation

/// The settings for the mouse plugged into the iMac (menu ▸ Mouse on the iMac), like System Settings ▸ Mouse. macOS's
/// own mouse settings only reach mice plugged into the Mac itself: the app posts finished pointer positions, so speed,
/// acceleration and the scroll direction have to be worked out here.
enum MouseSettings {
    private static let d = UserDefaults.standard
    static let standardSpeed = 5.0                        // 0…10, the middle
    static var tracking: Double {
        get { d.object(forKey: "MouseTracking") as? Double ?? standardSpeed }
        set { d.set(newValue, forKey: "MouseTracking") }
    }
    static var scrolling: Double {
        get { d.object(forKey: "MouseScrolling") as? Double ?? standardSpeed }
        set { d.set(newValue, forKey: "MouseScrolling") }
    }
    static var acceleration: Bool {
        get { d.object(forKey: "MouseAcceleration") as? Bool ?? true }
        set { d.set(newValue, forKey: "MouseAcceleration") }
    }
    /// Until it is changed here: as set on this Mac (System Settings ▸ Mouse ▸ Natural scrolling; macOS's default is on).
    static var natural: Bool {
        get { d.object(forKey: "MouseNatural") as? Bool ?? (d.object(forKey: "com.apple.swipescrolldirection") as? Bool ?? true) }
        set { d.set(newValue, forKey: "MouseNatural") }
    }
    static var swapButtons: Bool {
        get { d.bool(forKey: "MouseSwapButtons") }
        set { d.set(newValue, forKey: "MouseSwapButtons") }
    }
    static func reset() {
        for k in ["MouseTracking", "MouseScrolling", "MouseAcceleration", "MouseNatural", "MouseSwapButtons"] { d.removeObject(forKey: k) }
    }
    static var feel: MouseFeel {
        MouseFeel(tracking: tracking, scrolling: scrolling, acceleration: acceleration, natural: natural)
    }
}

/// The arithmetic only (no events, no settings read): one mouse report in, movement or scrolling out.
struct MouseFeel {
    let tracking: Double, scrolling: Double, acceleration: Bool, natural: Bool
    init(tracking: Double = 5, scrolling: Double = 5, acceleration: Bool = true, natural: Bool = true) {
        self.tracking = tracking; self.scrolling = scrolling; self.acceleration = acceleration; self.natural = natural
    }

    /// Slider 0…10 → a quarter to four times, 1 in the middle.
    static func factor(_ slider: Double) -> Double { pow(2, (min(max(slider, 0), 10) - 5) / 2.5) }

    // MARK: pointer
    private var speed = 0.0                               // counts per ms, smoothed

    /// Movement in points for one report. `ms`: time since the report before it (the iMac's clock, else ours).
    /// With acceleration a slow hand gets fine control and a fast one crosses the screen; without it every count is worth the same.
    mutating func move(dx: Double, dy: Double, ms: Double) -> (Double, Double) {
        let s = Self.factor(tracking)
        guard acceleration else { return (dx * s, dy * s) }
        let now = hypot(dx, dy) / min(max(ms, 1), 100)
        speed = ms > 100 ? now : speed * 0.6 + now * 0.4
        let g = s * min(max(0.7 + 0.5 * speed, 0.7), 2.5)
        return (dx * g, dy * g)
    }

    // MARK: wheel
    enum Scroll: Equatable { case none, lines(Int32), pixels(Int32) }
    private var rest = 0.0, fine = false, lastSign = 0.0

    /// One wheel movement in 1/120 of a notch (Linux's fine wheel unit). Wheels with notches scroll in lines, as macOS
    /// does; wheels that report parts of a notch scroll in pixels.
    mutating func wheel(_ units: Int32, ms: Double) -> Scroll {
        guard units != 0 else { return .none }
        let sign = units > 0 ? 1.0 : -1.0
        if !fine && units % 120 != 0 { fine = true; rest = 0 }
        if sign != lastSign || ms > 300 { rest = 0 }      // a new scroll starts clean
        let fresh = sign != lastSign || ms > 300
        lastSign = sign
        // quick turns of the wheel go further, as on a Mac
        let notches = abs(Double(units)) / 120
        let rate = notches / min(max(ms, 1), 1000) * 1000  // notches per second
        let boost = acceleration && !fresh ? min(max(1 + (rate - 12) / 12, 1), 5) : 1
        let amount = Double(units) / 120 * Self.factor(scrolling) * boost * (natural ? -1 : 1)
        rest += fine ? amount * 30 : amount               // about 3 lines of 10 pixels per notch
        var out = rest.rounded(.towardZero)
        if !fine && out == 0 && fresh { out = amount > 0 ? 1 : -1; rest = out }   // the first notch always does something
        rest -= out
        guard out != 0 else { return .none }
        return fine ? .pixels(Int32(out)) : .lines(Int32(out))
    }
}
