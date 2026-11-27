import ModelIO
import RealityKit
import UIKit

/// What the viewer's info row says about a model: how big it is and how much
/// it draws. Every format gets one, so a 3D-printing part and a USDZ scene read
/// the same way.
struct Model3DInfo: Equatable, Sendable {
    /// Bounding-box extents in millimetres.
    var size: SIMD3<Float>
    /// The format carries no unit (STL, OBJ, PLY, Alembic), so file units are
    /// read as millimetres, the STL convention. USD and Reality files are metres.
    var assumesMillimetres: Bool
    var triangleCount: Int
    /// Points of a point cloud, which has no triangles; 0 for a mesh.
    var pointCount = 0

    var summary: String {
        let style = FloatingPointFormatStyle<Float>.number.precision(.fractionLength(0...1))
        let dimensions = [size.x, size.y, size.z].map { $0.formatted(style) }.joined(separator: " × ")
        let unit = assumesMillimetres ? String(localized: "assumed mm") : "mm"
        let count = pointCount > 0
            ? String(localized: "\(pointCount.formatted()) points")
            : String(localized: "\(triangleCount.formatted()) triangles")
        return "\(dimensions) \(unit) · \(count)"
    }
}

/// Loads any `FilePreviewCategory.model3D` file into one RealityKit entity.
///
/// RealityKit reads USD and Reality files itself. STL, OBJ, PLY and Alembic go
/// through Model I/O, which exports a temporary `.usdc` that RealityKit then
/// loads. Building `MeshResource`s from the `MDLMesh` buffers was measured too
/// (a 50,000-triangle STL on an iPhone 16 Pro simulator: 0.03 s against this
/// path's 0.08–0.09 s), but it drops the hierarchy and Alembic's transform
/// animation, so one path serves every Model I/O format.
@MainActor
enum Model3DLoader {
    struct Loaded {
        let entity: Entity
        let info: Model3DInfo
    }

    enum LoadError: Error {
        /// Model I/O read nothing it can draw.
        case empty
    }

    /// The bounding-sphere radius `framed` scales every model to, in metres:
    /// a 5 cm part, a 60 m building and a unit-less STL all open at the same
    /// size in front of the canvas camera, which the inspect pose's pan and
    /// zoom limits are tuned for.
    static let framingRadius: Float = 0.5

    static func load(fileURL: URL) async throws -> Loaded {
        guard ModelIOConversion.reads(fileURL) else {
            let entity = try await Entity(contentsOf: fileURL, withName: nil)
            let bounds = meshBounds(of: entity)
            return Loaded(entity: entity, info: Model3DInfo(
                size: bounds.isEmpty ? .zero : bounds.extents * 1000,
                assumesMillimetres: false,
                triangleCount: triangleCount(of: entity)
            ))
        }
        let converted = try await Task.detached(priority: .userInitiated) {
            try ModelIOConversion.convert(fileURL)
        }.value
        defer { try? FileManager.default.removeItem(at: converted.usdURL) }
        let entity = try await Entity(contentsOf: converted.usdURL, withName: nil)
        applyNeutralMaterial(to: entity)
        return Loaded(entity: entity, info: converted.info)
    }

    /// `model` inside a wrapper that centres it on the origin and scales its
    /// bounding sphere to `framingRadius`. The model keeps its own transform,
    /// so its animation still plays.
    static func framed(_ model: Entity) -> Entity {
        let wrapper = Entity()
        wrapper.name = "model3d-fit"
        wrapper.addChild(model)
        let bounds = meshBounds(of: model).transformed(by: model.transform.matrix)
        let radius = simd_length(bounds.extents) / 2
        guard !bounds.isEmpty, radius > 0 else { return wrapper }
        model.position -= bounds.center
        wrapper.scale = SIMD3(repeating: framingRadius / radius)
        return wrapper
    }

    /// Model I/O formats carry no material RealityKit can use (an OBJ's `.mtl`
    /// is a separate file), so every mesh gets the theme's neutral surface.
    private static func applyNeutralMaterial(to root: Entity) {
        let material = SimpleMaterial(
            color: ThemeRuntimeState.currentPalette().fgDim,
            roughness: 0.55,
            isMetallic: false
        )
        visitModels(in: root) { entity, model in
            var model = model
            model.materials = Array(repeating: material, count: max(1, model.materials.count))
            entity.components.set(model)
        }
    }

    /// Union of every mesh's bounds in `root`'s space. Built from mesh bounds,
    /// not `visualBounds`, which can hang a USDZ load while RealityView's
    /// `make` runs.
    static func meshBounds(of root: Entity) -> BoundingBox {
        var bounds = BoundingBox.empty
        visitModels(in: root) { entity, model in
            bounds.formUnion(model.mesh.bounds.transformed(by: entity.transformMatrix(relativeTo: root)))
        }
        return bounds
    }

    static func triangleCount(of root: Entity) -> Int {
        var total = 0
        visitModels(in: root) { _, model in
            let contents = model.mesh.contents
            var perModel: [String: Int] = [:]
            for mesh in contents.models {
                perModel[mesh.id] = mesh.parts.reduce(0) { $0 + ($1.triangleIndices?.count ?? 0) / 3 }
            }
            total += contents.instances.reduce(0) { $0 + (perModel[$1.model] ?? 0) }
        }
        return total
    }

    private static func visitModels(in entity: Entity, _ body: (Entity, ModelComponent) -> Void) {
        if let model = entity.components[ModelComponent.self] {
            body(entity, model)
        }
        for child in entity.children {
            visitModels(in: child, body)
        }
    }
}

/// STL, OBJ, PLY and Alembic to a temporary `.usdc` through Model I/O, off the
/// main actor. Model I/O also reads the bounding box and triangle count in the
/// file's own units.
enum ModelIOConversion {
    struct Converted: Sendable {
        let usdURL: URL
        let info: Model3DInfo
    }

    /// Point clouds bigger than this are thinned evenly; each kept point is a
    /// 4-triangle marker.
    static let maximumPoints = 100_000

    static func reads(_ url: URL) -> Bool {
        let kind = FileKind.detect(from: url.path)
        return [FileKind.stl, .obj, .ply, .alembic].contains(kind)
    }

    static func convert(_ url: URL) throws -> Converted {
        var asset = MDLAsset(url: url)
        let meshes = asset.childObjects(of: MDLMesh.self).compactMap { $0 as? MDLMesh }
        let vertexCount = meshes.reduce(0) { $0 + $1.vertexCount }
        let triangleCount = meshes.reduce(0) { $0 + triangles(in: $1) }
        guard vertexCount > 0 else { throw Model3DLoader.LoadError.empty }

        let box = asset.boundingBox
        let size = box.maxBounds - box.minBounds
        var info = Model3DInfo(size: size, assumesMillimetres: true, triangleCount: triangleCount)
        if triangleCount == 0 {
            // A PLY scan with vertices only: draw each point as a small marker.
            info.pointCount = vertexCount
            asset = pointCloudAsset(meshes: meshes, markerRadius: max(size.x, size.y, size.z) / 400)
        }
        // USD export needs a name on every prim; STL meshes come unnamed.
        for index in 0..<asset.count {
            nameUnnamed(asset.object(at: index), fallback: "Mesh\(index)")
        }
        let usdURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("oppi-model-\(UUID().uuidString).usdc", isDirectory: false)
        try asset.export(to: usdURL)
        return Converted(usdURL: usdURL, info: info)
    }

    private static func triangles(in mesh: MDLMesh) -> Int {
        (mesh.submeshes as? [MDLSubmesh] ?? []).reduce(0) { total, submesh in
            switch submesh.geometryType {
            case .triangles: total + submesh.indexCount / 3
            case .triangleStrips: total + max(0, submesh.indexCount - 2)
            case .quads: total + submesh.indexCount / 2
            default: total
            }
        }
    }

    private static func nameUnnamed(_ object: MDLObject, fallback: String) {
        if object.name.isEmpty { object.name = fallback }
        for (index, child) in object.children.objects.enumerated() {
            nameUnnamed(child, fallback: "\(fallback)_\(index)")
        }
    }

    /// One mesh of tetrahedra, one per point, with normals pointing out from
    /// each point so the markers shade like small beads.
    private static func pointCloudAsset(meshes: [MDLMesh], markerRadius: Float) -> MDLAsset {
        let total = meshes.reduce(0) { $0 + $1.vertexCount }
        let step = max(1, Int((Double(total) / Double(maximumPoints)).rounded(.up)))
        let corners: [SIMD3<Float>] = [
            SIMD3(1, 1, 1), SIMD3(1, -1, -1), SIMD3(-1, 1, -1), SIMD3(-1, -1, 1),
        ].map { simd_normalize($0) }
        // Outward winding for the corners above.
        let faces: [UInt32] = [0, 1, 2, 0, 3, 1, 0, 2, 3, 1, 3, 2]
        var vertices: [Float] = []
        var indices: [UInt32] = []
        vertices.reserveCapacity(total / step * 24 + 24)
        indices.reserveCapacity(total / step * 12 + 12)
        for mesh in meshes {
            guard let positions = mesh.vertexAttributeData(
                forAttributeNamed: MDLVertexAttributePosition,
                as: .float3
            ) else { continue }
            for vertex in stride(from: 0, to: mesh.vertexCount, by: step) {
                let point = positions.dataStart.advanced(by: vertex * positions.stride)
                    .assumingMemoryBound(to: Float.self)
                let center = SIMD3(point[0], point[1], point[2])
                let base = UInt32(vertices.count / 6)
                for corner in corners {
                    let position = center + corner * markerRadius
                    vertices += [position.x, position.y, position.z, corner.x, corner.y, corner.z]
                }
                indices += faces.map { base + $0 }
            }
        }
        let allocator = MDLMeshBufferDataAllocator()
        let vertexBuffer = vertices.withUnsafeBytes { allocator.newBuffer(with: Data($0), type: .vertex) }
        let indexBuffer = indices.withUnsafeBytes { allocator.newBuffer(with: Data($0), type: .index) }
        let descriptor = MDLVertexDescriptor()
        descriptor.attributes[0] = MDLVertexAttribute(
            name: MDLVertexAttributePosition, format: .float3, offset: 0, bufferIndex: 0
        )
        descriptor.attributes[1] = MDLVertexAttribute(
            name: MDLVertexAttributeNormal, format: .float3, offset: 12, bufferIndex: 0
        )
        descriptor.layouts[0] = MDLVertexBufferLayout(stride: 24)
        let submesh = MDLSubmesh(
            indexBuffer: indexBuffer,
            indexCount: indices.count,
            indexType: .uInt32,
            geometryType: .triangles,
            material: nil
        )
        let mesh = MDLMesh(
            vertexBuffer: vertexBuffer,
            vertexCount: vertices.count / 6,
            descriptor: descriptor,
            submeshes: [submesh]
        )
        mesh.name = "PointCloud"
        let asset = MDLAsset()
        asset.add(mesh)
        return asset
    }
}
