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
        engine.forceDisarm()
    }

    func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }
    func update(lid: Bool, ac: Bool, _ s: Double) { engine.update(lidClosed: lid, onAC: ac, now: at(s)) }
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
}

@Test func realOutageAllowsSleepAfterGrace() {
    let h = Harness()
    h.update(lid: true, ac: true, 0)
    h.update(lid: true, ac: false, 20)
    h.evaluate(49.9)
    #expect(h.flag, "29.9s into outage: still armed")
    h.evaluate(50)
    #expect(!h.flag, "30s into outage: disarmed")
    h.evaluate(80)
    #expect(!h.flag, "later on battery: stays disarmed")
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

@Test func sleepNowSuppressesTemporarily() {
    let h = Harness()
    h.update(lid: true, ac: true, 0)
    h.engine.suppress(for: 15, now: h.at(1))
    #expect(!h.flag, "sleep now: disarmed")
    h.evaluate(5)
    #expect(!h.flag, "during suppression: stays disarmed")
    h.evaluate(17)
    #expect(h.flag, "after suppression (woken, still docked): armed")
}
