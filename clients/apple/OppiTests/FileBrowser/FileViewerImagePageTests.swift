import Accessibility
import Foundation
import ImageIO
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import Oppi

/// A picture's file is the zoomable viewer itself, under the file viewer's bar: nothing to tap first.
@Suite("File viewer image page", .serialized)
@MainActor
struct FileViewerImagePageTests {
    @Test func aPictureIsTheZoomableViewerAtOnce() async throws {
        let shown = try await Shown(makePNG(12, 12))
        defer { shown.close() }
        let picture = try await shown.picture()

        #expect(shown.navigation.presentedViewController == nil)
        #expect(picture.view.frame == shown.viewer.view.bounds, "it fills the page")
        #expect(shown.viewer.navigationItem.title == "shot.png")
        #expect(shown.items.map(\.accessibilityIdentifier) == ["fileViewer.share"], "no button to choose a reader's buttons")
        #expect(shown.menu.map(\.title) == ["Save to Photos"])
        #expect(picture.floatingAnnotateButtonForTesting?.window != nil)
        #expect(picture.navigationItem.leftBarButtonItem == nil, "the file viewer has Back")

        let element = try #require(shown.view("imageViewer.picture"))
        #expect(element.isAccessibilityElement && element.accessibilityLabel?.isEmpty == false)
        #expect(element.accessibilityTraits.isSuperset(of: [.image, .supportsZoom]))
        let scroll = try #require(element.superview as? UIScrollView)
        #expect(element.accessibilityZoomIn(at: .zero))
        #expect(await waitForMainActorCondition { scroll.zoomScale > 1 })
    }

    /// Fitted, a very long picture is a thread: a double tap fills the width, and it zooms further.
    @Test func aVeryLongPictureZoomsToTheWidthAndFurther() async throws {
        let shown = try await Shown(makePNG(100, 6_000))
        defer { shown.close() }
        let picture = try await shown.picture()
        let scroll = try #require(shown.view("imageViewer.picture")?.superview as? UIScrollView)
        let fitted = scroll.bounds.height / 60
        picture.debugToggleZoomForTesting(at: CGPoint(x: scroll.bounds.midX, y: scroll.bounds.midY))
        #expect(abs(fitted * scroll.zoomScale - scroll.bounds.width) < 1)
        #expect(scroll.maximumZoomScale >= scroll.zoomScale * 2)
    }

    @Test func anSVGIsDrawnInTheSameViewer() async throws {
        let svg = Data(#"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 8 8"><rect width="8" height="8"/></svg>"#.utf8)
        let shown = try await Shown(svg, name: "leaf.svg", type: "image/svg+xml")
        defer { shown.close() }
        #expect(await shown.shows(FullScreenImageDataPreviewViewController.self))
        #expect(shown.navigation.presentedViewController == nil)
        #expect(shown.view("imageViewer.drawing")?.isAccessibilityElement == true)
        #expect(shown.items.map(\.accessibilityIdentifier) == ["fileViewer.share"])
    }

    /// A version in Git keeps its card, which a tap opens.
    @Test func aPictureDiffKeepsItsCard() async throws {
        let shown = try await Shown(makePNG(12, 12))
        defer { shown.close() }
        let diff = NonTextDiffPreviewViewController(
            configuration: .init(
                workspaceId: "ws-image", path: "images/shot.png", sides: [.init(title: "After", revision: nil)],
                serverId: "srv-image-diff"
            ),
            services: .init(apiClient: makeTestURLProtocolClient(host: "file-viewer-image.test"))
        )
        shown.navigation.pushViewController(diff, animated: false)
        func card(_ view: UIView) -> Bool { view is DataImagePreviewView || view.subviews.contains(where: card) }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            shown.window.layoutIfNeeded()
            return card(diff.view)
        })
        #expect(diff.viewer?.children.contains { $0 is FullScreenImageViewController } == false)
        #expect(diff.viewer?.shownPicture == nil)
    }

    @Test func whatIsNoPictureSaysSo() async throws {
        let shown = try await Shown(Data("leaf".utf8), name: "leaf.xyz.png", type: "image/png")
        defer { shown.close() }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            shown.window.layoutIfNeeded()
            return !shown.viewer.children.contains { $0 is FullScreenImageViewController } && !shown.items.isEmpty
        })
    }

    @Test func aPictureSwipedDownLeavesOnlyWhenItsScreenIsOverAnother() async throws {
        for placement in Shown.Placement.allCases {
            let shown = try await Shown(makePNG(12, 12), placement: placement)
            defer { shown.close() }
            _ = try await shown.picture()
            var backs = 0
            shown.viewer.onBackNavigation = { backs += 1 }
            shown.viewer.mountedDownSwipe?.handleNavigationSwipeEnded(
                translation: CGSize(width: 0, height: 180),
                in: shown.viewer.view
            )
            #expect(backs == (placement == .pushed ? 1 : 0), "\(placement)")
        }
    }

    @Test(arguments: [false, true])
    func aPagesPictureFindsItsChatWhenAnnotateIsTapped(svg: Bool) async throws {
        ComposerCanvasActiveDestination.resetForTesting()
        defer { ComposerCanvasActiveDestination.resetForTesting() }
        let data = svg
            ? Data(#"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 8 8"><rect width="8" height="8"/></svg>"#.utf8)
            : try makePNG(12, 12)
        let shown = try await Shown(data, name: svg ? "leaf.svg" : "shot.png", type: svg ? "image/svg+xml" : "image/png")
        defer { shown.close() }
        _ = try await shown.pageController()

        ComposerCanvasActiveDestination.push(ComposerCanvasDestination(sessionId: "late-chat") { _, _ in true })

        let host = try await shown.annotateHost()
        #expect(host.destinationSessionIdForTesting == "late-chat")
    }

    @Test func aPagesPictureKeepsTheOpenersOwnDestinationFirst() async throws {
        ComposerCanvasActiveDestination.resetForTesting()
        defer { ComposerCanvasActiveDestination.resetForTesting() }
        let explicit = ComposerCanvasDestination(sessionId: "opener-chat") { _, _ in true }
        let shown = try await Shown(makePNG(12, 12), addToChatDestination: explicit)
        defer { shown.close() }
        _ = try await shown.pageController()

        ComposerCanvasActiveDestination.push(ComposerCanvasDestination(sessionId: "later-chat") { _, _ in true })

        let host = try await shown.annotateHost()
        #expect(host.destinationSessionIdForTesting == "opener-chat")
    }

    @Test func savingALargePictureSavesTheOriginalBytes() async throws {
        let original = try makePNG(17_000, 1)
        let shown = try await Shown(original, name: "huge.png")
        defer { shown.close() }
        _ = try await shown.picture()
        let save = try #require(shown.menu.first { $0.title == "Save to Photos" } as? UIAction)
        var saved: PhotoLibrarySaver.Request?
        let previous = PhotoLibrarySaver.captureForTesting
        PhotoLibrarySaver.captureForTesting = { saved = $0 }
        defer { PhotoLibrarySaver.captureForTesting = previous }
        save.performWithSender(nil, target: nil)
        guard case .imageData(let data, _) = saved else {
            Issue.record("Save to Photos saved the reduced picture, not the file's bytes")
            return
        }
        #expect(data == original)
    }

    @Test func aGIFRespectsTheAnimateImagesSetting() throws {
        let gif = try makeGIF()
        defer { AnimatedImagesPlaybackSetting.overrideForTesting = nil }

        AnimatedImagesPlaybackSetting.overrideForTesting = true
        let animating = FullScreenImageDataPreviewViewController(
            data: gif, mimeType: "image/gif", title: "anim.gif", presentationMode: .page
        )
        animating.loadViewIfNeeded()
        #expect(animating.previewDataURLForTesting?.hasPrefix("data:image/gif;base64,") == true)

        AnimatedImagesPlaybackSetting.overrideForTesting = false
        let still = FullScreenImageDataPreviewViewController(
            data: gif, mimeType: "image/gif", title: "anim.gif", presentationMode: .page
        )
        still.loadViewIfNeeded()
        #expect(still.previewDataURLForTesting?.hasPrefix("data:image/png;base64,") == true,
                "a GIF showed its animation with Animate Images off")

        // A change while the page is open follows the setting.
        NotificationCenter.default.post(
            name: AccessibilitySettings.animatedImagesEnabledDidChangeNotification,
            object: nil
        )
        #expect(animating.previewDataURLForTesting?.hasPrefix("data:image/png;base64,") == true)
    }

    @MainActor
    private final class Shown {
        enum Placement: CaseIterable {
            case pushed, navigationRoot, embeddedRoot
        }
        let viewer: FileViewerViewController
        let navigation: UINavigationController
        let window: UIWindow
        private let routes: TestURLProtocol.RouteScope

        init(
            _ data: Data,
            name: String = "shot.png",
            type: String = "image/png",
            placement: Placement = .pushed,
            addToChatDestination: ComposerCanvasDestination? = nil
        ) async throws {
            routes = TestURLProtocol.routeScope(mockPageRoutes { request in
                guard request.url?.path == "/files/current" else { return nil }
                return try mockBinaryResponse(status: 200, contentType: type, body: data, for: request)
            })
            viewer = FileViewerViewController(
                configuration: .init(
                    workspaceId: "ws-image", serverId: "srv-image-\(UUID().uuidString)",
                    filePath: "images/\(name)", fileName: name, chromeMode: .pushed,
                    addToChatDestination: addToChatDestination
                ),
                services: .init(apiClient: makeTestURLProtocolClient(host: "file-viewer-image.test"))
            )
            switch placement {
            case .pushed:
                navigation = UINavigationController(rootViewController: UIViewController())
                navigation.pushViewController(viewer, animated: false)
            case .navigationRoot:
                navigation = UINavigationController(rootViewController: viewer)
            case .embeddedRoot:
                let container = UIViewController()
                navigation = UINavigationController(rootViewController: container)
                container.loadViewIfNeeded()
                container.addChild(viewer)
                viewer.view.frame = container.view.bounds
                viewer.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                container.view.addSubview(viewer.view)
                viewer.didMove(toParent: container)
            }
            window = makeSceneWindow()
            window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            window.rootViewController = navigation
            window.makeKeyAndVisible()
        }

        func shows<Page: UIViewController>(_: Page.Type) async -> Bool {
            await waitForMainActorCondition(timeout: .seconds(5)) {
                self.window.layoutIfNeeded()
                return self.viewer.children.contains { $0 is Page }
            }
        }

        func picture() async throws -> FullScreenImageViewController {
            #expect(await shows(FullScreenImageViewController.self))
            viewer.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            return try #require(viewer.children.lazy.compactMap { $0 as? FullScreenImageViewController }.first)
        }

        func drawing() async throws -> FullScreenImageDataPreviewViewController {
            #expect(await shows(FullScreenImageDataPreviewViewController.self))
            viewer.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            return try #require(viewer.children.lazy.compactMap { $0 as? FullScreenImageDataPreviewViewController }.first)
        }

        func pageController() async throws -> UIViewController {
            let mounted = await waitForMainActorCondition(timeout: .seconds(5)) {
                self.window.layoutIfNeeded()
                return self.viewer.children.contains {
                    $0 is FullScreenImageViewController || $0 is FullScreenImageDataPreviewViewController
                }
            }
            #expect(mounted)
            viewer.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            if let still = viewer.children.lazy.compactMap({ $0 as? FullScreenImageViewController }).first {
                return still
            }
            return try #require(viewer.children.lazy.compactMap { $0 as? FullScreenImageDataPreviewViewController }.first)
        }

        func annotateHost() async throws -> PaperMarkupCanvasHostController {
            let page = try await pageController()
            if let still = page as? FullScreenImageViewController {
                return still.makeAnnotateHostForTesting()
            }
            return try #require(page as? FullScreenImageDataPreviewViewController).makeAnnotateHostForTesting()
        }

        var items: [UIBarButtonItem] { viewer.navigationItem.rightBarButtonItems ?? [] }
        var menu: [UIMenuElement] {
            viewer.bar.overflow == nil ? [] : viewer.bar.reader.overflowElements().flatMap { ($0 as? UIMenu)?.children ?? [$0] }
        }

        func view(_ identifier: String) -> UIView? {
            func find(_ view: UIView) -> UIView? {
                view.accessibilityIdentifier == identifier ? view : view.subviews.lazy.compactMap(find).first
            }
            return find(viewer.view)
        }

        func close() {
            hideTestWindow(window)
            window.rootViewController = nil
            routes.end()
        }
    }
}

private func makePNG(_ width: CGFloat, _ height: CGFloat) throws -> Data {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).pngData { context in
        UIColor.systemBlue.setFill()
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    }
}

@MainActor
private func makeGIF() throws -> Data {
    let output = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(
        output, UTType.gif.identifier as CFString, 2, nil
    ))
    CGImageDestinationSetProperties(destination, [
        kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0],
    ] as CFDictionary)
    let frameProperties = [
        kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.1],
    ] as CFDictionary
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    for color in [UIColor.systemRed, UIColor.systemGreen] {
        let frame = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16), format: format).image { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        }
        CGImageDestinationAddImage(destination, try #require(frame.cgImage), frameProperties)
    }
    #expect(CGImageDestinationFinalize(destination))
    return output as Data
}
