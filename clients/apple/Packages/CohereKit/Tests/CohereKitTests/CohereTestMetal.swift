import Foundation
import Metal
@testable import CohereKit

/// The system GPU with the alignment head kernels compiled from source: SwiftPM cannot build
/// the package's Metal 4 shaders (`scripts/build-metallib.sh` does that for app hosts).
enum CohereTestMetal {
    struct Context: @unchecked Sendable {
        let device: MTLDevice
        let library: MTLLibrary
        let commandQueue: MTLCommandQueue
    }

    static func context() throws -> Context {
        try shared.get()
    }

    private static let shared = Result<Context, Error> {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw CohereError.metalDeviceUnavailable
        }
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .appendingPathComponent("../../Sources/CohereKit/CohereAlignmentHeads.metal")
                .standardizedFileURL,
            encoding: .utf8
        )
        guard #available(macOS 26, iOS 26, *) else {
            throw CohereError.metal4Unsupported
        }
        let options = MTLCompileOptions()
        options.languageVersion = .version4_0
        let library = try device.makeLibrary(source: source, options: options)
        return Context(device: device, library: library, commandQueue: queue)
    }
}
