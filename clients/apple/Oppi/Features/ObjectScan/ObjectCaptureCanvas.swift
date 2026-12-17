#if !targetEnvironment(macCatalyst)
import RealityKit
import SwiftUI
import UIKit

// Apple ships Object Capture (`ObjectCaptureSession`, `ObjectCaptureView`) in
// RealityKit's SwiftUI overlay, so everything that touches the session lives
// in this one framework-leaf file; the scan screen (`ObjectScanViewController`)
// is UIKit and reads the plain values below.

/// One scan from first frame to built model, after Apple's "Scanning objects
/// using Object Capture" sample in object mode: detect, capture one or more
/// passes, then reconstruct at `.reduced` detail (the only level iOS builds).
/// The folder goes with whoever ends the scan: the result on success, removed
/// here on cancel or failure.
@MainActor
@Observable
final class ObjectScanModel {
    enum Outcome {
        case scanned(ObjectScanResult)
        case cancelled
        case failed(String)
    }

    enum Phase: Equatable {
        case capturing
        /// Building the model; `fraction` runs 0 to 1.
        case reconstructing(fraction: Double)
        case ended
    }

    let folder: ObjectScanFolder
    private(set) var phase = Phase.capturing
    /// The guided capture; nil once it hands its photos to the reconstruction.
    private(set) var captureSession: ObjectCaptureSession?
    /// Cancel was tapped; the scan ends once the running session stops.
    private(set) var isCancelling = false

    @ObservationIgnored private var photogrammetry: PhotogrammetrySession?
    @ObservationIgnored private var stateTask: Task<Void, Never>?
    @ObservationIgnored private let onFinish: (Outcome) -> Void

    init(folder: ObjectScanFolder, onFinish: @escaping (Outcome) -> Void) {
        self.folder = folder
        self.onFinish = onFinish
    }

    func start() {
        guard phase == .capturing, captureSession == nil else { return }
        let session = ObjectCaptureSession()
        var configuration = ObjectCaptureSession.Configuration()
        configuration.checkpointDirectory = folder.checkpoint
        session.start(imagesDirectory: folder.images, configuration: configuration)
        captureSession = session
        // Holds the model until the capture ends (`finish` cancels this
        // task), so a scan whose screen closed still removes its folder.
        stateTask = Task {
            for await state in session.stateUpdates {
                self.captureStateChanged(state)
            }
        }
    }

    /// The bottom button: Continue (start detecting), then Start Capture.
    func advance() {
        guard let session = captureSession else { return }
        switch session.state {
        case .ready:
            if !session.startDetecting() {
                finish(.failed(String(localized: "Oppi couldn't start looking for the object.")))
            }
        case .detecting:
            session.startCapturing()
        default:
            break
        }
    }

    func resetDetection() {
        captureSession?.resetDetection()
    }

    /// Another pass from a lower angle, or of the side the object rested on.
    func scanAnotherSide(flipped: Bool) {
        if flipped {
            captureSession?.beginNewScanPassAfterFlip()
        } else {
            captureSession?.beginNewScanPass()
        }
    }

    /// No more passes: the session saves its photos, then the model is built.
    func finishCapture() {
        captureSession?.finish()
    }

    func cancel() {
        guard phase != .ended, !isCancelling else { return }
        isCancelling = true
        if case .reconstructing = phase {
            // `processingCancelled` ends the scan once the session stops
            // writing; a session not made yet sees `isCancelling` first.
            photogrammetry?.cancel()
        } else if let captureSession, captureSession.state != .initializing {
            // The state turns to failed(cancelled), which ends the scan.
            captureSession.cancel()
        } else {
            finish(.cancelled)
        }
    }

    private func captureStateChanged(_ state: ObjectCaptureSession.CaptureState) {
        switch state {
        case .completed:
            // The sample releases the capture before reconstructing: both
            // sessions hold large buffers.
            stateTask?.cancel()
            stateTask = nil
            captureSession = nil
            if isCancelling {
                finish(.cancelled)
            } else {
                reconstruct()
            }
        case .failed(let error):
            if isCancelling || Self.isCancellation(error) {
                finish(.cancelled)
            } else {
                finish(.failed(Self.message(for: error)))
            }
        default:
            break
        }
    }

    private static func isCancellation(_ error: any Error) -> Bool {
        if case .cancelled? = error as? ObjectCaptureSession.Error { return true }
        return false
    }

    private func reconstruct() {
        phase = .reconstructing(fraction: 0)
        let folder = folder
        let fileName = ObjectScanText.fileName(for: .now)
        let modelURL = folder.model.appending(path: fileName, directoryHint: .notDirectory)
        Task { [weak self] in
            do {
                let session = try PhotogrammetrySession(
                    input: folder.images,
                    configuration: PhotogrammetrySession.Configuration(checkpointDirectory: folder.checkpoint)
                )
                guard let self else {
                    folder.remove()
                    return
                }
                guard !isCancelling else {
                    finish(.cancelled)
                    return
                }
                photogrammetry = session
                try session.process(requests: [.modelFile(url: modelURL, detail: .reduced)])
                outputs: for try await output in session.outputs {
                    switch output {
                    case .requestProgress(_, let fraction):
                        phase = .reconstructing(fraction: fraction)
                    case .requestError(_, let error):
                        throw error
                    case .processingCancelled:
                        photogrammetry = nil
                        finish(.cancelled)
                        return
                    case .processingComplete:
                        break outputs
                    default:
                        break
                    }
                }
                photogrammetry = nil
                guard !isCancelling else {
                    finish(.cancelled)
                    return
                }
                // The size the 3D viewer's header shows for the same file.
                let size = try await Model3DLoader.load(fileURL: modelURL).info.size
                guard !isCancelling else {
                    finish(.cancelled)
                    return
                }
                guard size.x > 0, size.y > 0, size.z > 0 else {
                    throw ObjectScanError.emptyModel
                }
                finish(.scanned(ObjectScanResult(
                    modelURL: modelURL,
                    note: ObjectScanText.note(fileName: fileName, sizeMillimetres: size),
                    folder: folder
                )))
            } catch {
                guard let self else {
                    folder.remove()
                    return
                }
                photogrammetry?.cancel()
                photogrammetry = nil
                finish(isCancelling ? .cancelled : .failed(Self.message(for: error)))
            }
        }
    }

    /// Ends the scan once: the folder stays with a scanned result and is
    /// removed otherwise.
    func finish(_ outcome: Outcome) {
        guard phase != .ended else { return }
        phase = .ended
        stateTask?.cancel()
        stateTask = nil
        captureSession = nil
        if case .scanned = outcome {} else {
            folder.remove()
        }
        onFinish(outcome)
    }
}

private enum ObjectScanError: LocalizedError {
    case emptyModel

    var errorDescription: String? {
        String(localized: "The scan didn't produce a model. Try again with the object in good light.")
    }
}

extension ObjectScanModel {
    /// A LiDAR iPhone or iPad Pro.
    static var isDeviceSupported: Bool { ObjectCaptureSession.isSupported }

    /// What a failed scan tells the person. Apple's two error enums carry no
    /// description of their own, so they read as a generic error otherwise.
    static func message(for error: any Error) -> String {
        if let error = error as? ObjectCaptureSession.Error {
            switch error {
            case .directoryNotEmpty:
                return String(localized: "The scan's working folder wasn't empty. Try again.")
            case .insufficientStorage(let requiredBytes):
                return String(localized: "Not enough free space to scan. Free up \(requiredBytes.formatted(.byteCount(style: .file))) and try again.")
            case .cancelled:
                return String(localized: "The scan was cancelled.")
            case .sensorFailed:
                return String(localized: "The camera or depth sensor stopped working. Try again.")
            case .trackingFailed:
                return String(localized: "The scan lost its position. Move slowly, keep the object in view and in good light, and try again.")
            @unknown default:
                return error.localizedDescription
            }
        }
        if let error = error as? PhotogrammetrySession.Error {
            switch error {
            case .invalidImages:
                return String(localized: "The photos couldn't be turned into a model. Try again with the object in good light.")
            case .invalidOutput:
                return String(localized: "Oppi couldn't save the 3D model.")
            case .insufficientStorage(let requiredBytes):
                return String(localized: "Not enough free space to build the model. Free up \(requiredBytes.formatted(.byteCount(style: .file))) and try again.")
            @unknown default:
                return error.localizedDescription
            }
        }
        return error.localizedDescription
    }

    /// Where the guided capture is, for the screen's words and buttons.
    enum CaptureStep: Equatable {
        case starting
        /// Aim at the object; Continue starts detecting it.
        case ready
        /// The box is around the object; Start Capture begins the pass.
        case detecting
        case capturing
        /// A pass is done: scan another side or finish.
        case passComplete
        /// The session is saving its photos.
        case saving
    }

    /// nil when no capture runs (before it starts, while reconstructing, after it fails).
    var captureStep: CaptureStep? {
        guard let session = captureSession else { return nil }
        switch session.state {
        case .initializing: return .starting
        case .ready: return .ready
        case .detecting: return .detecting
        case .capturing: return session.userCompletedScanPass ? .passComplete : .capturing
        case .finishing, .completed: return .saving
        case .failed: return nil
        @unknown default: return nil
        }
    }

    /// Apple's capture feedback, in the sample's words: one line at a time,
    /// the one that most blocks capturing first.
    var feedbackMessage: String? {
        guard let feedback = captureSession?.feedback else { return nil }
        return Self.feedbackPriority.first(where: feedback.contains).flatMap(Self.message(for:))
    }

    /// Light and losing the object stop a capture; pace and distance spoil
    /// it; the last two are advice.
    private static let feedbackPriority: [ObjectCaptureSession.Feedback] = [
        .environmentTooDark, .environmentLowLight, .objectNotDetected, .outOfFieldOfView,
        .movingTooFast, .objectTooClose, .objectTooFar, .objectNotFlippable, .overCapturing,
    ]

    /// The running capture's identity, so the screen mounts one view per session.
    var captureID: ObjectIdentifier? {
        captureSession.map(ObjectIdentifier.init)
    }

    /// Apple's capture view for the running session.
    func makeCaptureView() -> UIViewController? {
        captureSession.map(ObjectCaptureCanvasHost.init(session:))
    }

    private static func message(for feedback: ObjectCaptureSession.Feedback) -> String? {
        switch feedback {
        case .objectTooClose: String(localized: "Move farther away")
        case .objectTooFar: String(localized: "Move closer")
        case .movingTooFast: String(localized: "Move slower")
        case .environmentLowLight: String(localized: "More light needed")
        case .environmentTooDark: String(localized: "Too dark to scan")
        case .outOfFieldOfView: String(localized: "Aim at the object")
        case .objectNotFlippable: String(localized: "This object may not flip well")
        case .overCapturing: String(localized: "Enough photos here: keep moving around")
        case .objectNotDetected: String(localized: "Object not detected")
        @unknown default: nil
        }
    }
}

/// RealityKit's guided capture view as UIKit, which draws Apple's reticle,
/// bounding box, and capture dial. This file's one `UIHostingController`
/// (allowed by `scripts/uikit-structure-guard.ts`); it takes the session only.
@MainActor
private final class ObjectCaptureCanvasHost: UIHostingController<ObjectCaptureView<EmptyView>> {
    init(session: ObjectCaptureSession) {
        super.init(rootView: ObjectCaptureView(session: session))
        view.backgroundColor = .black
    }

    @available(*, unavailable)
    required init?(coder aDecoder: NSCoder) {
        return nil
    }
}
#endif
