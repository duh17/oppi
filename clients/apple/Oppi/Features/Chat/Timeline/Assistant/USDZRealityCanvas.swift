import Metal
import RealityKit
import SwiftUI

/// The one SwiftUI leaf of the 3D preview: RealityKit's `RealityView` is
/// SwiftUI-only, so the canvas stays SwiftUI and everything around it
/// (`USDZSceneView`'s gestures, info row, play control and accessibility, the
/// inline card's chrome, the full-screen controller) is UIKit.
///
/// Inputs are values: the file, the inspect pose the UIKit gestures edit, the
/// view's shape, and the load callbacks. `USDZSceneView` mounts
/// `USDZRealityCanvasHost` and hands it a new pose as the gestures move.
struct USDZRealityCanvas: View {
    let fileURL: URL
    let pose: USDZInspectPose
    /// Taller than wide: the camera fits the model to the width, else the height.
    let isPortrait: Bool
    /// The model is in the scene: its info and the entity whose animation plays.
    let onLoaded: (Model3DInfo, Entity) -> Void
    let onLoadFailed: () -> Void

    var body: some View {
        RealityView { content in
            // Never the AR camera: a model on a card, not in the room.
            content.camera = .virtual
            do {
                let loaded = try await Model3DLoader.load(fileURL: fileURL)
                content.add(Self.inspectionRoot(for: loaded.entity))
                // After `add`: an animation plays only on an entity in a scene.
                onLoaded(loaded.info, loaded.entity)
            } catch {
                // The canvas left the screen mid-load (`USDZSceneView` removes
                // it off screen): not a failure, it loads again when it returns.
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                onLoadFailed()
            }
        } update: { content in
            let root = content.entities.first
            pose.apply(to: root?.findEntity(named: Self.gimbalName))
            if let camera = root?.findEntity(named: Self.cameraName) as? PerspectiveCamera {
                camera.camera.fieldOfViewOrientation = isPortrait ? .horizontal : .vertical
            }
        } placeholder: {
            ProgressView()
                .tint(Color(uiColor: .themeBlue))
        }
        .realityViewCameraControls(.none)
    }

    /// A still of `model` as the canvas opens it, a square `pixels` wide over nothing, drawn with no view.
    @MainActor
    static func still(of model: Entity, pixels: Int) async throws -> CGImage {
        let root = inspectionRoot(for: model)
        let renderer = try RealityRenderer()
        renderer.entities.append(root)
        renderer.activeCamera = root.findEntity(named: cameraName)
        renderer.cameraSettings.colorBackground = .color(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0))
        renderer.cameraSettings.antialiasing = .multisample4X
        let format = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm_srgb, width: pixels, height: pixels, mipmapped: false
        )
        format.usage = [.renderTarget, .shaderRead]
        format.storageMode = .shared
        guard let texture = MTLCreateSystemDefaultDevice()?.makeTexture(descriptor: format) else { throw StillError.noTexture }
        let output = try RealityRenderer.CameraOutput(.singleProjection(colorTexture: texture))
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            do {
                try renderer.updateAndRender(deltaTime: 0, cameraOutput: output, onComplete: { _ in continuation.resume() })
            } catch {
                continuation.resume(throwing: error)
            }
        }
        let bytesPerRow = pixels * 4
        var bytes = Data(count: bytesPerRow * pixels)
        bytes.withUnsafeMutableBytes { buffer in
            guard let start = buffer.baseAddress else { return }
            texture.getBytes(start, bytesPerRow: bytesPerRow, from: MTLRegionMake2D(0, 0, pixels, pixels), mipmapLevel: 0)
        }
        guard let provider = CGDataProvider(data: bytes as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(
                  width: pixels, height: pixels, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow, space: space,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider,
                  decode: nil, shouldInterpolate: true, intent: .defaultIntent
              ) else { throw StillError.noTexture }
        return image
    }

    private enum StillError: Error {
        case noTexture
    }

    private static let gimbalName = "usdz-gimbal"
    private static let cameraName = "usdz-camera"
    private static let fieldOfView: Float = 36

    /// The model, framed to `Model3DLoader.framingRadius` at the origin, in a
    /// gimbal the inspect pose turns; a camera that fits that sphere with a
    /// margin; and a key and a fill light, because the virtual camera brings
    /// no lighting of its own and an unlit model draws black. Camera and
    /// lights sit outside the gimbal, so orbiting turns the model, not the light.
    ///
    /// Do not call `visualBounds` in `make` — it can hang USDZ loads on iOS;
    /// `framed` uses mesh bounds.
    private static func inspectionRoot(for model: Entity) -> Entity {
        let gimbal = Entity()
        gimbal.name = gimbalName
        gimbal.addChild(Model3DLoader.framed(model))
        let root = Entity()
        root.name = "usdz-root"
        root.addChild(gimbal)

        let camera = PerspectiveCamera()
        camera.name = cameraName
        camera.camera.fieldOfViewInDegrees = fieldOfView
        let halfAngle = fieldOfView / 2 * .pi / 180
        camera.position = SIMD3(0, 0, Model3DLoader.framingRadius / sin(halfAngle) * 1.08)
        root.addChild(camera)

        let key = DirectionalLight()
        key.light.intensity = 3_000
        key.look(at: .zero, from: SIMD3(-1, 1.6, 2), relativeTo: nil)
        let fill = DirectionalLight()
        fill.light.intensity = 1_200
        fill.look(at: .zero, from: SIMD3(1.8, -0.4, 1), relativeTo: nil)
        root.addChild(key)
        root.addChild(fill)
        return root
    }
}

extension USDZInspectPose {
    @MainActor
    func apply(to gimbal: Entity?) {
        guard let gimbal else { return }
        let pitchQ = simd_quatf(angle: pitch, axis: SIMD3<Float>(1, 0, 0))
        let yawQ = simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0))
        gimbal.orientation = pitchQ * yawQ
        gimbal.scale = SIMD3<Float>(repeating: zoom)
        gimbal.position = SIMD3<Float>(pan.x, pan.y, 0)
    }
}

/// The model's own animation: the first of `availableAnimations`, looping. It
/// runs only while the viewer wants it (Play) and the model is on screen
/// (`isOnScreen`); otherwise the controller is paused, so nothing animates off
/// screen or in the background.
@MainActor
final class Model3DPlayback {
    private(set) var hasAnimation = false
    /// The viewer's choice. Starts on, so an animated model plays when it shows.
    private(set) var wantsPlaying = true
    var isOnScreen = false {
        didSet { if isOnScreen != oldValue { applyState() } }
    }
    private var controller: AnimationPlaybackController?

    var isPlaying: Bool { controller?.isPlaying ?? false }

    func attach(to entity: Entity) {
        detach()
        guard let animation = entity.availableAnimations.first else { return }
        hasAnimation = true
        controller = entity.playAnimation(animation.repeat(), startsPaused: !(wantsPlaying && isOnScreen))
    }

    func detach() {
        controller?.stop()
        controller = nil
        hasAnimation = false
    }

    func setWantsPlaying(_ playing: Bool) {
        wantsPlaying = playing
        applyState()
    }

    private func applyState() {
        guard let controller else { return }
        if wantsPlaying, isOnScreen {
            controller.resume()
        } else {
            controller.pause()
        }
    }
}

/// The canvas as UIKit: `USDZSceneView` mounts this in its own view and keeps the
/// inspect gestures, which is why the canvas itself takes no touches. This file's one
/// `UIHostingController` (allowed by `scripts/uikit-structure-guard.ts`); it publishes
/// no app environment, because the canvas takes values only.
@MainActor
final class USDZRealityCanvasHost: UIHostingController<USDZRealityCanvas> {
    private let onLoaded: (Model3DInfo, Entity) -> Void
    private let onLoadFailed: () -> Void

    init(
        fileURL: URL,
        pose: USDZInspectPose,
        isPortrait: Bool,
        onLoaded: @escaping (Model3DInfo, Entity) -> Void,
        onLoadFailed: @escaping () -> Void
    ) {
        self.onLoaded = onLoaded
        self.onLoadFailed = onLoadFailed
        super.init(rootView: USDZRealityCanvas(
            fileURL: fileURL,
            pose: pose,
            isPortrait: isPortrait,
            onLoaded: onLoaded,
            onLoadFailed: onLoadFailed
        ))
    }

    @available(*, unavailable)
    required init?(coder aDecoder: NSCoder) {
        return nil
    }

    /// The gestures moved or the view changed shape: RealityKit applies the
    /// pose and the camera's fit in `update`.
    func show(fileURL: URL, pose: USDZInspectPose, isPortrait: Bool) {
        rootView = USDZRealityCanvas(
            fileURL: fileURL,
            pose: pose,
            isPortrait: isPortrait,
            onLoaded: onLoaded,
            onLoadFailed: onLoadFailed
        )
    }
}
