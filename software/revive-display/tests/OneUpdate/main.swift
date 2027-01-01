import Foundation

// Test of UpdatesFlow.swift (the one Update button) with a fake host. Run it with ../test-one-update.sh.
// The app's own L() is replaced by one that fills in the %@ (English, as the app does when a language has no entry).
func L(_ key: String, _ args: CVarArg...) -> String { args.isEmpty ? key : String(format: key, arguments: args) }

var failures = 0, checks = 0
func check(_ ok: Bool, _ what: String, file: StaticString = #fileID, line: UInt = #line) {
    checks += 1
    if !ok { failures += 1; print("FAIL (line \(line)): \(what)") }
}
func equal<T: Equatable>(_ a: T, _ b: T, _ what: String, line: UInt = #line) {
    checks += 1
    if a != b { failures += 1; print("FAIL (line \(line)): \(what)\n   got:      \(a)\n   expected: \(b)") }
}

/// What persists when the app quits and opens again: the settings of the app (UserDefaults), as plain dictionaries.
final class MemoryStore: UpdateStore {
    var raw: [String: Any]?
    func loadPending() -> PendingIMacUpdate? { raw.flatMap(PendingIMacUpdate.init(dictionary:)) }
    func savePending(_ p: PendingIMacUpdate) { raw = p.dictionary }
    func clearPending() { raw = nil }
}

struct Shown: Equatable { var step: String?; var text: String; var busy: Bool; var failed: Bool }

/// One run of the app. A new one is made for every "launch", the way the real app starts again from nothing.
final class FakeHost: UpdateHost {
    var runningVersion: String
    /// Everything in the order it happened: what the user saw ("show …") and what was done ("do …").
    var events: [String] = []
    var shown: [Shown] = []
    // what the fake world does
    var installResult: UpdateStepResult = .ok
    var reopenResult: UpdateStepResult = .ok
    var checkResult: UpdateStepResult = .ok
    var imac: IMacInfo?                    // connected and answering (nil: none)
    var imacAppearsAfterPolls = 0          // it answers only after this many polls
    var imacOffer: String?                 // what the fresh list offers for it (nil: current)
    var imacResult: IMacStepResult = .updated("0.73")
    var polls = 0
    var restartAsked: (String, String)?
    init(version: String) { runningVersion = version }

    func show(step: String?, text: String, busy: Bool, failed: Bool) {
        shown.append(Shown(step: step, text: text, busy: busy, failed: failed)); events.append("show \(busy ? "busy" : failed ? "FAILED" : "done"): \(text.replacingOccurrences(of: "\n", with: " / "))")
    }
    func installApp(version: String) async -> UpdateStepResult { events.append("do installApp \(version)"); return installResult }
    func reopenApp(version: String) async -> UpdateStepResult { events.append("do reopenApp \(version)"); return reopenResult }
    func checkForUpdates() async -> UpdateStepResult { events.append("do check"); return checkResult }
    func connectedIMac() async -> IMacInfo? {
        polls += 1
        return polls > imacAppearsAfterPolls ? imac : nil
    }
    func imacOffer(for imac: IMacInfo) async -> String? { imacOffer }
    func updateIMac(name: String, version: String) async -> IMacStepResult { events.append("do updateIMac \(name) \(version)"); return imacResult }
    func imacFinished(name: String, version: String) { events.append("do restartQuestion \(name) \(version)"); restartAsked = (name, version) }
    var did: [String] { events.filter { $0.hasPrefix("do ") } }
}

func engine(_ host: FakeHost, _ store: MemoryStore, now: Date = Date()) -> OneUpdate {
    let e = OneUpdate(host: host, store: store)
    e.clock = { now }
    e.pause = { _ in }
    return e
}

/// What the new copy of the app does at its start: take the note, go on with step 2.
func resumeFromNote(_ e: OneUpdate) async {
    if let m = e.takePending() { await e.resume(m) } else { check(false, "there is a note to go on from") }
}

let imacName = "Studio iMac"
let both = UpdatePlan.make(appOffer: "0.66", imacOffer: "0.73", imacName: imacName, imacConnected: true)!

// MARK: versions

check(UpdateVersion.isNewer("0.66", than: "0.65"), "0.66 is newer than 0.65")
check(UpdateVersion.isNewer("0.66", than: "0.65.3b"), "0.66 is newer than a test build 0.65.3b")
check(UpdateVersion.isNewer("0.65.3b", than: "0.65"), "a test build 0.65.3b comes after 0.65")
check(!UpdateVersion.isNewer("0.65.3b", than: "0.66"), "and before 0.66 (only the numbers count, not the b)")
check(UpdateVersion.isNewer("0.73", than: "0.72.9b"), "0.73 is newer than 0.72.9b")
check(!UpdateVersion.isNewer("0.66", than: "0.66"), "same version is not newer")
check(UpdateVersion.isNewer("0.100", than: "0.99"), "numbers, not text: 0.100 is newer than 0.99")

// MARK: the plan

print("plan")
equal(both.steps, [.app, .imac], "app and iMac on offer, iMac connected: app first, then iMac")
equal(both.line(for: .app), "Step 1 of 2: Revive Display app", "step 1 line")
equal(both.line(for: .imac), "Step 2 of 2: Studio iMac", "step 2 line names the iMac")
check(!both.imacMissing, "iMac is there")
let appOnlyNoIMac = UpdatePlan.make(appOffer: "0.66", imacOffer: nil, imacName: imacName, imacConnected: false)!
equal(appOnlyNoIMac.steps, [.app], "no iMac connected: only the app")
check(appOnlyNoIMac.imacMissing, "and it says no iMac is connected")
equal(appOnlyNoIMac.line(for: .app), "No iMac is connected. Only Revive Display is updated.", "the line says so")
let noIMacOfferWhileGone = UpdatePlan.make(appOffer: "0.66", imacOffer: "0.73", imacName: imacName, imacConnected: false)!
equal(noIMacOfferWhileGone.steps, [.app], "an iMac offer is ignored when no iMac is connected")
let appOnlyCurrentIMac = UpdatePlan.make(appOffer: "0.66", imacOffer: nil, imacName: imacName, imacConnected: true)!
equal(appOnlyCurrentIMac.steps, [.app], "iMac connected and current: only the app")
check(!appOnlyCurrentIMac.imacMissing, "that is not 'no iMac'")
equal(appOnlyCurrentIMac.line(for: .app), nil, "one step, no step line")
let imacOnly = UpdatePlan.make(appOffer: nil, imacOffer: "0.73", imacName: imacName, imacConnected: true)!
equal(imacOnly.steps, [.imac], "app current, iMac older: only the iMac (a newer app with an older iMac works)")
check(UpdatePlan.make(appOffer: nil, imacOffer: "0.73", imacName: imacName, imacConnected: false) == nil, "nothing to do without an iMac")
check(UpdatePlan.make(appOffer: nil, imacOffer: nil, imacName: imacName, imacConnected: true) == nil, "nothing on offer, nothing to do")

// MARK: the note between the steps

print("note")
let p0 = PendingIMacUpdate(appVersion: "0.66", imacVersion: "0.73", imacName: imacName, started: Date(timeIntervalSince1970: 1_800_000_000))
equal(PendingIMacUpdate(dictionary: p0.dictionary), p0, "the note survives being written as settings and read back")
check(PendingIMacUpdate(dictionary: ["appVersion": "0.66"]) == nil, "an incomplete note is nothing")
check(PendingIMacUpdate(dictionary: ["appVersion": "", "imacVersion": "0.73", "imacName": "x", "started": 1.0]) == nil, "an empty version is nothing")

// MARK: 1. the happy path: click, app installs, the app opens again, the iMac follows

print("both steps, with the relaunch in between")
let store1 = MemoryStore()
let t0 = Date()
let launch1 = FakeHost(version: "0.65")
let e1 = engine(launch1, store1, now: t0)
await e1.run(both)
equal(launch1.did, ["do installApp 0.66", "do reopenApp 0.66"], "step 1 does the app and reopens it, nothing for the iMac yet")
equal(launch1.events.first ?? "", "show busy: Downloading Revive Display 0.66…", "feedback is the first thing that happens, before any work")
equal(launch1.shown.first?.step, "Step 1 of 2: Revive Display app", "the first thing shown names the step")
check(launch1.shown.allSatisfy { $0.busy }, "nothing is shown as finished while the app is going away")
check(store1.raw != nil, "the note is saved before the app quits")
equal(PendingIMacUpdate(dictionary: store1.raw ?? [:])?.imacName, imacName, "the note names the iMac")
equal(PendingIMacUpdate(dictionary: store1.raw ?? [:])?.imacVersion, "0.73", "and the version the user was shown")
equal(e1.phase, .reopening, "phase after step 1")

// the app opens again: a new process, the same settings
let launch2 = FakeHost(version: "0.66")
launch2.imac = IMacInfo(name: imacName, version: "0.72"); launch2.imacOffer = "0.73"; launch2.imacResult = .updated("0.73")
let e2 = engine(launch2, store1, now: t0.addingTimeInterval(8))
let m2 = e2.takePending()
check(m2 != nil, "the new copy finds the note")
check(store1.raw == nil, "and takes it out: one try only")
if let m2 { await e2.resume(m2) }
equal(launch2.did, ["do check", "do updateIMac Studio iMac 0.73", "do restartQuestion Studio iMac 0.73"], "step 2: fresh list, then the iMac, then the restart question")
equal(launch2.shown.first?.step, "Updated to Revive Display 0.66.\nStep 2 of 2: Studio iMac", "step 2 shows the app is done and which step this is")
equal(launch2.shown.first?.text, "Checking for updates…", "step 2 starts with the check, visibly")
check(launch2.shown.dropLast().allSatisfy { $0.busy && $0.step?.contains("Step 2 of 2") == true }, "every state on the way is busy and under the step line")
equal(launch2.shown.last, Shown(step: nil, text: "Updated to Revive Display 0.66.\nStudio iMac has Revive Display 0.73. Restart it to use it.", busy: false, failed: false), "the end names both parts")
equal(e2.phase, .done, "phase at the end")
check(e2.takePending() == nil, "nothing is left to resume")

// MARK: 2. the app update fails: stop, the iMac is not touched, try again works

print("app update fails")
let store2 = MemoryStore()
let f1 = FakeHost(version: "0.65"); f1.installResult = .failed("The update needs your Mac's password to replace the app.")
let ef1 = engine(f1, store2)
await ef1.run(both)
equal(f1.did, ["do installApp 0.66"], "the iMac is not touched and the app does not reopen")
check(store2.raw == nil, "no note is left, so nothing goes on later")
equal(f1.shown.last, Shown(step: nil, text: "Couldn't update. The update needs your Mac's password to replace the app.\nStudio iMac was not changed.", busy: false, failed: true), "it says why and that the iMac was not changed")
equal(ef1.phase, .failed, "phase")
let failedAppShown = f1.shown
// "Try Again": same click again, this time it works
f1.installResult = .ok; f1.events = []
await ef1.run(both)
equal(f1.did, ["do installApp 0.66", "do reopenApp 0.66"], "Try Again runs the whole thing again")
check(store2.raw != nil, "and now the note is there")

// an app-only click that fails says nothing about an iMac
let f1b = FakeHost(version: "0.65"); f1b.installResult = .failed("The download is damaged. Try again.")
let ef1b = engine(f1b, MemoryStore())
await ef1b.run(appOnlyNoIMac)
equal(f1b.shown.last?.text, "Couldn't update. The download is damaged. Try again.", "no iMac in the click, no sentence about it")
check(f1b.shown.last?.failed == true, "marked as failed")

// the app is installed but cannot be opened again: no note, the iMac is not touched
let f1c = FakeHost(version: "0.65"); f1c.reopenResult = .failed("The application can't be opened.")
let store2c = MemoryStore()
let ef1c = engine(f1c, store2c)
await ef1c.run(both)
check(store2c.raw == nil, "a reopen that failed leaves no note")
equal(f1c.did, ["do installApp 0.66", "do reopenApp 0.66"], "and the iMac is not touched")
check(f1c.shown.last?.failed == true && f1c.shown.last?.text.hasPrefix("Couldn't update.") == true, "it says so")

// MARK: 3. no iMac connected: only the app, and it says so

print("no iMac connected")
let store3 = MemoryStore()
let n1 = FakeHost(version: "0.65")
let en1 = engine(n1, store3)
await en1.run(appOnlyNoIMac)
equal(n1.did, ["do installApp 0.66", "do reopenApp 0.66"], "the app is updated")
equal(n1.shown.first?.step, "No iMac is connected. Only Revive Display is updated.", "and the line above says so")
check(store3.raw == nil, "no iMac step is saved, so none is started after the reopen")
let n2 = FakeHost(version: "0.66")
let en2 = engine(n2, store3)
check(en2.takePending() == nil, "after the reopen there is nothing to resume")

// MARK: 4. the iMac is current when the app has opened again

print("iMac already current")
let store4 = MemoryStore(); store4.savePending(p0.with(started: t0))
let c1 = FakeHost(version: "0.66"); c1.imac = IMacInfo(name: imacName, version: "0.73"); c1.imacOffer = nil
let ec1 = engine(c1, store4, now: t0.addingTimeInterval(10))
await resumeFromNote(ec1)
check(!c1.did.contains { $0.hasPrefix("do updateIMac") }, "step 2 is skipped")
equal(c1.shown.last, Shown(step: nil, text: "Updated to Revive Display 0.66.\nEverything is up to date.", busy: false, failed: false), "the end says everything is up to date")

// MARK: 5. the iMac does not answer after the app opened again

print("iMac does not answer")
let store5 = MemoryStore(); store5.savePending(p0.with(started: t0))
let u1 = FakeHost(version: "0.66"); u1.imac = nil
let eu1 = engine(u1, store5, now: t0.addingTimeInterval(10))
await resumeFromNote(eu1)
check(!u1.did.contains { $0.hasPrefix("do updateIMac") }, "no update is sent to an iMac that is not there")
equal(u1.polls, 120, "it waits 60 seconds (120 polls of half a second), then gives up")
equal(u1.shown.last, Shown(step: nil, text: "Updated to Revive Display 0.66.\nStudio iMac couldn't be reached. When it is connected, open Updates and update it there.", busy: false, failed: true), "it says the app is done and the iMac was not reached")
// it answers late (after 5 seconds): then it goes on
let store5b = MemoryStore(); store5b.savePending(p0.with(started: t0))
let u2 = FakeHost(version: "0.66"); u2.imac = IMacInfo(name: imacName, version: "0.72"); u2.imacOffer = "0.73"; u2.imacAppearsAfterPolls = 10
let eu2 = engine(u2, store5b, now: t0.addingTimeInterval(10))
await resumeFromNote(eu2)
check(u2.did.contains("do updateIMac Studio iMac 0.73"), "an iMac that answers after a few seconds is updated")

// MARK: 6. the iMac step fails

print("iMac step fails")
let store6 = MemoryStore(); store6.savePending(p0.with(started: t0))
let i1 = FakeHost(version: "0.66"); i1.imac = IMacInfo(name: imacName, version: "0.72"); i1.imacOffer = "0.73"
i1.imacResult = .failed("Couldn't update Studio iMac. Wrong password for Studio iMac")
let ei1 = engine(i1, store6, now: t0.addingTimeInterval(10))
await resumeFromNote(ei1)
equal(i1.shown.last, Shown(step: nil, text: "Updated to Revive Display 0.66.\nCouldn't update Studio iMac. Wrong password for Studio iMac", busy: false, failed: true), "app done, iMac failed, both said")
check(store6.raw == nil, "the note is gone: Try Again is the user's click")
check(i1.restartAsked == nil, "no restart question after a failure")
// the iMac says it has this version already
let store6b = MemoryStore(); store6b.savePending(p0.with(started: t0))
let i2 = FakeHost(version: "0.66"); i2.imac = IMacInfo(name: imacName, version: "0.72"); i2.imacOffer = "0.73"; i2.imacResult = .alreadyCurrent
let ei2 = engine(i2, store6b, now: t0.addingTimeInterval(10))
await resumeFromNote(ei2)
equal(i2.shown.last?.text, "Updated to Revive Display 0.66.\nEverything is up to date.", "the iMac had it already")
check(i2.shown.last?.failed == false, "not a failure")

// the check after the reopen fails
let store6c = MemoryStore(); store6c.savePending(p0.with(started: t0))
let i3 = FakeHost(version: "0.66"); i3.checkResult = .failed("The server answered 503.")
let ei3 = engine(i3, store6c, now: t0.addingTimeInterval(10))
await resumeFromNote(ei3)
equal(i3.shown.last, Shown(step: nil, text: "Updated to Revive Display 0.66.\nCouldn't check for updates. The server answered 503.", busy: false, failed: true), "a failed check is said, with the reason")
check(!i3.did.contains { $0.hasPrefix("do updateIMac") }, "and nothing is sent")

// a different iMac version on offer than the user saw: not installed on the old click
let store6d = MemoryStore(); store6d.savePending(p0.with(started: t0))
let i4 = FakeHost(version: "0.66"); i4.imac = IMacInfo(name: imacName, version: "0.72"); i4.imacOffer = "0.74"
let ei4 = engine(i4, store6d, now: t0.addingTimeInterval(10))
await resumeFromNote(ei4)
check(!i4.did.contains { $0.hasPrefix("do updateIMac") }, "a newer iMac version than the one on the button is left for the next click")
equal(i4.shown.last?.text, "Updated to Revive Display 0.66.", "the app part is reported")

// MARK: 7. a note that must not be acted on

print("old or wrong notes")
let s7 = MemoryStore(); s7.savePending(p0.with(started: t0))
let e7a = engine(FakeHost(version: "0.66"), s7, now: t0.addingTimeInterval(3601))
check(e7a.takePending() == nil, "a note over an hour old is dropped")
check(s7.raw == nil, "and removed")
let s7b = MemoryStore(); s7b.savePending(p0.with(started: t0))
let e7b = engine(FakeHost(version: "0.66"), s7b, now: t0.addingTimeInterval(3599))
check(e7b.takePending() != nil, "just under an hour is still good")
let s7c = MemoryStore(); s7c.savePending(p0.with(started: t0))
let e7c = engine(FakeHost(version: "0.65"), s7c, now: t0.addingTimeInterval(5))
check(e7c.takePending() == nil, "an app older than the one that was installed (the old copy opened) does nothing")
check(s7c.raw == nil, "and the note is removed")
let s7d = MemoryStore(); s7d.savePending(p0.with(started: t0))
let e7d = engine(FakeHost(version: "0.67"), s7d, now: t0.addingTimeInterval(5))
check(e7d.takePending() != nil, "an app newer than the one in the note still goes on")
let s7e = MemoryStore(); s7e.savePending(p0.with(started: t0.addingTimeInterval(600)))
let e7e = engine(FakeHost(version: "0.66"), s7e, now: t0)
check(e7e.takePending() == nil, "a note from the future (the clock was set back) is dropped")
let s7f = MemoryStore(); s7f.raw = ["appVersion": 66, "imacVersion": "0.73"]
let e7f = engine(FakeHost(version: "0.66"), s7f, now: t0)
check(e7f.takePending() == nil, "a damaged note is nothing, and is removed")
check(s7f.raw == nil, "removed")

// MARK: 8. only the iMac is older (a newer app with an older iMac works)

print("iMac only")
let m8 = FakeHost(version: "0.66"); let store8 = MemoryStore()
m8.imacResult = .updated("0.73")
let e8 = engine(m8, store8)
await e8.run(imacOnly)
equal(m8.did, ["do updateIMac Studio iMac 0.73", "do restartQuestion Studio iMac 0.73"], "only the iMac step runs, no app step, no reopen")
check(store8.raw == nil, "no note")
equal(m8.shown.first?.step, nil, "one step: no step line")
equal(m8.shown.last?.text, "Studio iMac has Revive Display 0.73. Restart it to use it.", "result")
let m8b = FakeHost(version: "0.66"); m8b.imacResult = .alreadyCurrent
let e8b = engine(m8b, MemoryStore())
await e8b.run(imacOnly)
equal(m8b.shown.last?.text, "You have the latest version.", "iMac that has it already, from a click on the iMac alone")
let m8c = FakeHost(version: "0.66"); m8c.imacResult = .failed("Couldn't update Studio iMac. Studio iMac closed the connection.")
let e8c = engine(m8c, MemoryStore())
await e8c.run(imacOnly)
check(m8c.shown.last?.failed == true, "a failed iMac update is marked failed")

// MARK: 9. every state is shown, never silent

print("never silent")
for (name, shown, ends) in [("app step", launch1.shown, false), ("resume", launch2.shown, true), ("failed app", failedAppShown, true),
                            ("iMac failed", i1.shown, true), ("no answer", u1.shown, true)] {
    check(!shown.isEmpty, "\(name): something is shown")
    check((shown.last?.busy == false) == ends, "\(name): \(ends ? "ends on a result" : "ends busy, the app quits")")
    check(shown.filter { !$0.busy }.count == (ends ? 1 : 0), "\(name): one result at the end, not several")
}

print(failures == 0 ? "OK: \(checks) checks passed" : "\(failures) of \(checks) checks FAILED")
exit(failures == 0 ? 0 : 1)

extension PendingIMacUpdate {
    func with(started: Date) -> PendingIMacUpdate { var c = self; c.started = started; return c }
}
