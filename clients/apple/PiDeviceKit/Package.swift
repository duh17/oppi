// swift-tools-version: 6.0
import PackageDescription

// Runs Pi (pi-durable, pi-ai, pi-schema) inside JavaScriptCore on the device, with no server.
// Linked into the Oppi app for the built-in "This iPhone" host. The JS bundle is built by scripts/build-bundle.ts
// from server/node_modules and checked in with its lock (bundle.lock).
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
            resources: [
                .copy("Resources/pi-device.js"),
                .copy("Resources/codemode-worker.js"),
                .copy("Resources/quickjs.wasm"),
                .copy("Resources/anthropic-models.json"),
                .copy("Resources/openai-models.json"),
                .copy("Resources/openrouter-models.json"),
            ],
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
