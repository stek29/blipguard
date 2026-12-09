import SwiftUI
import BlipGuardShared

@main
struct BlipGuardApp: App {
    @StateObject private var model = Model()

    var body: some Scene {
        MenuBarExtra {
            MenuView(model: model)
        } label: {
            Image(systemName: model.iconName)
        }
        .menuBarExtraStyle(.window)
    }
}

final class Model: ObservableObject {
    @Published var status: HelperStatus?
    @Published var helperState = HelperInstaller.state
    @Published var busy = false
    /// Last install/uninstall/login-item failure, shown in the menu.
    @Published var actionError: String?
    @Published var openAtLogin = LoginAgent.isInstalled

    private var connection: NSXPCConnection?
    private var timer: Timer?
    private var autoPrompted = false

    init() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
        // Ask to install/update the helper right away on launch, once.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.autoPromptIfNeeded() }
    }

    var iconName: String {
        guard let s = status else { return "exclamationmark.triangle" }
        if !s.enabled { return "bolt.slash" }
        if s.graceRemaining != nil { return "hourglass" }
        if s.idleReleased == true { return "moon.zzz" }
        if s.armed { return "bolt.shield.fill" }
        return "bolt.shield"
    }

    var headline: String {
        guard let s = status else {
            switch helperState {
            case .notInstalled: return "Helper not installed"
            case .outdated: return "Helper out of date"
            case .installed: return "Helper not responding"
            }
        }
        if !s.enabled { return "Protection off" }
        if let r = s.graceRemaining { return String(format: "On battery: awake for %.0fs more", r) }
        if s.armed { return "Protected: lid closed on AC" }
        if s.idleReleased == true { return "Idle: letting macOS sleep" }
        if !s.lidClosed { return "Standby: lid open" }
        return "Standby: on battery"
    }

    // MARK: Helper connection

    private func proxy() -> BlipGuardHelperProtocol? {
        if connection == nil {
            let c = NSXPCConnection(machServiceName: kHelperMachName, options: .privileged)
            c.remoteObjectInterface = NSXPCInterface(with: BlipGuardHelperProtocol.self)
            c.invalidationHandler = { [weak self] in DispatchQueue.main.async { self?.connection = nil } }
            c.interruptionHandler = { [weak self] in DispatchQueue.main.async { self?.connection = nil } }
            c.resume()
            connection = c
        }
        return connection?.remoteObjectProxyWithErrorHandler { [weak self] _ in
            DispatchQueue.main.async {
                self?.status = nil
                self?.resetConnection()
            }
        } as? BlipGuardHelperProtocol
    }

    private func resetConnection() {
        connection?.invalidate()
        connection = nil
    }

    private func handle(_ data: Data) {
        let s = try? JSONDecoder().decode(HelperStatus.self, from: data)
        DispatchQueue.main.async { self.status = s }
    }

    func refresh() { proxy()?.status(reply: handle) }
    func setEnabled(_ on: Bool) { proxy()?.setEnabled(on, reply: handle) }
    func setGrace(_ s: Int) { proxy()?.setGraceSeconds(s, reply: handle) }

    // MARK: Helper install / update / uninstall

    private func autoPromptIfNeeded() {
        helperState = HelperInstaller.state
        guard !autoPrompted, helperState != .installed else { return }
        autoPrompted = true
        installHelper()
    }

    func installHelper() { runHelperAction(HelperInstaller.install) }
    func uninstallHelper() { runHelperAction(HelperInstaller.uninstall) }

    private func runHelperAction(_ action: (@escaping (Error?) -> Void) -> Void) {
        guard !busy else { return }
        busy = true
        actionError = nil
        action { [weak self] err in
            guard let self else { return }
            self.busy = false
            self.actionError = err?.localizedDescription
            self.resetConnection()
            self.status = nil
            self.helperState = HelperInstaller.state
            self.refresh()
        }
    }

    func setOpenAtLogin(_ on: Bool) {
        do {
            try on ? LoginAgent.install() : LoginAgent.remove()
        } catch {
            actionError = "Login item: \(error.localizedDescription)"
        }
        openAtLogin = LoginAgent.isInstalled
    }
}

struct MenuView: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(model.headline).font(.headline)

            if let s = model.status {
                Text("Lid \(s.lidClosed ? "closed" : "open") · \(s.onAC ? "AC power" : "battery") · sleep \(s.armed ? "blocked" : "allowed")")
                    .font(.caption).foregroundStyle(.secondary)

                Toggle("Keep awake through charger blips", isOn: Binding(
                    get: { s.enabled }, set: { model.setEnabled($0) }))

                Stepper(value: Binding(get: { s.graceSeconds }, set: { model.setGrace($0) }),
                        in: 5...120, step: 5) {
                    Text("Grace on battery: \(s.graceSeconds)s")
                }

                Divider()
                Text("Recent events").font(.caption).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(s.events.suffix(8).reversed().enumerated()), id: \.offset) { _, line in
                        Text(line).font(.system(.caption, design: .monospaced)).lineLimit(1)
                    }
                }
            }

            helperSection

            if let e = model.actionError {
                Text(e).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }

            Divider()
            Toggle("Open at login", isOn: Binding(get: { model.openAtLogin }, set: { model.setOpenAtLogin($0) }))
            HStack {
                Text(appVersionLabel).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if model.helperState != .notInstalled {
                    Button("Uninstall Helper…") { model.uninstallHelper() }.disabled(model.busy)
                }
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding(14)
        .frame(width: 360)
    }

    @ViewBuilder private var helperSection: some View {
        switch (model.helperState, model.status == nil) {
        case (.notInstalled, _):
            Text("BlipGuard needs a small helper with admin rights to control sleep. You'll be asked for your password once.")
                .font(.caption).fixedSize(horizontal: false, vertical: true)
            Button("Install Helper…") { model.installHelper() }.disabled(model.busy)
        case (.outdated, _):
            Text("The installed helper doesn't match this version of the app.").font(.caption)
            Button("Update Helper…") { model.installHelper() }.disabled(model.busy)
        case (.installed, true):
            Text("The helper is installed but not answering.").font(.caption)
            Button("Reinstall Helper…") { model.installHelper() }.disabled(model.busy)
        case (.installed, false):
            EmptyView()
        }
    }
}

/// "BlipGuard 0.1.2", or "BlipGuard dev" for local builds without a release version.
let appVersionLabel: String = {
    let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    return "BlipGuard \(v == nil || v == "0.0.0" ? "dev" : v!)"
}()

/// "Open at login" via a per-user LaunchAgent (SMAppService login items want a signed app).
enum LoginAgent {
    static let label = "rocks.stek29.blipguard"
    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }
    static var isInstalled: Bool { FileManager.default.fileExists(atPath: plistURL.path) }

    static func install() throws {
        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": ["/usr/bin/open", "-a", Bundle.main.bundlePath],
            "RunAtLoad": true,
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: plistURL, options: .atomic)
    }

    static func remove() throws {
        if isInstalled { try FileManager.default.removeItem(at: plistURL) }
    }
}
