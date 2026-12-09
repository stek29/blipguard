import Foundation
import Testing
@testable import BlipGuardCore

/// Drives Engine through charger-blip scenarios with a fake clock and a fake SleepDisabled flag.
final class Harness {
    var flag = false
    let engine: Engine
    let t0 = Date(timeIntervalSinceReferenceDate: 0)

    init(enabled: Bool = true, grace: Int = 30) {
        var box: Harness!
        engine = Engine(config: Config(enabled: enabled, graceSeconds: grace),
                        setFlag: { box.flag = $0; return true }, log: { _ in })
        box = self
        engine.onIdleRelease = { _ in box.idleReleases += 1 }
        engine.onGraceExpired = { _ in box.forcedSleeps += 1 }
        engine.forceDisarm()
    }

    func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }
    var idleReleases = 0
    var forcedSleeps = 0

    func update(lid: Bool, ac: Bool, idle: IdleState = .active, _ s: Double) {
        engine.update(lidClosed: lid, onAC: ac, idle: idle, now: at(s))
    }
    func evaluate(_ s: Double) { engine.evaluate(now: at(s)) }
}

@Test func shortBlipStaysAwake() {
    let h = Harness()
    h.update(lid: false, ac: true, 0)
    #expect(!h.flag, "lid open on AC: not armed")
    h.update(lid: true, ac: true, 1)
    #expect(h.flag, "lid closed on AC: armed")
    h.update(lid: true, ac: false, 10)
    #expect(h.flag, "AC drops: still armed")
    #expect(abs((h.engine.graceRemaining(now: h.at(12)) ?? -1) - 28) < 0.01)
    h.update(lid: true, ac: true, 12)
    #expect(h.flag && h.engine.graceDeadline == nil, "AC back after 2s: armed, no deadline")
    #expect(h.forcedSleeps == 0, "blip: no sleep requested")
}

@Test func realOutageAllowsSleepAfterGrace() {
    let h = Harness()
    h.update(lid: true, ac: true, 0)
    h.update(lid: true, ac: false, 20)
    h.evaluate(49.9)
    #expect(h.flag, "29.9s into outage: still armed")
    h.evaluate(50)
    #expect(!h.flag, "30s into outage: disarmed")
    #expect(h.forcedSleeps == 1, "30s into outage: sleep requested")
    h.evaluate(80)
    #expect(!h.flag, "later on battery: stays disarmed")
    #expect(h.forcedSleeps == 1, "woken on battery (lid closed): no second forced sleep")
    h.update(lid: true, ac: true, 90)
    #expect(h.flag, "AC back: re-armed")
}

@Test func lidOpenDisarmsAndBatteryNeverArms() {
    let h = Harness()
    h.update(lid: true, ac: true, 0)
    h.update(lid: false, ac: true, 1)
    #expect(!h.flag, "lid opened: disarmed")
    h.update(lid: false, ac: false, 2)
    h.update(lid: true, ac: false, 3)
    #expect(!h.flag, "lid closed while on battery: not armed")
}

@Test func lidOpenedDuringGraceClearsIt() {
    let h = Harness()
    h.update(lid: true, ac: true, 0)
    h.update(lid: true, ac: false, 1)
    h.update(lid: false, ac: false, 2)
    #expect(!h.flag && h.engine.graceDeadline == nil)
    h.evaluate(40)
    #expect(h.forcedSleeps == 0, "lid opened during grace: never force sleep")
}

@Test func enableDisable() {
    let h = Harness(enabled: false)
    h.update(lid: true, ac: true, 0)
    #expect(!h.flag, "disabled: not armed")
    h.engine.config.enabled = true
    h.evaluate(1)
    #expect(h.flag, "enabled while lid closed on AC: armed")
    h.engine.config.enabled = false
    h.evaluate(2)
    #expect(!h.flag, "disabled again: disarmed")
}

// Idle sleep: macOS sleeps after 5 min without input unless an app holds a sleep-preventing assertion.
func idle(_ minutes: Double, prevented: Bool = false, fullWake: Bool = true, sleepAfterMin: Double = 5) -> IdleState {
    IdleState(userIdle: minutes * 60, sleepAfter: sleepAfterMin * 60, sleepPrevented: prevented, fullWake: fullWake)
}

@Test func idleLongEnoughReleasesForSleep() {
    let h = Harness()
    h.update(lid: true, ac: true, idle: idle(1), 0)
    #expect(h.flag, "recently active: armed")
    h.update(lid: true, ac: true, idle: idle(4.9), 1)
    #expect(h.flag, "just under the sleep timer: armed")
    h.update(lid: true, ac: true, idle: idle(5), 2)
    #expect(!h.flag && h.engine.idleReleased, "idle for the sleep timer: released")
    #expect(h.idleReleases == 1, "host asked to make sure sleep happens")
    h.update(lid: true, ac: true, idle: idle(6), 3)
    #expect(h.idleReleases == 1, "no repeated release callbacks")
    h.update(lid: true, ac: true, idle: idle(0.1), 4)
    #expect(h.flag && !h.engine.idleReleased, "input again: re-armed")
}

@Test func sleepPreventingAssertionKeepsArmed() {
    let h = Harness()
    h.update(lid: true, ac: true, idle: idle(60, prevented: true), 0)
    #expect(h.flag, "idle but an app prevents idle sleep (audio, download): armed")
    h.update(lid: true, ac: true, idle: idle(61, prevented: false), 1)
    #expect(!h.flag, "assertion gone: released")
    h.update(lid: true, ac: true, idle: idle(62, prevented: true), 2)
    #expect(h.flag, "assertion back (e.g. remote download starts): re-armed")
}

@Test func sleepNeverDisablesIdleRelease() {
    let h = Harness()
    h.update(lid: true, ac: true, idle: idle(600, sleepAfterMin: 0), 0)
    #expect(h.flag, "sleep timer = Never: always armed")
}

@Test func darkWakeIsNeverArmed() {
    let h = Harness()
    h.update(lid: true, ac: true, idle: idle(0, fullWake: false), 0)
    #expect(!h.flag, "dark wake (Power Nap): not armed, macOS sleeps again")
    #expect(h.idleReleases == 0, "no sleep nudge during dark wake")
    h.update(lid: true, ac: true, idle: idle(0, fullWake: true), 1)
    #expect(h.flag, "full wake: armed")
}

@Test func blipWhileIdleReleasedJustSleeps() {
    let h = Harness()
    h.update(lid: true, ac: true, idle: idle(10), 0)
    #expect(!h.flag)
    h.update(lid: true, ac: false, idle: idle(10), 1)
    #expect(!h.flag && h.engine.graceDeadline == nil, "already released for idle: no grace, Mac sleeps")
}
