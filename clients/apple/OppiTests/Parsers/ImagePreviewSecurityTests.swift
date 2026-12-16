import SwiftUI
import Testing
import UIKit
import WebKit

@testable import Oppi

/// The image profile's configuration, CSP and navigation tests are in
/// `SandboxWebHostTests`; these cover the full-screen viewer built on it.
@Suite("Image preview web security")
struct ImagePreviewSecurityTests {
    @MainActor
    @Test("fullscreen SVG preview gives WebKit a nonzero viewport")
    func fullscreenSVGPreviewGivesWebKitNonzeroViewport() async throws {
        let controller = FullScreenImageDataPreviewViewController(
            data: Self.svgData,
            mimeType: "image/svg+xml",
            title: "Preview"
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()

        let hasNonzeroWebView = await waitForTimelineCondition(timeoutMs: 1_400) { @MainActor in
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            return timelineAllViews(in: controller.view).contains { view in
                String(describing: type(of: view)).contains("ReviewCommentWKWebView") &&
                    view.bounds.width > 100 &&
                    view.bounds.height > 50
            }
        }

        #expect(hasNonzeroWebView, "Fullscreen SVG preview should not present a blank zero-sized WebKit view")
    }

    @MainActor
    @Test("fullscreen data image preview uses shared viewer navigation chrome")
    func fullscreenDataImagePreviewUsesSharedViewerNavigationChrome() throws {
        let palette = ThemeRuntimeState.currentThemeID().palette
        let controller = FullScreenImageDataPreviewViewController(
            data: Self.svgData,
            mimeType: "image/svg+xml",
            title: "Preview"
        )
        let navigation = UINavigationController(rootViewController: controller)

        navigation.loadViewIfNeeded()
        controller.loadViewIfNeeded()

        let doneButton = try #require(controller.navigationItem.leftBarButtonItem)
        #expect(doneButton.accessibilityLabel == "Done")
        #expect(doneButton.accessibilityIdentifier == "fullscreen-image-data.dismiss")
        #expect(doneButton.image != nil)
        #expect(Self.color(doneButton.tintColor, approximatelyEquals: palette.cyan))
        #expect(navigation.navigationBar.standardAppearance.backgroundColor == nil)
    }

    @MainActor
    @Test("fullscreen data image preview installs down-swipe dismissal on modal chrome")
    func fullscreenDataImagePreviewInstallsDownSwipeDismissalOnModalChrome() {
        let controller = FullScreenImageDataPreviewViewController(
            data: Self.svgData,
            mimeType: "image/svg+xml",
            title: "Preview"
        )

        controller.loadViewIfNeeded()

        let rootPanCount = (controller.view.gestureRecognizers ?? []).filter { $0 is UIPanGestureRecognizer }.count
        #expect(rootPanCount == 1)
    }

    @MainActor
    @Test("fullscreen SVG preview supports pinch zoom")
    func fullscreenSVGPreviewSupportsPinchZoom() throws {
        let controller = FullScreenImageDataPreviewViewController(
            data: Self.svgData,
            mimeType: "image/svg+xml",
            title: "Preview"
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()

        let scrollView = try #require(timelineAllViews(in: controller.view).compactMap { $0 as? UIScrollView }.first)
        let zoomTarget = try #require(controller.viewForZooming(in: scrollView))

        #expect(scrollView.minimumZoomScale == 1.0)
        #expect(scrollView.maximumZoomScale >= 5.0)
        #expect(zoomTarget is AnimatedImageWebContainerView)
    }

    private static func color(
        _ color: UIColor?,
        approximatelyEquals expected: UIColor,
        tolerance: CGFloat = 0.01
    ) -> Bool {
        guard let color else { return false }
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        var expectedRed: CGFloat = 0
        var expectedGreen: CGFloat = 0
        var expectedBlue: CGFloat = 0
        var expectedAlpha: CGFloat = 0
        guard color.getRed(&red, green: &green, blue: &blue, alpha: &alpha),
              expected.getRed(&expectedRed, green: &expectedGreen, blue: &expectedBlue, alpha: &expectedAlpha) else {
            return false
        }
        return abs(red - expectedRed) <= tolerance
            && abs(green - expectedGreen) <= tolerance
            && abs(blue - expectedBlue) <= tolerance
            && abs(alpha - expectedAlpha) <= tolerance
    }

    private static let svgData = Data("""
    <svg xmlns=\"http://www.w3.org/2000/svg\" width=\"320\" height=\"180\">
      <rect width=\"320\" height=\"180\" fill=\"#111827\"/>
    </svg>
    """.utf8)
}
