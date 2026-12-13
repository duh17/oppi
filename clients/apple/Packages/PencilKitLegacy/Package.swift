// swift-tools-version: 6.0
import PackageDescription

// The one place Oppi still calls a deprecated PencilKit API. The Oppi app and its extensions treat
// Swift warnings as errors; this package does not, so the deprecation stays a warning here and
// nowhere else. Delete it when PencilKit can set a live picker's ink color without `selectedTool`.
let package = Package(
    name: "PencilKitLegacy",
    platforms: [
        .iOS("26.0"),
    ],
    products: [
        .library(name: "PencilKitLegacy", targets: ["PencilKitLegacy"]),
    ],
    targets: [
        .target(name: "PencilKitLegacy"),
    ]
)
