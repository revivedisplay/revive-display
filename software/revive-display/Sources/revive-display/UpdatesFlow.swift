import Foundation

// The one Update button (Mike, 2026-12-24): one click updates the Mac app first and then the iMac, in that order, with the
// same visible states as before. Only on the user's click, never by itself. This file is the order of things and nothing
// else: no AppKit, no network, no disk. The real work (download, install, send to the iMac) stays in Updates.swift and is
// handed in through `UpdateHost`; software/revive-display/tests/test-one-update.sh runs this file against a fake host.
//
// The Mac app replaces itself and opens again, so step 2 can't wait inside the old process. Between the two steps a small
// note is saved ("PendingIMacUpdate": the version just installed, the iMac and the version the user was shown). The new
// copy finds it at its start and goes on with step 2 in the same menu, with the same words.
//
// Rules this keeps:
//  - the app update fails: stop, the iMac is not touched, say why, offer "Try Again";
//  - no iMac is connected: only the app is updated, and the menu says so before and while it runs;
//  - the iMac has this version already: step 2 is skipped and the result says everything is up to date;
//  - an old app with a new iMac and the other way round are never blocked: each part has its own version and nothing
//    here compares them (no deadline, no forced update);
//  - a note that is old (an hour) or from an app that is not running now is dropped, never acted on.

/// Version numbers: test builds are 0.71.1b, 0.71.2b, … and the public version after them 0.72: only the numbers count.
enum UpdateVersion {
    static func isNewer(_ a: String, than b: String) -> Bool {
        func numbers(_ v: String) -> [Int] { v.split(separator: ".").map { Int($0.prefix { $0.isASCII && $0.isNumber }) ?? 0 } }
        let x = numbers(a), y = numbers(b)
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }
}

enum UpdatePart: Equatable { case app, imac }

/// What one click does, made from what is on offer and what is connected at that moment.
struct UpdatePlan: Equatable {
    /// The version the Mac app is updated to (nil: not part of this click).
    var app: String?
    /// The version the iMac is updated to (nil: not part of this click).
    var imac: String?
    var imacName: String
    /// The app has an update but no iMac is connected: only the app is updated, and it says so.
    var imacMissing: Bool

    var steps: [UpdatePart] { (app == nil ? [] : [.app]) + (imac == nil ? [] : [.imac]) }

    /// nil: nothing to do. `imacOffer` is what is on offer for the connected iMac (nil when it is current or not connected).
    static func make(appOffer: String?, imacOffer: String?, imacName: String, imacConnected: Bool) -> UpdatePlan? {
        let imac = imacConnected ? imacOffer : nil
        guard appOffer != nil || imac != nil else { return nil }
        return UpdatePlan(app: appOffer, imac: imac, imacName: imacName, imacMissing: appOffer != nil && !imacConnected)
    }

    /// The line above the status: which step this is. With one step there is none (but the missing iMac is said).
    func line(for part: UpdatePart) -> String? {
        guard steps.count == 2 else { return imacMissing ? L("No iMac is connected. Only Revive Display is updated.") : nil }
        return part == .app ? L("Step 1 of 2: Revive Display app") : L("Step 2 of 2: %@", imacName)
    }
}

/// Saved between step 1 and step 2, because step 1 ends with the app opening again.
struct PendingIMacUpdate: Equatable {
    var appVersion: String        // the Mac app version just installed: the copy that resumes must be this one (or newer)
    var imacVersion: String       // the iMac version the user was shown on the button
    var imacName: String
    var started: Date

    var dictionary: [String: Any] {
        ["appVersion": appVersion, "imacVersion": imacVersion, "imacName": imacName, "started": started.timeIntervalSince1970]
    }
    init(appVersion: String, imacVersion: String, imacName: String, started: Date) {
        self.appVersion = appVersion; self.imacVersion = imacVersion; self.imacName = imacName; self.started = started
    }
    init?(dictionary d: [String: Any]) {
        guard let a = d["appVersion"] as? String, !a.isEmpty, let i = d["imacVersion"] as? String, !i.isEmpty,
              let n = d["imacName"] as? String, let t = d["started"] as? Double else { return nil }
        self.init(appVersion: a, imacVersion: i, imacName: n, started: Date(timeIntervalSince1970: t))
    }
}

protocol UpdateStore: AnyObject {
    func loadPending() -> PendingIMacUpdate?
    func savePending(_ p: PendingIMacUpdate)
    func clearPending()
}

enum UpdateStepResult: Equatable { case ok, failed(String) }
enum IMacStepResult: Equatable {
    case updated(String)          // the new version is on the iMac; it needs a restart to use it
    case alreadyCurrent           // the iMac says it has this version (or newer)
    case failed(String)           // a whole sentence in plain words
}
/// An iMac that is connected and answers: its name and its Revive Display version.
struct IMacInfo: Equatable { var name: String; var version: String }

/// The real work and the screen. Updates.swift is the real one; the test brings a fake.
protocol UpdateHost: AnyObject {
    /// The version of the app that is running now.
    var runningVersion: String { get }
    /// What the menu, the box at the top of the menu and the small window show: a line above (the step, may be several
    /// lines) and the status. busy: a bar (moving, or filling when the text has a percentage). failed: a red mark.
    func show(step: String?, text: String, busy: Bool, failed: Bool)
    /// Download, check and install the new Mac app (the Mac's password if it sits in /Applications). Quits nothing.
    func installApp(version: String) async -> UpdateStepResult
    /// "Installed …. Reopening…", then this app quits and the new one opens. The real one does not come back.
    func reopenApp(version: String) async -> UpdateStepResult
    /// A fresh signed update list from the server.
    func checkForUpdates() async -> UpdateStepResult
    /// The iMac that is connected and answering right now (nil: none, or its version is not known yet).
    func connectedIMac() async -> IMacInfo?
    /// The iMac version on offer for it, from the last check (nil: it is current).
    func imacOffer(for imac: IMacInfo) async -> String?
    /// Download the system, send it, wait until the iMac has installed it.
    func updateIMac(name: String, version: String) async -> IMacStepResult
    /// The iMac has the new system: not offered again before its restart, and the question "Restart now?".
    func imacFinished(name: String, version: String)
}

final class OneUpdate {
    enum Phase: Equatable { case idle, app, reopening, checking, connecting, imac, done, failed }
    private(set) var phase: Phase = .idle

    /// How long the saved note counts. After that the click is too long ago to go on from.
    static let validFor: TimeInterval = 3600
    /// After the app opens again: how long to wait for the iMac to answer.
    var waitForIMacSeconds = 60.0
    var clock: () -> Date = { Date() }
    /// The app's log (Updates.swift sets it); the test collects the lines.
    var note: (String) -> Void = { _ in }
    var pause: (Double) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }

    let host: UpdateHost          // (held for good: the app's one Updater owns this and lives as long as the app)
    let store: UpdateStore
    init(host: UpdateHost, store: UpdateStore) { self.host = host; self.store = store }

    // MARK: step 1 (and step 2 when the app needs no update)

    /// The button. Everything the user sees goes through host.show.
    func run(_ plan: UpdatePlan) async {
        if let v = plan.app {
            phase = .app
            host.show(step: plan.line(for: .app), text: L("Downloading %@…", "Revive Display \(v)"), busy: true, failed: false)
            if case .failed(let why) = await host.installApp(version: v) {
                // the iMac is not touched, and nothing is left to resume
                store.clearPending()
                var t = L("Couldn't update. %@", why)
                if plan.imac != nil { t += "\n" + L("%@ was not changed.", plan.imacName) }
                end(.failed, t)
                return
            }
            if let iv = plan.imac {
                store.savePending(PendingIMacUpdate(appVersion: v, imacVersion: iv, imacName: plan.imacName, started: clock()))
            }
            phase = .reopening
            if case .failed(let why) = await host.reopenApp(version: v) {
                store.clearPending()
                end(.failed, L("Couldn't update. %@", why))
            }
            return          // the real host never comes back: the next copy of the app goes on (resume)
        }
        if let v = plan.imac { await imacStep(name: plan.imacName, version: v, step: plan.line(for: .imac), before: nil) }
    }

    // MARK: after the app opened again

    /// At the start of the new app: the saved note, if it is still good. It is taken out first: one try, so a quit or a
    /// crash never repeats it by itself (the user clicks Update again).
    func takePending() -> PendingIMacUpdate? {
        let m = store.loadPending()
        store.clearPending()
        guard let m else { return nil }
        let age = clock().timeIntervalSince(m.started)
        if age < 0 || age > Self.validFor { note("updates: the iMac step saved \(Int(age)) s ago is too old: dropped"); return nil }
        if UpdateVersion.isNewer(m.appVersion, than: host.runningVersion) {
            note("updates: the iMac step is for app \(m.appVersion), this is \(host.runningVersion): dropped"); return nil
        }
        return m
    }

    /// Step 2 after the relaunch: fresh list, wait for the iMac, update it. Same menu, same words.
    func resume(_ m: PendingIMacUpdate) async {
        let updated = L("Updated to Revive Display %@.", host.runningVersion)
        let step = updated + "\n" + L("Step 2 of 2: %@", m.imacName)
        phase = .checking
        host.show(step: step, text: L("Checking for updates…"), busy: true, failed: false)
        if case .failed(let why) = await host.checkForUpdates() {
            end(.failed, updated + "\n" + L("Couldn't check for updates. %@", why)); return
        }
        phase = .connecting
        host.show(step: step, text: L("Connecting to %@…", m.imacName), busy: true, failed: false)
        guard let imac = await waitForIMac() else {
            end(.failed, updated + "\n" + L("%@ couldn't be reached. When it is connected, open Updates and update it there.", m.imacName))
            return
        }
        guard let offer = await host.imacOffer(for: imac) else {
            end(.done, updated + "\n" + L("Everything is up to date.")); return        // it has the system already
        }
        guard offer == m.imacVersion else {
            // another version than the one the user saw: not installed on the old click. The menu offers it.
            note("updates: the iMac offer is now \(offer), the click was for \(m.imacVersion): not installed")
            end(.done, updated); return
        }
        await imacStep(name: imac.name, version: offer, step: step, before: updated)
    }

    private func waitForIMac() async -> IMacInfo? {
        let tries = max(1, Int(waitForIMacSeconds / 0.5))
        for n in 0..<tries {
            if let imac = await host.connectedIMac() { return imac }
            if n < tries - 1 { await pause(0.5) }
        }
        return nil
    }

    // MARK: the iMac

    private func imacStep(name: String, version: String, step: String?, before: String?) async {
        func lines(_ s: String) -> String { before.map { $0 + "\n" + s } ?? s }
        phase = .imac
        host.show(step: step, text: L("Connecting to %@…", name), busy: true, failed: false)
        switch await host.updateIMac(name: name, version: version) {
        case .updated(let v):
            end(.done, lines(L("%@ has Revive Display %@. Restart it to use it.", name, v)))
            host.imacFinished(name: name, version: v)
        case .alreadyCurrent:
            end(.done, lines(before == nil ? L("You have the latest version.") : L("Everything is up to date.")))
        case .failed(let text):
            end(.failed, lines(text))
        }
    }

    private func end(_ p: Phase, _ text: String) {
        phase = p
        host.show(step: nil, text: text, busy: false, failed: p == .failed)
    }
}
