import Foundation
import Testing
import UIKit
@testable import Oppi

/// The pills above the composer (the strip's chat-view pills and the composer suggestion chips),
/// drawn in a real window at each width class.
@Suite("Strip pill sizing (UIKit)")
@MainActor
struct ExtensionStripPillSizingTests {
    private static var windows: [UIWindow] = []

    /// At either width a pill takes taps across at least 44 × 44 pt around its centre, through the
    /// rows it sits in. It draws taller with larger text at regular width than at compact width,
    /// and the drawer pill and the suggestion chip stay one size.
    @Test func pillsTakeA44PointTapAndDrawLargerAtRegularWidth() throws {
        var drawn: [UIUserInterfaceSizeClass: (height: CGFloat, textSize: CGFloat)] = [:]
        for sizeClass in [UIUserInterfaceSizeClass.compact, .regular] {
            let (window, root) = show(sizeClass)
            let pill = try #require(view("extension-strip-aboveEditor-pill-view-jobs", in: root))
            let chip = try #require(view("chat.composerSuggestion.0", in: root))
            for control in [pill, chip] {
                let id = control.accessibilityIdentifier ?? ""
                let center = control.convert(CGPoint(x: control.bounds.midX, y: control.bounds.midY), to: window)
                let reach = ExtensionStripPillMetrics.hitSide / 2 - 0.5
                for (dx, dy) in [(0, -reach), (0, reach), (-reach, -reach), (reach, -reach), (-reach, reach), (reach, reach)] {
                    let found = window.hitTest(CGPoint(x: center.x + dx, y: center.y + dy), with: nil)
                    #expect(
                        found.map { $0 === control || $0.isDescendant(of: control) } == true,
                        "\(sizeClass.rawValue): a tap \(dx), \(dy) from \(id)'s centre lands on \(String(describing: found))"
                    )
                }
            }
            #expect(abs(pill.bounds.height - chip.bounds.height) < 0.5, "the chip draws as tall as the drawer pill")
            let label = try #require(subviews(of: UILabel.self, in: chip).first)
            drawn[sizeClass] = (pill.bounds.height, label.font.pointSize)
            window.isHidden = true
        }
        let compact = try #require(drawn[.compact])
        let regular = try #require(drawn[.regular])
        #expect(abs(compact.height - ExtensionStripPillMetrics.visualHeight) < 0.5, "compact: \(compact.height)")
        #expect(abs(regular.height - ExtensionStripPillMetrics.regularVisualHeight) < 0.5, "regular: \(regular.height)")
        #expect(regular.textSize > compact.textSize, "regular text \(regular.textSize) vs compact \(compact.textSize)")
    }

    // MARK: - Helpers

    /// The strip with a Jobs and a Subagents pill over a row of suggestion chips, as far apart as
    /// the chat footer puts them, in a window of `sizeClass` width.
    private func show(_ sizeClass: UIUserInterfaceSizeClass) -> (UIWindow, UIView) {
        for window in Self.windows { window.isHidden = true }
        Self.windows.removeAll()
        let width: CGFloat = sizeClass == .regular ? 1024 : 390
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: width, height: 600))
        window.traitOverrides.horizontalSizeClass = sizeClass
        window.traitOverrides.preferredContentSizeCategory = .large
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        Self.windows.append(window)
        let panel = ExtensionSurfacePanelView(placement: .aboveEditor, actions: ExtensionSurfaceDrawerActions(openReader: { _ in }))
        panel.apply(ExtensionSurfacePanelView.Content(
            surface: ExtensionSurfaceState(),
            messageQueue: nil,
            themeID: .dark,
            collapseRequestID: 0,
            chatViews: [
                ChatViewPill(id: "jobs", title: "Jobs", status: .init(text: "2 running", tone: "accent")),
                ChatViewPill(id: "subagents", title: "Subagents", status: .init(text: "1 working", tone: "accent")),
            ]
        ))
        let chips = ComposerSuggestionChipsView()
        chips.apply(["Run the tests", "Show me the diff"], themeID: .dark)
        let stack = ExtensionStripPillHitBandStackView(arrangedSubviews: [panel, chips])
        stack.axis = .vertical
        stack.spacing = ChatFooterAboveView.stripToChipsSpacing(regular: sizeClass == .regular)
        stack.translatesAutoresizingMaskIntoConstraints = false
        host.view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerYAnchor.constraint(equalTo: host.view.centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: host.view.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: host.view.trailingAnchor),
        ])
        window.layoutIfNeeded()
        return (window, stack)
    }

    private func view(_ identifier: String, in root: UIView) -> UIView? {
        ([root] + subviews(of: UIView.self, in: root)).first { $0.accessibilityIdentifier == identifier }
    }

    private func subviews<T: UIView>(of type: T.Type, in root: UIView) -> [T] {
        root.subviews.flatMap { child -> [T] in
            ((child as? T).map { [$0] } ?? []) + subviews(of: type, in: child)
        }
    }
}
