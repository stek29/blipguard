import Foundation

public struct Config: Codable, Equatable {
    public var enabled = true
    public var graceSeconds = 30
    public init(enabled: Bool = true, graceSeconds: Int = 30) {
        self.enabled = enabled
        self.graceSeconds = graceSeconds
    }
}

/// Decides when SleepDisabled must be held. Pure logic: the flag write is injected,
/// so `--selftest` can drive it with fake inputs.
///
/// Rules:
/// - Armed (SleepDisabled=1) while enabled, lid closed, and on AC. This must be in place *before* the
///   charger blips: once AC drops with the lid closed, the kernel sleeps immediately.
/// - AC drops while armed: stay armed for `graceSeconds`. AC back in time: nothing happened.
///   Grace runs out: disarm, and the Mac sleeps as it normally would.
/// - Lid opens or protection disabled: disarm.
/// - Never arm on battery from scratch (e.g. enabling while already on battery).
public final class Engine {
    public var config: Config
    public private(set) var lidClosed = false
    public private(set) var onAC = true
    public private(set) var armed = false
    public private(set) var graceDeadline: Date?
    public private(set) var events: [String] = []
    private var suppressUntil: Date?

    private let setFlag: (Bool) -> Bool
    private let log: (String) -> Void
    /// Asks the host to call `evaluate()` again at the given time (grace expiry).
    public var scheduleWakeup: (Date) -> Void = { _ in }

    public init(config: Config, setFlag: @escaping (Bool) -> Bool, log: @escaping (String) -> Void) {
        self.config = config
        self.setFlag = setFlag
        self.log = log
    }

    private static let timeFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    public func note(_ message: String, now: Date = Date()) {
        events.append("\(Engine.timeFormat.string(from: now))  \(message)")
        if events.count > 50 { events.removeFirst(events.count - 50) }
        log(message)
    }

    public func update(lidClosed lid: Bool, onAC ac: Bool, now: Date = Date()) {
        if lid != lidClosed { note(lid ? "lid closed" : "lid opened", now: now) }
        if ac != onAC { note(ac ? "AC power restored" : "AC power lost", now: now) }
        lidClosed = lid
        onAC = ac
        evaluate(now: now)
    }

    /// Stop holding the flag for a while (used by "Sleep now").
    public func suppress(for seconds: TimeInterval, now: Date = Date()) {
        suppressUntil = now.addingTimeInterval(seconds)
        evaluate(now: now)
    }

    public func evaluate(now: Date = Date()) {
        var want = false
        if let s = suppressUntil, now < s {
            graceDeadline = nil
        } else if !config.enabled || !lidClosed {
            graceDeadline = nil
        } else if onAC {
            if let d = graceDeadline, now < d {
                let away = Double(config.graceSeconds) - d.timeIntervalSince(now)
                note(String(format: "power back after %.1fs, stayed awake", away), now: now)
            }
            graceDeadline = nil
            want = true
        } else {
            // Lid closed, on battery.
            if armed && graceDeadline == nil {
                let d = now.addingTimeInterval(TimeInterval(config.graceSeconds))
                graceDeadline = d
                note("on battery, holding awake for up to \(config.graceSeconds)s", now: now)
                scheduleWakeup(d)
            }
            if let d = graceDeadline, now < d {
                want = true
            } else if armed {
                note("grace period over, allowing sleep", now: now)
            }
            // An expired deadline stays set, so we don't re-arm until AC returns or the lid opens.
        }
        apply(want, now: now)
    }

    public func graceRemaining(now: Date = Date()) -> Double? {
        guard let d = graceDeadline, armed, !onAC else { return nil }
        return max(0, d.timeIntervalSince(now))
    }

    private func apply(_ want: Bool, now: Date) {
        guard want != armed else { return }
        if setFlag(want) {
            armed = want
            note(want ? "armed: SleepDisabled=1" : "disarmed: SleepDisabled=0", now: now)
        } else {
            note("FAILED to set SleepDisabled=\(want ? 1 : 0)", now: now)
        }
    }

    /// Forces the flag off regardless of state (startup, shutdown).
    public func forceDisarm() {
        _ = setFlag(false)
        armed = false
        graceDeadline = nil
    }
}
