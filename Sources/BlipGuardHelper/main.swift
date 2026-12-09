import Foundation
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import os
import PowerSPI
import BlipGuardShared
import BlipGuardCore

// BlipGuard helper: runs as root (LaunchDaemon). Holds SleepDisabled while the lid is closed on AC,
// so a charger USB-PD renegotiation blip doesn't put a closed-lid Mac to sleep.
//
//   rocks.stek29.blipguard.helper              normal mode (launchd, root)
//   rocks.stek29.blipguard.helper --dry-run    watch lid/power and print decisions, never touch the flag

let helperVersion = 1
let args = CommandLine.arguments
let dryRun = args.contains("--dry-run")
let logger = Logger(subsystem: "rocks.stek29.blipguard", category: "helper")
let configURL = URL(fileURLWithPath: "/Library/Application Support/BlipGuard/config.json")
let maxGraceSeconds = 120

// MARK: - Hardware

func readSleepDisabled() -> Bool {
    guard let d = IOPMCopySystemPowerSettings() as? [String: Any] else { return false }
    return (d["SleepDisabled"] as? NSNumber)?.boolValue ?? false
}

func writeSleepDisabled(_ on: Bool) -> Bool {
    if dryRun {
        print("[dry-run] would set SleepDisabled=\(on ? 1 : 0)")
        return true
    }
    let r = IOPMSetSystemPowerSetting("SleepDisabled" as CFString, on ? kCFBooleanTrue : kCFBooleanFalse)
    if r != kIOReturnSuccess { logger.error("IOPMSetSystemPowerSetting failed: \(r, privacy: .public)") }
    return r == kIOReturnSuccess
}

let rootDomain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))

func readLidClosed() -> Bool {
    guard let v = IORegistryEntryCreateCFProperty(rootDomain, "AppleClamshellState" as CFString,
                                                  kCFAllocatorDefault, 0)?.takeRetainedValue() else { return false }
    return (v as? NSNumber)?.boolValue ?? false
}

let hidSystem = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))

// Dark-wake tracking. The graphics capability alone is not enough: it also drops while awake when a
// closed-lid Mac loses its only display (e.g. a charger blip that resets the dock). So a dark wake is
// "the system slept since we last looked, and graphics hasn't come back yet".
// Sleep is detected without power notifications: mach_absolute_time pauses during sleep,
// mach_continuous_time doesn't, so their difference grows by the time spent asleep.
let ticksPerSecond: Double = {
    var tb = mach_timebase_info_data_t()
    mach_timebase_info(&tb)
    return 1e9 * Double(tb.denom) / Double(tb.numer)
}()
var lastAsleepTicks = mach_continuous_time() &- mach_absolute_time()
var awaitingFullWake = false

/// True if the system slept since the previous call.
func sleptSinceLastCheck() -> Bool {
    let asleep = mach_continuous_time() &- mach_absolute_time()
    defer { lastAsleepTicks = asleep }
    return Double(asleep &- lastAsleepTicks) / ticksPerSecond > 1
}

/// What macOS idle sleep looks at: input idle time, the AC sleep timers, sleep-preventing assertions,
/// and whether we're in a dark wake.
func readIdleState() -> IdleState {
    let idleNs = (IORegistryEntryCreateCFProperty(hidSystem, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0)?
        .takeRetainedValue() as? NSNumber)?.doubleValue ?? 0

    var sleepAfter: TimeInterval = 0
    if let prefs = IOPMCopyActivePMPreferences() as? [String: Any],
       let ac = prefs["AC Power"] as? [String: Any] {
        let system = (ac["System Sleep Timer"] as? NSNumber)?.doubleValue ?? 0
        let display = (ac["Display Sleep Timer"] as? NSNumber)?.doubleValue ?? 0
        // macOS doesn't sleep the system while the display is still on.
        if system > 0 { sleepAfter = max(system, display) * 60 }
    }

    var prevented = false
    var status: Unmanaged<CFDictionary>?
    if IOPMCopyAssertionsStatus(&status) == kIOReturnSuccess,
       let st = status?.takeRetainedValue() as? [String: NSNumber] {
        prevented = ["PreventUserIdleSystemSleep", "PreventSystemSleep", "InternalPreventSleep"]
            .contains { (st[$0]?.intValue ?? 0) > 0 }
    }

    let caps = (IORegistryEntryCreateCFProperty(rootDomain, "System Capabilities" as CFString, kCFAllocatorDefault, 0)?
        .takeRetainedValue() as? NSNumber)?.uint32Value ?? 0xFF
    let graphics = caps & UInt32(kIOPMSystemCapabilityGraphics) != 0
    if sleptSinceLastCheck() { awaitingFullWake = true }
    if graphics { awaitingFullWake = false }
    let fullWake = !awaitingFullWake

    return IdleState(userIdle: idleNs / 1e9, sleepAfter: sleepAfter, sleepPrevented: prevented, fullWake: fullWake)
}

func readOnAC() -> Bool {
    let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
    guard let t = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return true }
    return (t as String) == "AC Power"
}

// MARK: - Config

func loadConfig() -> Config {
    guard let data = try? Data(contentsOf: configURL),
          let c = try? JSONDecoder().decode(Config.self, from: data) else { return Config() }
    return c
}

func saveConfig(_ c: Config) {
    guard !dryRun else { return }
    try? FileManager.default.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? JSONEncoder().encode(c).write(to: configURL, options: .atomic)
}

// MARK: - Engine wiring (everything runs on the main queue)

let engine = Engine(config: loadConfig(), setFlag: writeSleepDisabled) { msg in
    logger.notice("\(msg, privacy: .public)")
    if dryRun { print(msg) }
}
var graceTimer: Timer?
engine.scheduleWakeup = { date in
    graceTimer?.invalidate()
    graceTimer = Timer(fire: date.addingTimeInterval(0.05), interval: 0, repeats: false) { _ in refresh() }
    RunLoop.main.add(graceTimer!, forMode: .common)
}

func refresh() {
    engine.update(lidClosed: readLidClosed(), onAC: readOnAC(), idle: readIdleState())
}

// After releasing the flag for idle sleep, macOS should sleep on its own. If we're still running
// 30 s later (and the timer didn't just fire late after a sleep), request sleep explicitly.
var nudgeTimer: Timer?
engine.onIdleRelease = { releasedAt in
    nudgeTimer?.invalidate()
    nudgeTimer = Timer(fire: releasedAt.addingTimeInterval(30), interval: 0, repeats: false) { _ in
        refresh()
        guard Date().timeIntervalSince(releasedAt) < 45, engine.idleReleased, !engine.armed,
              engine.idle.fullWake else { return }
        engine.note("still awake 30s after release, requesting sleep")
        requestSleep()
    }
    RunLoop.main.add(nudgeTimer!, forMode: .common)
}

// Power stayed out for the whole grace period: sleep now, even if macOS would let a closed-lid Mac
// with an external display keep running on battery.
engine.onGraceExpired = { _ in requestSleep() }

/// Puts the Mac to sleep like Apple menu → Sleep. IOPMSleepSystem() is refused (kIOReturnNotPermitted)
/// without Apple-private entitlements, even for root, so go through /usr/bin/pmset, which has them.
func requestSleep() {
    if dryRun { print("[dry-run] would run pmset sleepnow"); return }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
    p.arguments = ["sleepnow"]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    p.terminationHandler = { proc in
        if proc.terminationStatus != 0 {
            DispatchQueue.main.async { engine.note("pmset sleepnow failed (exit \(proc.terminationStatus))") }
        }
    }
    do { try p.run() } catch { engine.note("could not run pmset sleepnow: \(error)") }
}

// Start from a known state: a previous crash may have left the flag on.
if readSleepDisabled() { engine.note("found SleepDisabled=1 at startup, clearing") }
engine.forceDisarm()
if dryRun {
    let i = readIdleState()
    print(String(format: "[dry-run] idle %.0fs, sleep after %.0fs, sleep prevented: %@, full wake: %@, would idle-sleep: %@",
                 i.userIdle, i.sleepAfter, "\(i.sleepPrevented)", "\(i.fullWake)", "\(i.wouldIdleSleep)"))
}
engine.note("helper v\(helperVersion) started (enabled=\(engine.config.enabled), grace=\(engine.config.graceSeconds)s)")
refresh()

// Power source changes.
if let src = IOPSNotificationCreateRunLoopSource({ _ in refresh() }, nil)?.takeRetainedValue() {
    CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode)
}

// Lid changes (IOPMrootDomain general interest messages, incl. clamshell state change).
let notifyPort = IONotificationPortCreate(kIOMainPortDefault)
IONotificationPortSetDispatchQueue(notifyPort, DispatchQueue.main)
var interestNotifier: io_object_t = 0
IOServiceAddInterestNotification(notifyPort, rootDomain, kIOGeneralInterest,
                                 { _, _, _, _ in DispatchQueue.main.async { refresh() } },
                                 nil, &interestNotifier)

// Safety net: poll in case a notification is missed (also catches wake from sleep).
let poll = Timer(timeInterval: 2, repeats: true) { _ in refresh() }
RunLoop.main.add(poll, forMode: .common)

// Clear the flag on termination (launchctl bootout sends SIGTERM).
var signalSources: [DispatchSourceSignal] = []
for sig in [SIGTERM, SIGINT, SIGHUP] {
    signal(sig, SIG_IGN)
    let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    s.setEventHandler {
        engine.forceDisarm()
        logger.notice("terminating on signal \(sig), SleepDisabled cleared")
        exit(0)
    }
    s.resume()
    signalSources.append(s)
}

// MARK: - XPC

func currentStatus() -> Data {
    let s = HelperStatus(version: helperVersion, enabled: engine.config.enabled,
                         graceSeconds: engine.config.graceSeconds, lidClosed: engine.lidClosed,
                         onAC: engine.onAC, armed: engine.armed, graceRemaining: engine.graceRemaining(),
                         idleReleased: engine.idleReleased,
                         events: engine.events)
    return (try? JSONEncoder().encode(s)) ?? Data()
}

final class Service: NSObject, BlipGuardHelperProtocol {
    func status(reply: @escaping (Data) -> Void) {
        DispatchQueue.main.async { reply(currentStatus()) }
    }
    func setEnabled(_ enabled: Bool, reply: @escaping (Data) -> Void) {
        DispatchQueue.main.async {
            if engine.config.enabled != enabled {
                engine.config.enabled = enabled
                saveConfig(engine.config)
                engine.note(enabled ? "protection enabled" : "protection disabled")
                refresh()
            }
            reply(currentStatus())
        }
    }
    func setGraceSeconds(_ seconds: Int, reply: @escaping (Data) -> Void) {
        DispatchQueue.main.async {
            let s = min(max(seconds, 1), maxGraceSeconds)
            if engine.config.graceSeconds != s {
                engine.config.graceSeconds = s
                saveConfig(engine.config)
                engine.note("grace period set to \(s)s")
            }
            reply(currentStatus())
        }
    }
}

/// UID of whoever is logged in at the console.
func consoleUID() -> uid_t? {
    var st = stat()
    return stat("/dev/console", &st) == 0 ? st.st_uid : nil
}

final class ListenerDelegate: NSObject, NSXPCListenerDelegate {
    let service = Service()
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
        // No code signing certificate, so we can't pin the calling app. Accept only root and the
        // logged-in console user; the exported commands are harmless (toggle, capped grace).
        let uid = c.effectiveUserIdentifier
        guard uid == 0 || uid == consoleUID() else {
            logger.notice("rejected XPC client uid \(uid)")
            return false
        }
        c.exportedInterface = NSXPCInterface(with: BlipGuardHelperProtocol.self)
        c.exportedObject = service
        c.resume()
        return true
    }
}

let listenerDelegate = ListenerDelegate()
if !dryRun {
    let listener = NSXPCListener(machServiceName: kHelperMachName)
    listener.delegate = listenerDelegate
    listener.resume()
}

RunLoop.main.run()
