import Foundation

public struct Config: Codable, Equatable {
    public var enabled = true
    public var graceSeconds = 30
    public init(enabled: Bool = true, graceSeconds: Int = 30) {
        self.enabled = enabled
        self.graceSeconds = graceSeconds
    }
}

/// What macOS idle sleep looks at, sampled by the helper.
public struct IdleState: Equatable {
    /// Seconds since the last keyboard/mouse/trackpad input.
    public var userIdle: TimeInterval
    /// Inactivity after which macOS would sleep on AC (max of system and display sleep timers); 0 = never.
    public var sleepAfter: TimeInterval
    /// Some process holds an assertion that blocks idle sleep (audio, caffeinate, downloads…).
    public var sleepPrevented: Bool
    /// False during dark wakes / Power Nap maintenance (woke from sleep without graphics). Losing the
    /// display while already awake does *not* count: that's exactly the blip we protect against.
    public var fullWake: Bool

    public init(userIdle: TimeInterval, sleepAfter: TimeInterval, sleepPrevented: Bool, fullWake: Bool) {
        self.userIdle = userIdle
        self.sleepAfter = sleepAfter
        self.sleepPrevented = sleepPrevented
        self.fullWake = fullWake
    }

    /// Someone is using the Mac: never idle.
    public static let active = IdleState(userIdle: 0, sleepAfter: 0, sleepPrevented: false, fullWake: true)

    /// macOS would idle-sleep now if SleepDisabled weren't set.
    public var wouldIdleSleep: Bool { sleepAfter > 0 && userIdle >= sleepAfter && !sleepPrevented }
}

/// Decides when SleepDisabled must be held. Pure logic: inputs and the flag write are injected,
/// so tests can drive it with fake values.
///
/// Rules:
/// - Armed (SleepDisabled=1) while enabled, lid closed, on AC, fully awake, and *not* idle enough that
///   macOS would idle-sleep. Arming must be in place *before* the charger blips: once AC drops with the
///   lid closed, the kernel sleeps immediately.
/// - Idle (no input for the sleep timer and nothing holding a sleep-preventing assertion): disarm so
///   macOS idle-sleeps as usual. Dark wakes are never armed, so maintenance wakes go back to sleep.
/// - AC drops while armed: stay armed for `graceSeconds`. AC back in time: nothing happened.
///   Grace runs out: disarm and ask the host to sleep the Mac (once per outage).
/// - Lid opens or protection disabled: disarm.
/// - Never arm on battery from scratch (e.g. enabling while already on battery).
public final class Engine {
    public var config: Config
    public private(set) var lidClosed = false
    public private(set) var onAC = true
    public private(set) var armed = false
    public private(set) var graceDeadline: Date?
    public private(set) var idle = IdleState.active
    /// Disarmed because macOS should idle-sleep (lid closed, on AC).
    public private(set) var idleReleased = false
    private var graceExpired = false
    public private(set) var events: [String] = []

    private let setFlag: (Bool) -> Bool
    private let log: (String) -> Void
    /// Asks the host to call `evaluate()` again at the given time (grace expiry).
    public var scheduleWakeup: (Date) -> Void = { _ in }
    /// Called when the flag is released for idle sleep, so the host can make sure sleep actually happens.
    public var onIdleRelease: (Date) -> Void = { _ in }
    /// Called once per outage when the grace period ends on battery: the host puts the Mac to sleep.
    /// (macOS may not sleep by itself: closed-lid mode is allowed on battery with an external display.)
    public var onGraceExpired: (Date) -> Void = { _ in }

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

    public func update(lidClosed lid: Bool, onAC ac: Bool, idle newIdle: IdleState = .active, now: Date = Date()) {
        if lid != lidClosed { note(lid ? "lid closed" : "lid opened", now: now) }
        if ac != onAC { note(ac ? "AC power restored" : "AC power lost", now: now) }
        if newIdle.fullWake != idle.fullWake { note(newIdle.fullWake ? "full wake" : "dark wake", now: now) }
        lidClosed = lid
        onAC = ac
        idle = newIdle
        evaluate(now: now)
    }

    public func evaluate(now: Date = Date()) {
        var want = false
        var releaseForIdle = false
        if !config.enabled || !lidClosed {
            graceDeadline = nil
        } else if onAC {
            if let d = graceDeadline, now < d {
                let away = Double(config.graceSeconds) - d.timeIntervalSince(now)
                note(String(format: "power back after %.1fs, stayed awake", away), now: now)
            }
            graceDeadline = nil
            if !idle.fullWake {
                // Dark wake: leave sleep to macOS.
            } else if idle.wouldIdleSleep {
                releaseForIdle = true
            } else {
                want = true
            }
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
                note("grace period over, putting the Mac to sleep", now: now)
                graceExpired = true
            }
            // An expired deadline stays set, so we don't re-arm until AC returns or the lid opens.
        }
        if releaseForIdle && !idleReleased {
            note(String(format: "idle %.0fm with nothing keeping it awake, letting macOS sleep", idle.userIdle / 60), now: now)
        }
        let wasArmed = armed
        idleReleased = releaseForIdle
        apply(want, now: now)
        if releaseForIdle && wasArmed && !armed { onIdleRelease(now) }
        if graceExpired && !armed {
            graceExpired = false
            onGraceExpired(now)
        }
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
