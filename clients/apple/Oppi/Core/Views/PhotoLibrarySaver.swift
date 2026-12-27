import ImageIO
import Photos
import UIKit

/// Centralized photo-library write helper for image save actions.
@MainActor
enum PhotoLibrarySaver {
    #if DEBUG
    enum Request {
        case image(UIImage)
        case imageData(Data, uniformTypeIdentifier: String?)
    }
    static var captureForTesting: ((Request) -> Void)?
    #endif

    static func save(_ image: UIImage) {
        #if DEBUG
        if let captureForTesting {
            captureForTesting(.image(image))
            return
        }
        #endif
        UIImageWriteToSavedPhotosAlbum(image, nil, nil, nil)
    }

    static func save(data: Data) {
        let typeIdentifier = CGImageSourceCreateWithData(data as CFData, nil)
            .flatMap(CGImageSourceGetType).map { $0 as String }
        #if DEBUG
        if let captureForTesting {
            captureForTesting(.imageData(data, uniformTypeIdentifier: typeIdentifier))
            return
        }
        #endif
        // Photos calls both blocks on a queue of its own, so neither may belong to the main actor.
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { @Sendable status in
            guard status == .authorized || status == .limited else { return }
            PHPhotoLibrary.shared().performChanges({ @Sendable in
                let options = PHAssetResourceCreationOptions()
                options.uniformTypeIdentifier = typeIdentifier
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: options)
            }, completionHandler: nil)
        }
    }
}
