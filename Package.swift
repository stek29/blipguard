// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BlipGuard",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "BlipGuard", targets: ["BlipGuard"]),
        .executable(name: "blipguard-helper", targets: ["BlipGuardHelper"]),
        .plugin(name: "Bundle", targets: ["Bundle"]),
    ],
    targets: [
        // XPC protocol and status type shared by app and helper.
        .target(name: "BlipGuardShared"),
        // Decision logic: when to hold SleepDisabled. Pure, unit-tested.
        .target(name: "BlipGuardCore"),
        // Private IOKit power-management SPI declarations.
        .systemLibrary(name: "PowerSPI"),
        // Root LaunchDaemon.
        .executableTarget(name: "BlipGuardHelper", dependencies: ["BlipGuardShared", "BlipGuardCore", "PowerSPI"]),
        // Menu bar app; installs/updates the helper from its own bundle.
        .executableTarget(name: "BlipGuard", dependencies: ["BlipGuardShared"]),
        .testTarget(name: "BlipGuardCoreTests", dependencies: ["BlipGuardCore"]),
        // `swift package --allow-writing-to-package-directory bundle [--version X.Y.Z]`
        // → build/BlipGuard.app with the helper embedded.
        .plugin(
            name: "Bundle",
            capability: .command(
                intent: .custom(verb: "bundle", description: "Build BlipGuard.app with the helper embedded"),
                permissions: [.writeToPackageDirectory(reason: "Writes build/BlipGuard.app")]
            )
        ),
    ],
    swiftLanguageModes: [.v5]
)
