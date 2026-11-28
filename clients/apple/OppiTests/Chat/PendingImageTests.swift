import ImageIO
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import Oppi

@Suite("PendingImage")
@MainActor
struct PendingImageTests {
    @Test func imageUploadKeepsFullResolution() throws {
        let image = makeImage(width: 2_400, height: 1_600)

        let pending = PendingImage.from(image)
        let data = try #require(Data(base64Encoded: pending.attachment.data))
        let decoded = try #require(UIImage(data: data))

        #expect(pending.attachment.mimeType == "image/jpeg")
        #expect(Int(decoded.size.width.rounded()) == 2_400)
        #expect(Int(decoded.size.height.rounded()) == 1_600)
    }

    @Test func pickedJPEGDataPassesThroughWithoutReencoding() throws {
        let image = makeImage(width: 320, height: 180)
        let originalData = try #require(image.jpegData(compressionQuality: 0.73))

        let pending = PendingImage.from(data: originalData, mimeType: "image/jpeg", image: image)
        let uploadedData = try #require(Data(base64Encoded: pending.attachment.data))

        #expect(pending.attachment.mimeType == "image/jpeg")
        #expect(uploadedData == originalData)
    }

    @Test func uploadAttachmentWithoutAutoResizePreservesOriginalData() throws {
        let image = makeImage(width: 2_400, height: 1_600)
        let pending = PendingImage.from(image)

        let upload = PendingImage.uploadAttachment(from: pending.attachment, autoResize: false)

        #expect(upload == pending.attachment)
    }

    @Test func uploadAttachmentWithAutoResizeLeavesSmallImageUntouched() throws {
        let image = makeImage(width: 320, height: 180)
        let originalData = try #require(image.jpegData(compressionQuality: 0.73))
        let attachment = ImageAttachment(
            data: originalData.base64EncodedString(),
            mimeType: "image/jpeg"
        )

        let upload = PendingImage.uploadAttachment(from: attachment, autoResize: true)

        #expect(upload == attachment)
    }

    @Test func uploadAttachmentWithAutoResizeDownsamplesLargeImage() throws {
        let image = makeImage(width: 2_400, height: 1_600)
        let pending = PendingImage.from(image)

        let upload = PendingImage.uploadAttachment(from: pending.attachment, autoResize: true)
        let data = try #require(Data(base64Encoded: upload.data))
        let decoded = try #require(UIImage(data: data))
        let cgImage = try #require(decoded.cgImage)

        #expect(upload.data != pending.attachment.data)
        #expect(max(cgImage.width, cgImage.height) == 2_000)
        #expect(upload.mimeType == "image/png" || upload.mimeType == "image/jpeg")
    }

    // A camera photo: landscape pixels tagged EXIF orientation 6 (`.right`),
    // displayed as a 1,800×2,400 portrait with blue on top, orange below.
    @Test func orientedPortraitPhotoKeepsItsShapeInThumbnailAndAutoResize() throws {
        let jpeg = try makeOrientedPortraitJPEG()
        let image = try #require(UIImage(data: jpeg))
        #expect(image.imageOrientation == .right)

        let pending = PendingImage.from(data: jpeg, mimeType: "image/jpeg", image: image)
        #expect(displayedPixels(of: pending.thumbnail) == CGSize(width: 84, height: 112))

        let upload = PendingImage.uploadAttachment(from: pending.attachment, autoResize: true)
        let data = try #require(Data(base64Encoded: upload.data))
        let uploaded = try #require(UIImage(data: data))
        #expect(displayedPixels(of: uploaded) == CGSize(width: 1_500, height: 2_000))
        #expect(try isBlue(at: CGPoint(x: 750, y: 200), in: uploaded))
        #expect(try !isBlue(at: CGPoint(x: 750, y: 1_800), in: uploaded))
    }

    @Test func orientedPortraitPhotoKeepsItsShapeInCanvasCopy() throws {
        let image = try #require(UIImage(data: try makeOrientedPortraitJPEG()))

        let copied = PaperMarkupCanvasSession.copiedImage(from: image)
        let pixels = try #require(copied.cgImage)

        #expect(copied.imageOrientation == .up)
        #expect(pixels.width == 1_500)
        #expect(pixels.height == 2_000)
        #expect(try isBlue(at: CGPoint(x: 750, y: 200), in: copied))
        #expect(try !isBlue(at: CGPoint(x: 750, y: 1_800), in: copied))
    }

    private func makeOrientedPortraitJPEG() throws -> Data {
        let raw = try #require(makeImage(width: 2_400, height: 1_800, leading: .blue, trailing: .orange).cgImage)
        let data = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        )
        let properties = [kCGImagePropertyOrientation: CGImagePropertyOrientation.right.rawValue] as CFDictionary
        CGImageDestinationAddImage(destination, raw, properties)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// `UIImage.size` already applies the orientation.
    private func displayedPixels(of image: UIImage) -> CGSize {
        CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
    }

    /// Whether the displayed pixel at `point` (UIKit coordinates, orientation applied) is blue.
    private func isBlue(at point: CGPoint, in image: UIImage) throws -> Bool {
        var pixel = [UInt8](repeating: 0, count: 4)
        try pixel.withUnsafeMutableBytes { buffer in
            let context = try #require(CGContext(
                data: buffer.baseAddress,
                width: 1,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.translateBy(x: 0, y: 1)
            context.scaleBy(x: 1, y: -1)
            UIGraphicsPushContext(context)
            image.draw(at: CGPoint(x: -point.x, y: -point.y))
            UIGraphicsPopContext()
        }
        return pixel[2] > 200 && pixel[0] < 60
    }

    private func makeImage(
        width: CGFloat,
        height: CGFloat,
        leading: UIColor = .systemBlue,
        trailing: UIColor = .systemOrange
    ) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        return renderer.image { context in
            leading.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            trailing.setFill()
            context.fill(CGRect(x: width / 2, y: 0, width: width / 2, height: height))
        }
    }
}
