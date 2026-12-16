// swift-tools-version: 6.0
import PackageDescription

// Runs Pi (pi-durable, pi-ai, pi-schema) inside JavaScriptCore on the device, with no server: a spike for step 2
// of on-device Pi. Not linked into the Oppi app yet. The JS bundle is built by scripts/build-bundle.ts from
// server/node_modules and checked in with its lock (bundle.lock).
// macOS is listed only so `swift test` runs on a Mac during development; the targets are iOS and Mac Catalyst.
let package = Package(
    name: "PiDeviceKit",
    platforms: [
        .iOS("26.0"),
        .macCatalyst("26.0"),
        .macOS("26.0"),
    ],
    products: [
        .library(name: "PiDeviceKit", targets: ["PiDeviceKit"]),
    ],
    targets: [
        .target(
            name: "PiDeviceKit",
            resources: [.copy("Resources/pi-device.js")],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .testTarget(
            name: "PiDeviceKitTests",
            dependencies: ["PiDeviceKit"],
            // The memory probe reads mach_task_self_, a C global Swift 6 mode refuses.
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
