import Foundation
import Testing
import UIKit
@testable import Oppi

/// A chat view's drawer, drawn in a real window at a phone's width.
@Suite("Chat view drawer (UIKit)")
@MainActor
struct ExtensionSurfaceDrawerLongContentTests {
    private let themeID = ThemeID.dark
    private static var windows: [UIWindow] = []

    // MARK: - Chat view

    /// A chat view's drawer is its page: the page spans the drawer's width, so only its own sheets
    /// inset it, and the open button sits at the end of the page's first header line, where it
    /// opens the page full screen. It is part of the page: scrolled, it goes with the header, and
    /// a tap on the top row's Stop or chevron reaches that row, never the drawer's button.
    @Test func aChatViewsControlsSitOnItsFirstHeaderAndNeverCoverARow() async throws {
        for window in Self.windows { window.isHidden = true }
        Self.windows.removeAll()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 1200))
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        Self.windows.append(window)
        let root = makeTestAppRoot()
        var shown: PluginScreenViewController?
        var opened: [String] = []
        var actions = ExtensionSurfaceDrawerActions(openReader: { _ in })
        actions.chatViews = ChatViewDrawerHost(
            parent: host,
            makePage: { pill, collapse in
                let page = PluginScreenViewController(
                    entry: pill.id, scope: "session:s1", page: "list", title: pill.title, root: root, onClose: collapse
                )
                page.paintsBackground = false
                shown = page
                return page
            },
            maxHeight: { _ in 320 },
            open: { opened.append($0.id) },
            opensBeside: { false }
        )
        let panel = ExtensionSurfacePanelView(placement: .aboveEditor, actions: actions)
        panel.apply(ExtensionSurfacePanelView.Content(
            surface: ExtensionSurfaceState(),
            messageQueue: nil,
            themeID: themeID,
            collapseRequestID: 0,
            chatViews: [ChatViewPill(id: "work", title: "Work", status: .init(text: "12 working", tone: "accent"))]
        ))
        panel.translatesAutoresizingMaskIntoConstraints = false
        host.view.addSubview(panel)
        NSLayoutConstraint.activate([
            panel.topAnchor.constraint(equalTo: host.view.topAnchor),
            panel.leadingAnchor.constraint(equalTo: host.view.leadingAnchor),
            panel.trailingAnchor.constraint(equalTo: host.view.trailingAnchor),
        ])
        host.view.layoutIfNeeded()
        let pill = try #require(control("extension-strip-aboveEditor-pill-view-work", in: panel) as? UIControl)
        pill.sendActions(for: .touchUpInside)
        panel.layoutIfNeeded()
        let page = try #require(shown, "the drawer did not mount the view's page")
        page.receive(.value(watch: "w", value: Self.workingPage(rows: 12)))
        let list = page.collectionView
        let settled = await waitForMainActorCondition(timeout: .seconds(3)) {
            page.setNeedsUpdateProperties()
            page.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            return list.visibleCells.count > 1 && list.contentSize.height > list.bounds.height
        }
        #expect(settled, "the page's rows did not outgrow the drawer")

        let drawer = try #require(control("extension-strip-aboveEditor-drawer-view-work", in: panel))
        let body = try #require(subviews(of: ChatViewDrawerBody.self, in: drawer).first)
        let frame = body.convert(body.bounds, to: drawer)
        #expect(abs(frame.minX) < 0.5 && abs(frame.maxX - drawer.bounds.width) < 0.5, "the page spans the drawer: \(frame)")
        // At rest the open button is on the first header line, at its end, and takes its tap. The
        // drawer has no menu and no collapse of its own: the pill collapses it.
        let working = try #require(page.dataSource?.snapshot().sectionIdentifiers.firstIndex(of: "working"))
        let header = try #require(list.supplementaryView(
            forElementKind: UICollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: working)
        ))
        let open = try #require(control("chatView.menu.fullScreen", in: drawer) as? UIButton, "the drawer has no open button")
        #expect(open.isDescendant(of: header), "the open button is on the first header line")
        let openFrame = open.convert(open.bounds, to: header)
        #expect(
            header.bounds.contains(openFrame) && header.bounds.maxX - openFrame.maxX < 40,
            "the open button ends the header: \(openFrame) in \(header.bounds)"
        )
        #expect(hit(open, in: window), "the open button takes its own tap")
        #expect(control("chatView.drawer.menu", in: drawer) == nil && control("extension-strip-aboveEditor-drawer-collapse", in: drawer) == nil)
        // Its tap opens the view's page through the chat.
        open.sendActions(for: .primaryActionTriggered)
        #expect(open.accessibilityLabel == "Open Full Screen")
        #expect(opened == ["work"])

        // Scrolled so a row's top meets the drawer's top: its Stop and chevron take their own taps.
        let rows = list.visibleCells.sorted { $0.frame.minY < $1.frame.minY }
        let target = try #require(rows.dropFirst(3).first)
        list.setContentOffset(CGPoint(x: 0, y: target.frame.minY - list.adjustedContentInset.top), animated: false)
        window.layoutIfNeeded()
        let top = try #require(
            list.visibleCells.filter { $0.frame.minY >= list.contentOffset.y + list.adjustedContentInset.top - 0.5 }
                .min { $0.frame.minY < $1.frame.minY }
        )
        for suffix in [".action", ".detail"] {
            let view = try #require(
                subviews(of: UIButton.self, in: top).first { $0.accessibilityIdentifier?.hasSuffix(suffix) == true },
                "the top row has no \(suffix) button"
            )
            #expect(hit(view, in: window), "a tap on \(view.accessibilityIdentifier ?? suffix) reaches it, not the drawer's controls")
        }
    }

    // MARK: - Helpers

    /// Whether a tap at `view`'s centre lands on `view` (or inside it).
    private func hit(_ view: UIView, in window: UIWindow) -> Bool {
        let center = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: window)
        guard let found = window.hitTest(center, with: nil) else { return false }
        return found === view || found.isDescendant(of: view)
    }

    /// A chat view's page of `rows` working children, each with Stop and a detail row.
    private static func workingPage(rows: Int) -> JSONValue {
        let now = Date().timeIntervalSince1970 * 1000
        let items: [JSONValue] = (0..<rows).map { index in
            .object([
                "kind": .string("item"), "id": .string("c\(index)"), "title": .string("child \(index)"),
                "subtitle": .string("Running bash"), "status": .object(["text": .string("Working")]),
                "since": .number(now - Double(index) * 60_000),
                "action": .object(["id": .string("stop"), "title": .string("Stop")]),
                "detail": .array([.object(["kind": .string("text"), "id": .string("c\(index).session"), "text": .string("s\(index)")])]),
            ])
        }
        return .object([
            "title": .string("Work"),
            "sections": .array([.object(["id": .string("working"), "header": .string("Working"), "rows": .array(items)])]),
        ])
    }

    private func control(_ identifier: String, in root: UIView) -> UIView? {
        ([root] + subviews(of: UIView.self, in: root)).first { $0.accessibilityIdentifier == identifier }
    }

    private func subviews<T: UIView>(of type: T.Type, in root: UIView) -> [T] {
        root.subviews.flatMap { child -> [T] in
            ((child as? T).map { [$0] } ?? []) + subviews(of: type, in: child)
        }
    }
}
