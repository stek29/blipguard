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
//   io.github.stek29.blipguard.helper              normal mode (launchd, root)
//   io.github.stek29.blipguard.helper --dry-run    watch lid/power and print decisions, never touch the flag

let helperVersion = 1
let args = CommandLine.arguments
let dryRun = args.contains("--dry-run")
let logger = Logger(subsystem: "io.github.stek29.blipguard", category: "helper")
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
    engine.update(lidClosed: readLidClosed(), onAC: readOnAC())
}

// Start from a known state: a previous crash may have left the flag on.
if readSleepDisabled() { engine.note("found SleepDisabled=1 at startup, clearing") }
engine.forceDisarm()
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
    func sleepNow(reply: @escaping (Data) -> Void) {
        DispatchQueue.main.async {
            engine.note("sleep requested from menu")
            engine.suppress(for: 15)
            reply(currentStatus())
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                let pm = IOPMFindPowerManagement(mach_port_t(MACH_PORT_NULL))
                IOPMSleepSystem(pm)
                IOServiceClose(pm)
            }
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
        // logged-in console user; the exported commands are harmless (toggle, capped grace, sleep).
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
