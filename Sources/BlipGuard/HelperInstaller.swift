import Foundation
import BlipGuardShared

/// Installs, updates and removes the root helper from the copy embedded in BlipGuard.app,
/// using the standard macOS administrator password prompt (no signing certificate needed).
enum HelperInstaller {
    enum State: Equatable {
        case notInstalled
        /// Installed binary differs from the one bundled in this app (e.g. after a rebuild).
        case outdated
        case installed
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static let label = kHelperMachName
    static let installedBinary = "/Library/PrivilegedHelperTools/\(label)"
    static let daemonPlist = "/Library/LaunchDaemons/\(label).plist"
    static let configDir = "/Library/Application Support/BlipGuard"

    static var bundledBinary: String? { Bundle.main.path(forResource: label, ofType: nil) }
    static var bundledPlist: String? { Bundle.main.path(forResource: label, ofType: "plist") }

    static var state: State {
        let fm = FileManager.default
        guard fm.fileExists(atPath: installedBinary), fm.fileExists(atPath: daemonPlist) else { return .notInstalled }
        if let b = bundledBinary, !fm.contentsEqual(atPath: b, andPath: installedBinary) { return .outdated }
        return .installed
    }

    static func install(completion: @escaping (Error?) -> Void) {
        guard let bin = bundledBinary, let plist = bundledPlist else {
            completion(Failure(message: "Helper is missing from the app bundle; rebuild with make."))
            return
        }
        let script = """
        set -e
        launchctl bootout system/\(label) 2>/dev/null || true
        install -d -m 755 -o root -g wheel /Library/PrivilegedHelperTools
        install -m 755 -o root -g wheel \(q(bin)) \(q(installedBinary))
        install -m 644 -o root -g wheel \(q(plist)) \(q(daemonPlist))
        for i in 1 2 3 4 5 6 7 8 9 10; do
          launchctl bootstrap system \(q(daemonPlist)) 2>/dev/null && break
          sleep 0.5
        done
        launchctl print system/\(label) >/dev/null
        """
        runAsAdmin(script, prompt: "BlipGuard wants to install its helper, which keeps your Mac awake through charger power blips.", completion: completion)
    }

    static func uninstall(completion: @escaping (Error?) -> Void) {
        let script = """
        launchctl bootout system/\(label) 2>/dev/null || true
        rm -f \(q(installedBinary)) \(q(daemonPlist))
        rm -rf \(q(configDir))
        pmset -a disablesleep 0
        """
        runAsAdmin(script, prompt: "BlipGuard wants to remove its helper and re-enable normal sleep.", completion: completion)
    }

    /// Runs a shell script as root via `do shell script … with administrator privileges`.
    private static func runAsAdmin(_ shell: String, prompt: String, completion: @escaping (Error?) -> Void) {
        let apple = "do shell script \(appleString(shell)) with prompt \(appleString(prompt)) with administrator privileges"
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", apple]
            let err = Pipe()
            p.standardError = err
            p.standardOutput = Pipe()
            var result: Error?
            do {
                try p.run()
                p.waitUntilExit()
                if p.terminationStatus != 0 {
                    let msg = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    result = Failure(message: msg.contains("-128") ? "Cancelled." : (msg.isEmpty ? "Failed." : msg))
                }
            } catch {
                result = error
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// Single-quotes a string for /bin/sh.
    private static func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// Double-quoted AppleScript string literal.
    private static func appleString(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}
