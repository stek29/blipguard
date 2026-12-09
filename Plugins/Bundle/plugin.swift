import Foundation
import PackagePlugin

/// `swift package --allow-writing-to-package-directory bundle [--version 1.2.3] [--build 42]`
///
/// Builds release binaries and assembles build/BlipGuard.app:
///   Contents/MacOS/BlipGuard                                  menu bar app
///   Contents/Resources/io.github.stek29.blipguard.helper      root helper, installed by the app
///   Contents/Resources/io.github.stek29.blipguard.helper.plist  its LaunchDaemon plist
///   Contents/Resources/AppIcon.icns
@main
struct BundleCommand: CommandPlugin {
    static let bundleID = "io.github.stek29.blipguard"
    static let helperLabel = "io.github.stek29.blipguard.helper"

    func performCommand(context: PluginContext, arguments: [String]) async throws {
        var args = ArgumentExtractor(arguments)
        let version = args.extractOption(named: "version").last ?? "0.0.0"
        let buildNumber = args.extractOption(named: "build").last ?? "1"

        var params = PackageManager.BuildParameters(configuration: .release)
        params.logging = .concise
        let result = try packageManager.build(.all(includingTests: false), parameters: params)
        guard result.succeeded else {
            Diagnostics.error(result.logText)
            throw BundleError("build failed")
        }
        func executable(_ name: String) throws -> URL {
            guard let a = result.builtArtifacts.first(where: { $0.kind == .executable && $0.url.lastPathComponent == name })
            else { throw BundleError("built product \(name) not found") }
            return a.url
        }

        let fm = FileManager.default
        let root = context.package.directoryURL
        let app = root.appending(path: "build/BlipGuard.app")
        let contents = app.appending(path: "Contents")
        let macOS = contents.appending(path: "MacOS")
        let resources = contents.appending(path: "Resources")
        try? fm.removeItem(at: app)
        try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
        try fm.createDirectory(at: resources, withIntermediateDirectories: true)

        try fm.copyItem(at: executable("BlipGuard"), to: macOS.appending(path: "BlipGuard"))
        try fm.copyItem(at: executable("blipguard-helper"), to: resources.appending(path: Self.helperLabel))
        try fm.copyItem(at: root.appending(path: "Packaging/\(Self.helperLabel).plist"),
                        to: resources.appending(path: "\(Self.helperLabel).plist"))
        try fm.copyItem(at: root.appending(path: "Packaging/AppIcon.icns"), to: resources.appending(path: "AppIcon.icns"))

        let info: [String: Any] = [
            "CFBundleIdentifier": Self.bundleID,
            "CFBundleName": "BlipGuard",
            "CFBundleDisplayName": "BlipGuard",
            "CFBundleExecutable": "BlipGuard",
            "CFBundleIconFile": "AppIcon",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": version,
            "CFBundleVersion": buildNumber,
            "LSMinimumSystemVersion": "15.0",
            "LSUIElement": true,
        ]
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try plist.write(to: contents.appending(path: "Info.plist"))

        // Ad-hoc signature over the whole bundle (no certificate). Binaries are already ad-hoc signed by the linker,
        // so a failure here (e.g. plugin sandbox) is not fatal.
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", "--identifier", Self.bundleID, app.path]
        do {
            try sign.run()
            sign.waitUntilExit()
            if sign.terminationStatus != 0 { Diagnostics.warning("codesign failed; bundle left unsigned") }
        } catch {
            Diagnostics.warning("could not run codesign: \(error)")
        }

        print("Built \(app.path) (version \(version), build \(buildNumber))")
    }
}

struct BundleError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}
