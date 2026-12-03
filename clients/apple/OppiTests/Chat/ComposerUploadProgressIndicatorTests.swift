import Testing
import UIKit
@testable import Oppi

/// While a send uploads its attachments, each attachment shows one progress
/// indicator, on the attachment itself, and the composer shows no second one.
@Suite("Composer upload progress indicator")
@MainActor
struct ComposerUploadProgressIndicatorTests {
    private static func photo(_ id: String) -> PendingAttachment {
        let thumbnail = UIGraphicsImageRenderer(size: CGSize(width: 76, height: 76)).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 76, height: 76))
        }
        return PendingAttachment(
            id: id,
            source: .image,
            displayName: "\(id).jpg",
            thumbnail: thumbnail,
            imageAttachment: nil,
            localFileData: nil,
            localMimeType: "image/jpeg"
        )
    }

    private static func video(_ id: String) -> PendingAttachment {
        .localFile(
            name: "\(id).mp4",
            fileURL: URL(fileURLWithPath: "/tmp/\(id).mp4"),
            mimeType: "video/mp4",
            sizeBytes: 1_000,
            id: id
        )
    }

    /// Every on-screen view that shows progress: rings, bars, and running spinners.
    /// The Send button's busy state covers the whole send, not the upload, so it
    /// does not count.
    private static func visibleProgressIndicators(in view: UIView) -> [UIView] {
        guard !view.isHidden, view.alpha > 0, view.accessibilityIdentifier != "chat.send" else { return [] }
        let isIndicator = view is ProgressRingGlyph
            || view is UIProgressView
            || (view as? UIActivityIndicatorView)?.isAnimating == true
        return (isIndicator ? [view] : []) + view.subviews.flatMap(visibleProgressIndicators)
    }

    enum Kind: CaseIterable { case photo, file }

    @Test(arguments: Kind.allCases)
    func anUploadingAttachmentShowsOneProgressIndicator(_ kind: Kind) throws {
        let attachment = switch kind {
        case .photo: Self.photo("a")
        case .file: Self.video("a")
        }
        var batch = AttachmentUploadBatch([(id: "a", name: attachment.displayName, totalBytes: 1_000)])
        batch.apply(AttachmentUploadProgress(
            attachmentId: "a",
            name: attachment.displayName,
            sentBytes: 480,
            totalBytes: 1_000,
            phase: .uploading
        ))
        var content = ComposerBarContent.testDefault()
        content.pendingAttachments = [attachment]
        content.isSending = true
        content.sendProgressText = batch.statusLine
        content.attachmentUploads = ComposerAttachmentUploads(batch: batch, onCancel: {}, onRetry: {})
        let screen = ComposerOwnerTestScreen(content: content)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = screen
        window.makeKeyAndVisible()
        defer { hideTestWindow(window); window.rootViewController = nil }
        screen.view.layoutIfNeeded()
        screen.composer.updatePropertiesIfNeeded()
        screen.view.layoutIfNeeded()

        let indicators = Self.visibleProgressIndicators(in: screen.composer.view)
        #expect(indicators.count == 1)
        // The one indicator sits on the attachment, not on the batch line.
        let tile = sequence(first: try #require(indicators.first), next: \.superview).first { view in
            view.accessibilityIdentifier?.hasPrefix("chat.attachment.") == true
        }
        #expect(tile != nil)
    }
}
