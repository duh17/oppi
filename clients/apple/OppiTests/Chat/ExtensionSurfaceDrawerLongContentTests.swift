import Foundation
import Testing
import UIKit
@testable import Oppi

/// A drawer whose body is taller than its cap: it scrolls, offers full screen, and a code block in
/// it offers to expand. Drawn in a real window at a phone's width.
@Suite("Composable extension surface drawer, long content (UIKit)")
@MainActor
struct ExtensionSurfaceDrawerLongContentTests {
    private let themeID = ThemeID.dark
    private static var windows: [UIWindow] = []

    private static let pillId = "extension-strip-aboveEditor-pill-surface-output"
    private static let fullScreenId = "extension.strip.fullScreen.aboveEditor"
    private static let expandId = "extension.surface.output.card.log.expand"

    // MARK: - Drawer

    @Test func aDrawerTallerThanItsCapScrollsAndOffersFullScreen() throws {
        let log = (1...40).map { "line \($0) of a long log" }.joined(separator: "\n")
        var opened: [ChatReaderPayload] = []
        let panel = try makePanel(surface(log: log), onOpen: { opened.append($0) })
        open(panel)

        let capped = try #require(subviews(of: CappedScrollView.self, in: panel).first)
        #expect(capped.overflows, "40 lines are taller than the cap")
        #expect(capped.scrollView.isScrollEnabled, "a body taller than the cap scrolls")
        #expect(capped.bounds.height <= ExtensionNativeSurfaceLayout.expandedMaxHeight + 0.5)
        let button = try #require(control(Self.fullScreenId, in: panel) as? UIControl)
        #expect(!button.isHidden, "a drawer that outgrew its cap offers full screen")

        button.sendActions(for: .touchUpInside)
        let payload = try #require(opened.first)
        guard case .extensionSurface(let reader) = payload.kind else {
            Issue.record("full screen opens the surface reader, got \(payload.kind)")
            return
        }
        #expect(reader.surface.id == "output")
        #expect(reader.title == "Output")
    }

    @Test func aDrawerThatFitsItsCapOffersNoFullScreen() throws {
        let panel = try makePanel(surface(log: "one\ntwo"), onOpen: { _ in })
        open(panel)

        let capped = try #require(subviews(of: CappedScrollView.self, in: panel).first)
        #expect(!capped.overflows)
        #expect(!capped.scrollView.isScrollEnabled)
        let button = try #require(control(Self.fullScreenId, in: panel))
        #expect(button.isHidden, "there is nothing more to see full screen")
    }

    @Test func aCodeBlockInTheDrawerExpandsToTheCodeReader() throws {
        let log = (1...40).map { "line \($0)" }.joined(separator: "\n")
        var opened: [ChatReaderPayload] = []
        let panel = try makePanel(surface(log: log), onOpen: { opened.append($0) })
        open(panel)

        let expand = try #require(control(Self.expandId, in: panel) as? UIControl)
        #expect(!expand.isHidden)
        expand.sendActions(for: .touchUpInside)
        let payload = try #require(opened.first)
        guard case .document(let content, _) = payload.kind, case .code(let text, let language, _, _) = content else {
            Issue.record("expand opens the code reader, got \(payload.kind)")
            return
        }
        #expect(text == log, "the reader holds the whole block")
        #expect(language == "output")
    }

    @Test func aCodeBlockOnAHostWithNoReaderHasNoExpandControl() throws {
        let view = ExtensionSurfaceCompositesView()
        show(view)
        view.apply(surface: try surface(log: "one\ntwo"), pending: nil, themeID: themeID, onAction: nil)
        view.layoutIfNeeded()

        let expand = try #require(control(Self.expandId, in: view))
        #expect(expand.isHidden, "no reader to open: the header shows wrap and copy only")
    }

    // MARK: - Chat view

    /// A chat view's drawer is its page: the page spans the drawer's width, so only its own sheets
    /// inset it, and the menu and collapse sit at the end of the page's first header line. They
    /// are part of the page: scrolled, they go with the header, and a tap on the top row's Stop
    /// or chevron reaches that row, never the drawer's controls.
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
            menu: { _ in UIMenu(children: []) }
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
        // At rest the controls are on the first header line, at its end, and answer their taps.
        let working = try #require(page.dataSource?.snapshot().sectionIdentifiers.firstIndex(of: "working"))
        let header = try #require(list.supplementaryView(
            forElementKind: UICollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: working)
        ))
        let buttons = try ["chatView.drawer.menu", "extension-strip-aboveEditor-drawer-collapse"].map { id in
            try #require(control(id, in: drawer), "\(id) is not in the drawer")
        }
        for button in buttons {
            #expect(button.isDescendant(of: header), "\(button.accessibilityIdentifier ?? "") is on the first header line")
            let frame = button.convert(button.bounds, to: header)
            #expect(frame.width >= 32 && header.bounds.contains(frame), "\(button.accessibilityIdentifier ?? "") lies inside the header: \(frame)")
            #expect(hit(button, in: window), "\(button.accessibilityIdentifier ?? "") takes its own tap")
        }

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

    /// A surface with one `blocks` card holding a code node named `log`.
    private func surface(log: String) throws -> ExtensionUISurface {
        let object: [String: Any] = [
            "version": 2, "id": "output", "title": "Output",
            "placement": ["kind": "strip"],
            "lifecycle": "persistent",
            "header": ["title": "Output", "subtitle": "a long log"],
            "actions": [String: Any](),
            "fallback": ["text": "Output"],
            "revision": 1,
            "sections": [[
                "composite": "blocks", "id": "card",
                "state": ["kind": "content"],
                "fallback": ["text": "Output"],
                "body": [
                    "type": "stack", "id": "list",
                    "children": [["type": "code", "id": "log", "language": "output", "text": log]],
                ],
            ]],
        ]
        return try JSONDecoder().decode(ExtensionUISurface.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func makePanel(
        _ surface: ExtensionUISurface,
        onOpen: @escaping (ChatReaderPayload) -> Void
    ) -> ExtensionSurfacePanelView {
        let state = ExtensionSurfaceState(composableSurfaces: [
            surface.id: ExtensionComposableSurfaceState(surface: surface, order: 1),
        ])
        let panel = ExtensionSurfacePanelView(
            placement: .aboveEditor,
            actions: ExtensionSurfaceDrawerActions(openReader: onOpen)
        )
        panel.apply(ExtensionSurfacePanelView.Content(
            surface: state,
            messageQueue: nil,
            themeID: themeID,
            collapseRequestID: 0
        ))
        show(panel, inset: 0)
        panel.layoutIfNeeded()
        return panel
    }

    /// Taps the surface's pill, then lays the drawer out twice: the scroll view measures its
    /// content in its own pass, after its parent's.
    private func open(_ panel: ExtensionSurfacePanelView) {
        (control(Self.pillId, in: panel) as? UIControl)?.sendActions(for: .touchUpInside)
        panel.layoutIfNeeded()
        panel.layoutIfNeeded()
    }

    private func show(_ view: UIView, inset: CGFloat = 28) {
        for window in Self.windows { window.isHidden = true }
        Self.windows.removeAll()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 2400))
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        view.translatesAutoresizingMaskIntoConstraints = false
        host.view.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: host.view.topAnchor),
            view.leadingAnchor.constraint(equalTo: host.view.leadingAnchor, constant: inset),
            view.trailingAnchor.constraint(equalTo: host.view.trailingAnchor, constant: -inset),
        ])
        host.view.layoutIfNeeded()
        Self.windows.append(window)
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
