import Foundation

public let kHelperMachName = "rocks.stek29.blipguard.helper"
public let kAppIdentifier = "rocks.stek29.blipguard"

/// XPC interface the root helper exports. Every reply carries a JSON-encoded `HelperStatus`.
@objc public protocol BlipGuardHelperProtocol {
    func status(reply: @escaping (Data) -> Void)
    func setEnabled(_ enabled: Bool, reply: @escaping (Data) -> Void)
    func setGraceSeconds(_ seconds: Int, reply: @escaping (Data) -> Void)
}

public struct HelperStatus: Codable {
    public var version: Int
    public var enabled: Bool
    public var graceSeconds: Int
    public var lidClosed: Bool
    public var onAC: Bool
    /// True while the helper holds SleepDisabled=1.
    public var armed: Bool
    /// Seconds left before sleep is allowed again, while on battery in the grace window.
    public var graceRemaining: Double?
    /// Not holding the flag because the Mac is idle and macOS should sleep it. Optional: older helpers omit it.
    public var idleReleased: Bool?
    public var events: [String]

    public init(version: Int, enabled: Bool, graceSeconds: Int, lidClosed: Bool, onAC: Bool,
                armed: Bool, graceRemaining: Double?, idleReleased: Bool?, events: [String]) {
        self.version = version
        self.enabled = enabled
        self.graceSeconds = graceSeconds
        self.lidClosed = lidClosed
        self.onAC = onAC
        self.armed = armed
        self.graceRemaining = graceRemaining
        self.idleReleased = idleReleased
        self.events = events
    }
}
