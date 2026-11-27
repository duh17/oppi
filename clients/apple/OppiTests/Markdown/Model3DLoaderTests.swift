import Foundation
import RealityKit
import Testing
@testable import Oppi

/// Loads real files through `Model3DLoader`, the path every 3D viewer takes:
/// Model I/O formats through a `.usdc` into RealityKit, USD straight into it.
@Suite("3D model loader")
@MainActor
struct Model3DLoaderTests {
    @Test func binarySTLReportsItsSizeInAssumedMillimetresAndFramesToTheViewer() async throws {
        let url = try temporaryFile("bracket.stl", data: Self.binarySTL(box: SIMD3(20, 10, 5)))
        defer { try? FileManager.default.removeItem(at: url) }

        let loaded = try await Model3DLoader.load(fileURL: url)

        #expect(loaded.info.triangleCount == 12)
        #expect(loaded.info.pointCount == 0)
        #expect(loaded.info.assumesMillimetres)
        #expect(simd_distance(loaded.info.size, SIMD3(20, 10, 5)) < 1e-3)
        #expect(loaded.info.summary == "20 × 10 × 5 assumed mm · 12 triangles")
        // The entity RealityKit draws: same triangles, and framed it is centred
        // with the viewer's bounding radius, whatever unit the file used.
        #expect(Model3DLoader.triangleCount(of: loaded.entity) == 12)
        let framed = Model3DLoader.framed(loaded.entity)
        let bounds = Model3DLoader.meshBounds(of: framed).transformed(by: framed.transform.matrix)
        #expect(simd_length(bounds.center) < 1e-4)
        #expect(abs(simd_length(bounds.extents) / 2 - Model3DLoader.framingRadius) < 1e-4)
        #expect(abs(bounds.extents.x / bounds.extents.y - 2) < 1e-3)
    }

    @Test func objQuadFacesCountAsTwoTrianglesEach() async throws {
        let obj = """
        v 0 0 0
        v 40 0 0
        v 40 30 0
        v 0 30 0
        v 0 0 10
        f 1 2 3 4
        f 1 2 5
        """
        let url = try temporaryFile("panel.obj", data: Data(obj.utf8))
        defer { try? FileManager.default.removeItem(at: url) }

        let loaded = try await Model3DLoader.load(fileURL: url)

        #expect(loaded.info.triangleCount == 3)
        #expect(simd_distance(loaded.info.size, SIMD3(40, 30, 10)) < 1e-3)
        #expect(Model3DLoader.triangleCount(of: loaded.entity) == 3)
    }

    @Test func plyPointCloudDrawsAMarkerPerPoint() async throws {
        let points = (0..<50).map { index in
            "\(Float(index)) \(Float(index % 5) * 2) \(Float(index % 3))"
        }
        let ply = """
        ply
        format ascii 1.0
        element vertex \(points.count)
        property float x
        property float y
        property float z
        end_header
        \(points.joined(separator: "\n"))

        """
        let url = try temporaryFile("scan.ply", data: Data(ply.utf8))
        defer { try? FileManager.default.removeItem(at: url) }

        let loaded = try await Model3DLoader.load(fileURL: url)

        #expect(loaded.info.pointCount == 50)
        #expect(loaded.info.triangleCount == 0)
        #expect(loaded.info.summary.hasSuffix("· 50 points"))
        #expect(simd_distance(loaded.info.size, SIMD3(49, 8, 2)) < 1e-3)
        #expect(Model3DLoader.triangleCount(of: loaded.entity) == 50 * 4)
    }

    @Test func aFileModelIOCannotReadFailsTheLoad() async throws {
        let url = try temporaryFile("noise.stl", data: Data("not a mesh".utf8))
        defer { try? FileManager.default.removeItem(at: url) }

        await #expect(throws: (any Error).self) {
            _ = try await Model3DLoader.load(fileURL: url)
        }
    }

    @Test func usdTransformAnimationPlaysOnlyWhileWantedAndOnScreen() async throws {
        let url = try temporaryFile("spinner.usda", data: Data(Self.spinningCubeUSDA.utf8))
        defer { try? FileManager.default.removeItem(at: url) }

        let loaded = try await Model3DLoader.load(fileURL: url)
        // USD is metres; the info row reads millimetres, without "assumed".
        #expect(!loaded.info.assumesMillimetres)
        #expect(simd_distance(loaded.info.size, SIMD3(100, 100, 100)) < 0.5)
        #expect(loaded.info.triangleCount == 12)
        #expect(!loaded.entity.availableAnimations.isEmpty)

        // `playAnimation` needs the entity in a scene, as RealityView's `add` gives it.
        let arView = ARView(frame: CGRect(x: 0, y: 0, width: 64, height: 64), cameraMode: .nonAR, automaticallyConfigureSession: false)
        let anchor = AnchorEntity()
        anchor.addChild(loaded.entity)
        arView.scene.addAnchor(anchor)

        let playback = Model3DPlayback()
        playback.attach(to: loaded.entity)
        #expect(playback.hasAnimation)
        #expect(!playback.isPlaying, "off screen until the view says otherwise")

        playback.isOnScreen = true
        #expect(playback.isPlaying)
        playback.setWantsPlaying(false)
        #expect(!playback.isPlaying)
        playback.setWantsPlaying(true)
        #expect(playback.isPlaying)
        playback.isOnScreen = false
        #expect(!playback.isPlaying)

        playback.detach()
        #expect(!playback.hasAnimation)
    }

    @Test func aStillModelHasNoAnimationToPlay() async throws {
        let url = try temporaryFile("box.stl", data: Self.binarySTL(box: SIMD3(1, 1, 1)))
        defer { try? FileManager.default.removeItem(at: url) }

        let loaded = try await Model3DLoader.load(fileURL: url)
        let playback = Model3DPlayback()
        playback.isOnScreen = true
        playback.attach(to: loaded.entity)

        #expect(!playback.hasAnimation)
        #expect(!playback.isPlaying)
    }

    // MARK: Fixtures

    private func temporaryFile(_ name: String, data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("model3d-\(UUID().uuidString)-\(name)")
        try data.write(to: url)
        return url
    }

    /// A binary STL of an axis-aligned box from the origin to `box`: 12 triangles.
    static func binarySTL(box: SIMD3<Float>) -> Data {
        let corner = { (index: Int) -> SIMD3<Float> in
            SIMD3(index & 1 == 0 ? 0 : box.x, index & 2 == 0 ? 0 : box.y, index & 4 == 0 ? 0 : box.z)
        }
        let quads: [[Int]] = [
            [0, 2, 3, 1], [4, 5, 7, 6], [0, 1, 5, 4], [2, 6, 7, 3], [0, 4, 6, 2], [1, 3, 7, 5],
        ]
        var data = Data(count: 80)
        var count = UInt32(quads.count * 2).littleEndian
        data.append(Data(bytes: &count, count: 4))
        for quad in quads {
            for triangle in [[quad[0], quad[1], quad[2]], [quad[0], quad[2], quad[3]]] {
                var floats: [Float] = [0, 0, 0]
                for index in triangle {
                    let point = corner(index)
                    floats += [point.x, point.y, point.z]
                }
                floats.withUnsafeBytes { data.append(contentsOf: $0) }
                data.append(contentsOf: [0, 0])
            }
        }
        return data
    }

    /// A 10 cm cube spinning once over two seconds, authored as USD time samples.
    static let spinningCubeUSDA = """
    #usda 1.0
    (
        defaultPrim = "Root"
        metersPerUnit = 1
        upAxis = "Y"
        startTimeCode = 0
        endTimeCode = 48
        timeCodesPerSecond = 24
    )

    def Xform "Root"
    {
        def Xform "Spinner"
        {
            float xformOp:rotateY.timeSamples = {
                0: 0,
                48: 360,
            }
            uniform token[] xformOpOrder = ["xformOp:rotateY"]

            def Cube "Box"
            {
                double size = 0.1
            }
        }
    }
    """
}
