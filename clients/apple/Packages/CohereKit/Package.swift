// swift-tools-version: 6.0
import PackageDescription

// Oppi's on-device Cohere Transcribe 2 engine: front end, Metal 4 encoder/decoder,
// live session, final-pass planning and word timing. Yuwp vendors the same sources
// to run the live pipeline on the server, so the floor stays macOS 14; anything that
// needs Metal 4 is marked `@available(iOS 26, macOS 26, *)`.
let package = Package(
    name: "CohereKit",
    platforms: [
        .macOS(.v14),
        .iOS("26.0"),
    ],
    products: [
        .library(name: "CohereKit", targets: ["CohereKit"]),
    ],
    targets: [
        .target(
            name: "CohereKit",
            // SwiftPM cannot pass `-std=metal4.0` to its shader processing. Consumers
            // compile these with scripts/build-metallib.sh and pass the URL to the engine.
            exclude: ["CohereDecoder.metal", "CohereEncoder.metal"],
            // Silero VAD v6 (FluidInference Core ML conversion, MIT): the live session's
            // pause decision. `CohereSileroVAD()` loads it. Notices in THIRD_PARTY_NOTICES.md.
            resources: [.copy("Resources/silero_vad.mlmodelc")],
            // Accelerate's current BLAS interface (CohereAlignmentHeads' cblas_sgemm).
            // A Swift target's cSettings are forwarded to the Clang importer.
            cSettings: [.define("ACCELERATE_NEW_LAPACK")]
        ),
        .testTarget(
            name: "CohereKitTests",
            dependencies: ["CohereKit"]
        ),
    ]
)
