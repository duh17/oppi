import AVKit
import Foundation
import QuickLook
import Testing
import UIKit
@testable import Oppi

/// The lock of a project, from the menu of its page and of its sidebar row.
@Suite("Project lock", .serialized)
@MainActor
struct ProjectLockTests {
    private static let serverId = "sha256:project-lock"
    private static let tree = #"""
    {"places":[{"id":"global","title":"Global","symbol":"globe"},{"id":"o","title":"Orchard"},{"id":"g","parent":"o","title":"Greenhouse"}]}
    """#
    private static let page = #"""
    {"title":"Greenhouse","sections":[{"id":"sessions","header":"Sessions","rows":[{"kind":"session","id":"s","title":"Seedlings","at":2000,"place":"g"}]}]}
    """#
    private let greenhouse = ServerPlaceNavTarget(serverId: serverId, placeId: "g")
    private var scope: ScopedLockScope { greenhouse.lockTarget.scope }

    private struct Fixture {
        let root: AppRootEnvironment
        let places: ScriptedPlaces
        let window: UIWindow
        let routes: TestURLProtocol.RouteScope

        @MainActor func show(_ screen: UIViewController) {
            window.rootViewController = UINavigationController(rootViewController: screen)
            window.makeKeyAndVisible()
        }

        @MainActor func end() {
            hideTestWindow(window)
            window.rootViewController = nil
            routes.end()
            ScopedLockService.shared.forgetServer(ProjectLockTests.serverId)
        }
    }

    private func open() async throws -> Fixture {
        let routes = TestURLProtocol.routeScope { request in
            guard let place = request.url?.lastPathComponent.split(separator: "in-").first, request.url?.path.hasPrefix("/things/in-") == true else {
                return try mockJSONResponse(status: 404, json: "{}", for: request)
            }
            return try mockJSONResponse(
                status: 200, json: #"{"id":"in-\#(place)","type":"Board","home":{"session":null,"workspace":"\#(place)"}}"#, for: request
            )
        }
        let root = try await makeTestAppRoot(readyServerId: Self.serverId, apiClient: makeTestURLProtocolClient())
        let connection = try #require(root.coordinator.connection(for: Self.serverId))
        connection.setSplitStreamCapabilitiesForTesting()
        connection.serverCapabilities?.things = .init(version: 1, origins: [])
        let places = ScriptedPlaces(on: connection)
        try places.set(ServerPlaces.treeEntry, ServerPlaces.treePage, Self.tree)
        for id in ["g", "global"] { try places.set(ServerPlaces.placeEntry, id, Self.page) }
        let window = makeSceneWindow()
        window.traitOverrides.appRootEnvironment = root
        return Fixture(root: root, places: places, window: window, routes: routes)
    }

    private func eventually(_ predicate: () -> Bool) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(10), predicate)
    }

    private func actions(_ element: UIMenuElement?) -> [UIAction] {
        (element as? UIMenu)?.children.flatMap(actions) ?? [element as? UIAction].compactMap(\.self)
    }

    private func menu(of screen: UIViewController) -> [UIAction] {
        actions((screen.navigationItem.titleView as? UIButton)?.menu)
    }

    private func pick(_ title: String, on screen: UIViewController) throws {
        try #require(menu(of: screen).first { $0.title == title }).performWithSender(nil, target: nil)
    }

    @Test(arguments: ["g", "global"])
    func lockingFromThePagesMenuCoversItAtOnceWithItsSessionsAndThings(place: String) async throws {
        let fixture = try await open()
        defer { fixture.end() }
        let locks = ScopedLockService.shared
        let target = ServerPlaceNavTarget(serverId: Self.serverId, placeId: place)
        let screen = ServerPlaceViewController(target: target, root: fixture.root)
        fixture.show(screen)
        #expect(await eventually { screen.content is PluginScreenViewController && menu(of: screen).last?.title == "Lock" })

        try pick("Lock", on: screen)
        #expect(await eventually { screen.content is ScopedLockCoverViewController })
        #expect(await eventually { !fixture.places.watched.contains("\(ServerPlaces.placeEntry)/\(place)") })
        #expect(await eventually { screen.toolbarItems?.isEmpty == true })
        // Nothing of the page is left in the menu: not where it is, nor its icon.
        #expect(menu(of: screen).map(\.title) == ["Unlock for Now", "Remove Lock"])
        #expect(screen.navigationItem.titleView?.accessibilityValue == "Locked")
        #expect(locks.isLocked(.session(serverId: Self.serverId, workspaceId: place, sessionId: "s", isIncognito: false)))
        // A link to a thing in it (the server says its home is `place`).
        let thing = ServerItemViewController(thing: "in-\(place)", on: Self.serverId, root: fixture.root)
        let stack = try #require(screen.navigationController)
        stack.pushViewController(thing, animated: false)
        #expect(await eventually { thing.content is ScopedLockCoverViewController })
        #expect(thing.place.lockTarget == target.lockTarget)
        #expect(!fixture.places.watched.contains { $0.hasPrefix(ServerPlaces.itemEntry) })
        stack.popViewController(animated: false)

        // What a device authentication records: open again, and still locked for the next time.
        locks.noteCreated(target.lockTarget)
        #expect(await eventually { screen.content is PluginScreenViewController && menu(of: screen).last?.title == "Remove Lock" })
        #expect(!menu(of: screen).contains { $0.title == "Unlock for Now" })
        #expect(screen.navigationItem.titleView?.accessibilityValue == "Unlocked")
    }

    enum Over: CaseIterable { case git, icon, picture, livePage }

    private struct Planner: LivePageSubject {
        var page: LivePageID { LivePageID(app: "planner", session: "c", server: nil) }
        var title: String { "Planner" }
        var icon: IconRole { .fileCode }
        var size: MarkdownEmbedSize? { nil }
        func currentRevision() async -> Int? { nil }
        func makeHost() async throws -> LivePageHost {
            LivePageHost(content: LivePageContent(html: "<p>Beds</p>", context: .entryOnly(filePath: nil)), title: title)
        }
    }

    /// What the page presents lies over the window, so over the lock's cover too.
    @Test(arguments: Over.allCases)
    func theFallingLockTakesAwayWhatThePagePresented(over: Over) async throws {
        let fixture = try await open()
        defer { fixture.end() }
        let screen = ServerPlaceViewController(target: greenhouse, root: fixture.root)
        fixture.show(screen)
        #expect(await eventually { screen.content is PluginScreenViewController && screen.isFrontOfNavigationStack })
        switch over {
        case .git:
            func git() -> UIBarButtonItem? {
                screen.navigationItem.trailingItemGroups.flatMap(\.barButtonItems).first { $0.accessibilityIdentifier == "serverPlace.git" }
            }
            #expect(await eventually { git() != nil })
            git()?.primaryAction?.performWithSender(nil, target: nil)
        case .icon: IconPickerViewController.chooseIcon(ofProject: greenhouse, from: screen, root: fixture.root)
        case .picture: FullScreenImageViewController.present(image: UIImage(systemName: "leaf")!, from: try #require(screen.content))
        case .livePage:
            let page = LivePageView(), content = try #require(screen.content)
            content.view.addSubview(page)
            NSLayoutConstraint.activate([page.leadingAnchor.constraint(equalTo: content.view.leadingAnchor), page.topAnchor.constraint(equalTo: content.view.topAnchor), page.widthAnchor.constraint(equalToConstant: 320)])
            page.apply(Planner(), name: "Planner", open: nil, isWriting: false, themeID: .dark, preferredDisplayWidth: 320)
            page.descendants(of: UIButton.self).first { $0.accessibilityIdentifier == "livePage.fullScreen" }?.sendActions(for: .primaryActionTriggered)
        }
        func sheet() -> UIViewController? { fixture.window.rootViewController?.presentedViewController }
        #expect(await eventually { sheet().map { !$0.isBeingPresented } == true })
        ScopedLockService.shared.lock(scope)
        #expect(await eventually { screen.content is ScopedLockCoverViewController && sheet() == nil })
    }

    /// The lock's cover lies over all of `presented`, its bars too, and takes every touch.
    private static func isCovered(_ presented: UIViewController) -> Bool {
        let view: UIView = presented.view
        guard let cover = view.subviews.first(where: { $0.accessibilityIdentifier == "scopedLock.cover" }), cover.accessibilityViewIsModal else { return false }
        let points = [40, view.bounds.midY, view.bounds.maxY - 40].flatMap { y in [30, view.bounds.maxX - 30].map { CGPoint(x: $0, y: y) } }
        return cover.frame == view.bounds && view.subviews.allSatisfy { $0 === cover || $0.layer.zPosition < cover.layer.zPosition }
            && points.allSatisfy { view.hitTest($0, with: nil)?.isDescendant(of: cover) == true }
    }

    enum Work: CaseIterable { case comment, changedComment, drawing }

    /// Where somebody writes or draws nothing closes: the cover comes over it, and after the unlock it is all there.
    @Test(arguments: Work.allCases)
    func whatIsBeingWrittenOverThePageIsCoveredAndKept(work: Work) async throws {
        let fixture = try await open()
        defer { fixture.end() }
        let screen = ServerPlaceViewController(target: greenhouse, root: fixture.root)
        fixture.show(screen)
        #expect(await eventually { screen.content is PluginScreenViewController })
        let page = try #require(screen.content)
        func sheet() -> UIViewController? { fixture.window.rootViewController?.presentedViewController }
        func isOpen() -> Bool { sheet().map { !$0.isBeingPresented && !$0.isBeingDismissed } == true }
        func words() -> [String] { sheet()?.view.descendants(of: UITextView.self).filter(\.isEditable).map(\.text) ?? [] }
        let comments = try makeIsolatedReviewComments(stagedCount: 1)
        switch work {
        case .comment:
            let file = UIViewController()
            Router.present(file, presentation: .sheet.inNavigation(), from: page, theme: fixture.root.themeStore)
            #expect(await eventually(isOpen))
            ReviewCommentInlineDraftPresenter.present(
                sourceView: file.view, request: .init(selectedText: "beds", source: .init(sessionId: "s", surface: .fullScreenCode)),
                router: ReviewCommentSelectionRouter(dispatch: { _ in }, inlineSave: { _, _ in true }, stash: comments)
            )
            let input = try #require(file.view.descendants(of: UITextView.self).first { $0.accessibilityIdentifier == "review-comment.inline-input" })
            input.text = "Half a thought"
        case .changedComment:
            let list = ReviewCommentStashViewController(stash: comments, editing: try #require(comments.stagedComments.first), onClose: {})
            Router.present(list, presentation: .sheet.inNavigation(), from: page, theme: fixture.root.themeStore)
            #expect(await eventually { isOpen() && !words().isEmpty })
            list.view.descendants(of: UITextView.self).first(where: \.isEditable)?.text = "Half a thought"
        case .drawing:
            let picture = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 40)).image { _ in }
            PaperMarkupCanvasHostController.present(image: picture, from: page)
        }
        #expect(await eventually(isOpen))
        let kept = try #require(sheet())
        func isCovered() -> Bool { Self.isCovered(kept) }

        ScopedLockService.shared.lock(scope)
        #expect(await eventually(isCovered))
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(400)) { sheet() === kept && isOpen() && isCovered() })
        // As the unlock from its button records it.
        ScopedLockService.shared.noteCreated(greenhouse.lockTarget)
        #expect(await eventually { !isCovered() })
        #expect(sheet() === kept && isOpen() && (work == .drawing || words() == ["Half a thought"]))
    }

    @Test func aLockedPagesPictureCanvasIsCoveredWhenTheLockFalls() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        let page = LockedHostPage(lock: greenhouse.lockTarget)
        let navigation = UINavigationController(rootViewController: page)
        fixture.window.rootViewController = navigation
        fixture.window.makeKeyAndVisible()
        let image = try #require(UIImage(systemName: "leaf"))
        let viewer = FullScreenImageViewController(image: image)
        page.addChild(viewer)
        page.view.addSubview(viewer.view)
        viewer.view.frame = page.view.bounds
        viewer.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        viewer.didMove(toParent: page)
        viewer.loadViewIfNeeded()
        viewer.debugAnnotateForTesting()
        func canvas() -> UIViewController? { navigation.presentedViewController }
        #expect(await eventually { canvas().map { !$0.isBeingPresented } == true })

        ScopedLockService.shared.lock(scope)
        #expect(await eventually {
            fixture.window.layoutIfNeeded()
            guard let canvas = canvas() else { return true }
            return Self.isCovered(canvas)
        })
    }

    // MARK: What working or watching holds, and what later sheets may not cover

    @Test func holdsWorkSplitsUnsavedWordsFromWhatMustNotClose() {
        let host = UIViewController()
        let text = UITextView()
        text.text = "Half a thought"
        host.view.addSubview(text)
        #expect(Router.holdsUnsavedWords(host))
        #expect(!Router.mustNotClose(host))
        #expect(Router.holdsWork(host))

        let share = UIActivityViewController(activityItems: ["carrots"], applicationActivities: nil)
        #expect(!Router.holdsUnsavedWords(share))
        #expect(Router.mustNotClose(share, pluginPages: false))
        #expect(Router.holdsWork(share, pluginPages: false))

        let plain = UIViewController()
        #expect(!Router.holdsUnsavedWords(plain))
        #expect(!Router.mustNotClose(plain, pluginPages: true))
        #expect(!Router.holdsWork(plain, pluginPages: true))
    }

    /// While a comment is being saved its field is not editable, yet its words are still the person's: the lock
    /// covers the sheet instead of closing it, and a failed save gets them back.
    @Test func aCommentBeingSavedIsCoveredAndKeptUntilItsSaveFails() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        let screen = ServerPlaceViewController(target: greenhouse, root: fixture.root)
        fixture.show(screen)
        #expect(await eventually { screen.content is PluginScreenViewController })
        let page = try #require(screen.content)
        func sheet() -> UIViewController? { fixture.window.rootViewController?.presentedViewController }
        let file = UIViewController()
        Router.present(file, presentation: .sheet.inNavigation(), from: page, theme: fixture.root.themeStore)
        #expect(await eventually { sheet().map { !$0.isBeingPresented } == true })
        let kept = try #require(sheet())

        let pending = PendingSave()
        let router = ReviewCommentSelectionRouter(dispatch: { _ in }, inlineSave: { _, _ in await pending.save() })
        ReviewCommentInlineDraftPresenter.present(
            sourceView: file.view,
            request: .init(selectedText: "beds", source: .init(sessionId: "s", surface: .fullScreenCode)),
            router: router,
            text: "Half a thought"
        )
        let input = try #require(timelineAllTextViews(in: file.view).first { $0.text == "Half a thought" })
        let save = try #require(timelineAllViews(in: file.view).compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == "review-comment.inline-save" })
        save.sendActions(for: .touchUpInside)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { pending.started && !input.isEditable })

        ScopedLockService.shared.lock(scope)
        #expect(await eventually { Self.isCovered(kept) })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { sheet() === kept && Self.isCovered(kept) })

        ScopedLockService.shared.noteCreated(greenhouse.lockTarget)
        #expect(await eventually { !Self.isCovered(kept) })
        pending.finish(false)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            input.isEditable && input.text == "Half a thought" && sheet() === kept
        })
        Router.dismiss(kept)
        #expect(await eventually { sheet() == nil })
    }

    /// A share of a server file whose download outlives the lock and its page: the panel that stood beside the page is
    /// parked by then, so no sheet opens over the cover; after the unlock Share works again.
    @Test func aShareThatEndsAfterTheLockDoesNotOpenOverTheCover() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        let locks = ScopedLockService.shared
        let navigation = UINavigationController()
        let panes = PaneHostController(primary: navigation, parkedViewLifetime: 30)
        panes.traitOverrides.appRootEnvironment = fixture.root
        fixture.root.navigation.paneArea = panes
        fixture.window.frame = CGRect(x: 0, y: 0, width: 1133, height: 744)
        fixture.window.traitOverrides.horizontalSizeClass = .regular

        let panel = UIViewController()
        weak var page: LockedHostPage?
        func openPanel() async {
            let hostPage = LockedHostPage(lock: greenhouse.lockTarget)
            page = hostPage
            navigation.setViewControllers([hostPage], animated: false)
            fixture.window.rootViewController = panes
            fixture.window.makeKeyAndVisible()
            fixture.window.layoutIfNeeded()
            hostPage.showPanel(panel, root: fixture.root)
            #expect(await eventually { panes.shownCompanion != nil && panel.viewIfLoaded?.window != nil })
        }
        await openPanel()

        let download = PendingSave()
        let share = Task {
            await FileSharePresenter.share(
                RemoteFileShare(fileName: "beds-\(UUID().uuidString).zip", expectedBytes: 4) { destination, _ in
                    _ = await download.save()
                    try Data("beds".utf8).write(to: destination)
                },
                from: panel,
                sourceItem: nil
            )
        }
        #expect(await eventually { download.started })
        locks.lock(scope)
        navigation.setViewControllers([UIViewController()], animated: false)
        #expect(await eventually {
            fixture.window.layoutIfNeeded()
            return page == nil && panes.shownCompanion == nil
        })
        #expect(panel.viewIfLoaded?.window != nil)
        download.finish(true)
        await share.value
        #expect(await waitForMainActorConditionToStayTrue(for: .seconds(4)) { panes.presentedViewController == nil })
        #expect(panel.viewIfLoaded?.window != nil)

        locks.noteCreated(greenhouse.lockTarget)
        FileSharePresenter.share(text: "carrots", from: panel, sourceItem: nil)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            panes.presentedViewController.map { !$0.isBeingPresented } == true
        })
        panes.presentedViewController?.dismiss(animated: false)
    }

    /// Quick Look and Save to Files of a file card are noted from its host, so they close under the page's lock and
    /// never open once the lock is already down.
    @Test(arguments: ["quickLook", "save"])
    func whatAFilesCardOpensFollowsItsHostsLock(action: String) async throws {
        let fixture = try await open()
        defer { fixture.end() }
        let locks = ScopedLockService.shared
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            guard request.url?.path == "/files/current" else { return nil }
            guard request.httpMethod == "HEAD" else {
                return try mockJSONResponse(status: 404, json: #"{"error":"Not found"}"#, for: request)
            }
            let response = try #require(HTTPURLResponse(
                url: request.url ?? URL(fileURLWithPath: "/"),
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/zip", "Content-Length": "4"]
            ))
            return (Data(), response)
        })
        defer { routes.end() }
        let api = makeTestURLProtocolClient(host: "file-card-lock.test")
        let input = FileRenderInput(
            api: api,
            currentAPI: { api },
            access: FileViewerFileAccess(
                source: .workspaceFile, serverId: "srv", workspaceId: "w",
                worktreeId: nil, sessionId: nil, workspaceRuntime: nil
            ),
            path: "exports/beds.zip",
            fileName: "beds.zip",
            audioPlayer: nil,
            preread: Data("beds".utf8),
            listedSize: 4,
            isCurrent: { true }
        )

        // Already locked: the card's Quick Look never opens.
        let lockedTarget = ScopedLockTarget.workspace(serverId: Self.serverId, workspaceId: "already-locked-quicklook")
        locks.lock(lockedTarget.scope)
        let lockedHost = FileCardHost(lock: lockedTarget)
        fixture.window.rootViewController = lockedHost
        fixture.window.makeKeyAndVisible()
        fixture.window.layoutIfNeeded()
        lockedHost.view.frame = fixture.window.bounds
        fixture.window.layoutIfNeeded()
        let lockedRenderer = try #require(try await BinaryFileRenderer.load(input))
        _ = lockedRenderer.mount(in: lockedHost)
        fixture.window.layoutIfNeeded()
        let lockedButton = try #require(cardButton(action, in: lockedHost.view))
        lockedButton.sendActions(for: .primaryActionTriggered)
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(400)) { lockedHost.presentedViewController == nil })

        // Unlocked: it opens, then the page's lock closes or covers it.
        let host = FileCardHost(lock: greenhouse.lockTarget)
        fixture.window.rootViewController = host
        fixture.window.makeKeyAndVisible()
        fixture.window.layoutIfNeeded()
        host.view.frame = fixture.window.bounds
        fixture.window.layoutIfNeeded()
        let renderer = try #require(try await BinaryFileRenderer.load(input))
        _ = renderer.mount(in: host)
        fixture.window.layoutIfNeeded()
        let button = try #require(cardButton(action, in: host.view))
        button.sendActions(for: .primaryActionTriggered)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            (action == "save" ? host.presentedViewController is UIDocumentPickerViewController : host.presentedViewController is QLPreviewController)
                && host.presentedViewController?.isBeingPresented == false
        })
        locks.lock(scope)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            host.presentedViewController == nil || host.presentedViewController.map(Self.isCovered) == true
        })
        host.dismiss(animated: false)
    }

    /// A table cell's full text, a document's headings and a book's contents are all noted from their page: they
    /// close as its lock falls and do not open over an already locked page.
    @Test func aTablesCellDetailFollowsThePagesLock() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        try await assertSheetFollowsPageLock(fixture) { host, fixture in
            let table = DelimitedTableRenderView(source: "a,b\nlong,value", format: .csv, configuration: .fullScreen)
            table.frame = host.view.bounds
            host.view.addSubview(table)
            fixture.window.layoutIfNeeded()
            let grid = try #require(timelineAllViews(in: table).compactMap { $0 as? UICollectionView }.first)
            grid.layoutIfNeeded()
            let indexPath = IndexPath(item: 2, section: 0)
            return {
                (grid.delegate as? UICollectionViewDelegate)?.collectionView?(grid, didSelectItemAt: indexPath)
            }
        }
    }

    @Test func aDocumentsHeadingsFollowThePagesLock() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        try await assertSheetFollowsPageLock(fixture) { host, fixture in
            let body = NativeFullScreenMarkdownBody(
                content: "# Beds\n\nCarrots grow here.\n\n## Leeks\n\nMore.",
                palette: ThemeID.dark.palette,
                reviewCommentSelectionRouter: nil,
                reviewCommentSourceContext: nil,
                sourceFilePath: "notes.md"
            )
            body.frame = host.view.bounds
            host.view.addSubview(body)
            fixture.window.layoutIfNeeded()
            let source = UIBarButtonItem(title: "Outline", style: .plain, target: nil, action: nil)
            return { body.presentOutline(from: host, sourceItem: source) }
        }
    }

    @Test func aBooksContentsFollowThePagesLock() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        try await assertSheetFollowsPageLock(fixture) { host, fixture in
            let book = try EPUBBook.open(data: EPUBFixture.epub3(paragraphsPerChapter: 8))
            let document = EPUBReaderDocument(
                book: book, positionKey: "book-lock-\(UUID().uuidString)", filePath: "book.epub", title: book.title
            )
            let appearance = BookReaderAppearanceStore(defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
            let body = BookReaderBody(
                document: document,
                themeID: .dark,
                palette: ThemeID.dark.palette,
                readerPreferences: FullScreenReaderContentFamily.markdown.defaultPreferences,
                reviewCommentSelectionRouter: nil,
                reviewCommentSourceContext: nil,
                positionStore: EPUBReadingPositionStore(defaults: try #require(UserDefaults(suiteName: UUID().uuidString))),
                appearanceStore: appearance
            )
            body.frame = host.view.bounds
            host.view.addSubview(body)
            fixture.window.layoutIfNeeded()
            let toc = try #require(
                timelineAllViews(in: body).compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == "fullScreen.book.toc" }
            )
            return { toc.sendActions(for: .touchUpInside) }
        }
    }

    enum FromAView: CaseIterable { case audio, video, picture, movingPicture, link }

    /// What a view of a page (a chat's message, a file) opens knows its page, not only the window it opens over.
    @Test(arguments: FromAView.allCases)
    func whatAViewOpensFollowsItsPagesLock(_ from: FromAView) async throws {
        let fixture = try await open()
        defer { fixture.end() }
        try await assertSheetFollowsPageLock(fixture) { host, _ in
            let view = UIView(frame: host.view.bounds)
            host.view.addSubview(view)
            let link = try #require(URL(string: "https://example.com/beds"))
            return {
                switch from {
                case .audio:
                    AudioLyricsPlayerPresenter.present(
                        from: view, title: "Beds", lyrics: "Carrots", itemID: "beds", audioPlayer: nil, play: { _ in },
                        openFile: nil, autoplayOnAppear: false
                    )
                case .video:
                    SystemVideoPlaybackPresenter.present(
                        source: AuthenticatedMediaSource(
                            url: URL(fileURLWithPath: "/tmp/no-beds.mp4"), authorizationHeaderValue: "Bearer test",
                            tlsCertFingerprint: nil, contentTypeHint: "video/mp4", sourceFileExtension: "mp4"
                        ),
                        from: host
                    )
                case .picture: FullScreenImageViewController.present(image: UIImage(systemName: "leaf") ?? UIImage(), near: view)
                case .movingPicture: FullScreenImageDataPreviewPresenter.present(data: Data(), mimeType: "image/gif", near: view)
                case .link: FileSharePresenter.share(link, sourceView: view)
                }
            }
        }
    }

    /// AVKit presents an inline video's full screen by itself; it closes with the lock of a page that stays.
    @Test func anInlineVideosFullScreenClosesWithThePagesLock() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        let host = LockedHostPage(lock: greenhouse.lockTarget)
        fixture.show(host)
        let delegate = InlineVideoPlayerDelegate(
            onFullScreenChange: nil, onFullScreenWillEnd: nil, onFullScreenDidEnd: nil, onFullScreenTransitionFinished: nil,
            onPictureInPictureChange: nil, onPictureInPictureDidStop: nil
        )
        let player = AVPlayerViewController()
        player.delegate = delegate
        player.player = AVPlayer(url: try TestFixtures.url("known-good-h264.mp4"))
        host.addChild(player)
        player.view.frame = CGRect(x: 0, y: 200, width: 320, height: 180)
        host.view.addSubview(player.view)
        player.didMove(toParent: host)
        #expect(await eventually { player.isReadyForDisplay })
        // What its button does; there is no public way in.
        let enter = NSSelectorFromString("enterFullScreenAnimated:completionHandler:")
        try #require(player.responds(to: enter))
        player.perform(enter, with: NSNumber(value: true), with: nil)
        #expect(await eventually { host.presentedViewController.map { !$0.isBeingPresented } == true })

        ScopedLockService.shared.lock(scope)
        #expect(await eventually { host.presentedViewController == nil })
        #expect(host.view.window != nil)
    }

    private func assertSheetFollowsPageLock(
        _ fixture: Fixture,
        trigger: @escaping (LockedHostPage, Fixture) throws -> () -> Void
    ) async throws {
        // Already locked on another page: nothing opens.
        let lockedTarget = ScopedLockTarget.workspace(serverId: Self.serverId, workspaceId: "already-locked-\(UUID().uuidString)")
        ScopedLockService.shared.lock(lockedTarget.scope)
        let lockedHost = LockedHostPage(lock: lockedTarget)
        fixture.show(lockedHost)
        fixture.window.layoutIfNeeded()
        let fireLocked = try trigger(lockedHost, fixture)
        fireLocked()
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { lockedHost.presentedViewController == nil })
        lockedHost.dismiss(animated: false)

        // Unlocked: it opens, then the page's lock closes or covers it.
        let host = LockedHostPage(lock: greenhouse.lockTarget)
        fixture.show(host)
        fixture.window.layoutIfNeeded()
        let fire = try trigger(host, fixture)
        fire()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            host.presentedViewController?.isBeingPresented == false
        })
        ScopedLockService.shared.lock(scope)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            host.presentedViewController == nil || host.presentedViewController.map(Self.isCovered) == true
        })
        host.dismiss(animated: false)
    }

    private func cardButton(_ action: String, in root: UIView) -> UIButton? {
        timelineAllViews(in: root).compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == "fileViewer.card.\(action)" }
    }

    @Test func aSheetOfTheWindowsAboveOneOfThePagesStays() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        let screen = ServerPlaceViewController(target: greenhouse, root: fixture.root)
        fixture.show(screen)
        #expect(await eventually { screen.content is PluginScreenViewController })
        IconPickerViewController.chooseIcon(ofProject: greenhouse, from: screen, root: fixture.root)
        func picker() -> UIViewController? { fixture.window.rootViewController?.presentedViewController }
        #expect(await eventually { picker().map { !$0.isBeingPresented } == true })
        Router.present(UIViewController(), presentation: .sheet.inNavigation(), from: try #require(fixture.window.rootViewController), theme: fixture.root.themeStore)
        #expect(await eventually { picker()?.presentedViewController.map { !$0.isBeingPresented } == true })
        ScopedLockService.shared.lock(scope)
        #expect(await eventually { picker().map(Self.isCovered) == true })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(400)) { picker()?.presentedViewController?.isBeingDismissed == false })
    }

    @Test func aSheetOfAnotherScreenStays() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        let screen = ServerPlaceViewController(target: greenhouse, root: fixture.root)
        fixture.show(screen)
        #expect(await eventually { screen.content is PluginScreenViewController })
        // As the window's own sheets are: a quick session with what was typed in it.
        Router.present(UIViewController(), presentation: .sheet.inNavigation(), from: try #require(fixture.window.rootViewController), theme: fixture.root.themeStore)
        func sheet() -> UIViewController? { fixture.window.rootViewController?.presentedViewController }
        #expect(await eventually { sheet().map { !$0.isBeingPresented } == true })
        ScopedLockService.shared.lock(scope)
        #expect(await eventually { screen.content is ScopedLockCoverViewController })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(400)) { sheet()?.isBeingDismissed == false })
    }

    /// A lock from before the menu had one, on a page that comes back locked with the app: nothing else follows
    /// the tree yet.
    @Test func anOlderLockIsInReachOnAPageThatOpensLocked() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        let locks = ScopedLockService.shared
        locks.lock(scope)
        let screen = ServerPlaceViewController(target: greenhouse, root: fixture.root)
        fixture.show(screen)
        #expect(await eventually { menu(of: screen).map(\.title) == ["Unlock for Now", "Remove Lock"] })
        let title = try #require(screen.navigationItem.titleView)
        #expect(title.intrinsicContentSize.width > 44, "a name to tap, also before the tree says which")
        #expect(await eventually { title.accessibilityLabel == "Greenhouse" })
        #expect((screen.content as? ScopedLockCoverViewController)?.coverTitle == "Greenhouse")
        #expect(!fixture.places.watched.contains("\(ServerPlaces.placeEntry)/g"), "the locked page is not read")
    }

    @Test func removingAsksAndACancelKeepsTheLock() async throws {
        final class Answers {
            var next: [DeviceOwnerAuthentication.Outcome] = [.cancelled, .success, .success]
            var asked = 0
        }
        let answers = Answers()
        let defaults = testDefaults(suite: "ProjectLockTests-\(UUID().uuidString)")
        let appLock = AppLockService(
            defaults: defaults, availability: { .available }, method: { .faceID },
            authenticator: { _, _ in answers.asked += 1; return answers.next.removeFirst() }, didTurnOn: {}
        )
        let locks = ScopedLockService(defaults: defaults, appLock: appLock, didLock: { _ in })
        func run(_ title: String) throws {
            try #require(ProjectLock.items(greenhouse, tree: nil, server: nil, locks: locks).first { $0.title == title }).run()
        }
        try run("Lock")
        #expect(answers.asked == 0 && locks.isLocked(greenhouse.lockTarget))

        try run("Remove Lock")
        #expect(await eventually { answers.asked == 1 && !locks.isAuthenticating })
        #expect(locks.isFlagged(scope))

        try run("Unlock for Now")
        #expect(await eventually { !locks.isLocked(greenhouse.lockTarget) })
        #expect(answers.asked == 2 && locks.isFlagged(scope))

        try run("Remove Lock")
        #expect(await eventually { !locks.isFlagged(scope) })
        #expect(answers.asked == 3)
        #expect(ProjectLock.items(greenhouse, tree: nil, server: nil, locks: locks).map(\.title) == ["Lock"])
    }

    @Test func aSidebarRowHasTheSameLockAndShowsItAndAnOppiServersRowHasNone() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        let connection = try #require(fixture.root.coordinator.connection(for: Self.serverId))
        fixture.show(WorkspaceSidebarViewController(root: fixture.root))
        func rows(_ prefix: String) -> [SidebarRowElement] {
            func all(_ view: UIView) -> [UIView] { view.isHidden ? [] : [view] + view.subviews.flatMap(all) }
            return all(fixture.window).compactMap { $0 as? SidebarRowElement }.filter { $0.accessibilityIdentifier?.hasPrefix(prefix) == true }
        }
        func orchard() -> SidebarRowElement? { rows("workspace.project.o").first }
        #expect(await eventually { orchard()?.paneItems?().map(\.title) == ["Lock"] })
        #expect(rows("workspace.project.global").first?.paneItems?().map(\.title) == ["Lock"])

        orchard()?.paneItems?().first?.run()
        #expect(ScopedLockService.shared.isFlagged(.workspace(serverId: Self.serverId, workspaceId: "o")))
        #expect(await eventually { orchard()?.accessibilityValue == "Collapsed, Locked" })
        #expect(orchard()?.paneItems?().map(\.title) == ["Unlock for Now", "Remove Lock"])

        connection.serverCapabilities?.places = nil
        connection.workspaceStore.workspaces = [makeTestWorkspace(id: "w", name: "Website")]
        connection.workspaceStore.isLoaded = true
        let website = WorkspaceHomeView.workspaceOpenAccessibilityIdentifier(workspaceName: "Website")
        #expect(await eventually { !rows(website).isEmpty })
        #expect(rows(website).first?.paneItems?().isEmpty == true)
    }
}

/// A page the lock service covers, with an attached panel leaf like the chat's.
@MainActor
private final class LockedHostPage: UIViewController, LockedPage {
    let pageLock: ScopedLockTarget?
    private(set) lazy var leaf = AttachedLeafController(screen: self)

    init(lock: ScopedLockTarget?) {
        pageLock = lock
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        addChild(leaf)
        leaf.view.frame = .zero
        view.addSubview(leaf.view)
        leaf.didMove(toParent: self)
    }

    func showPanel(_ screen: UIViewController, root: AppRootEnvironment) {
        leaf.show(
            AttachedLeafController.Panel(
                id: "file", pairing: PanePairing(.reader, beside: .chat), makeScreen: { screen }
            ),
            root: root
        )
    }
}

@MainActor
private final class PendingSave {
    private var continuation: CheckedContinuation<Bool, Never>?
    private(set) var started = false

    func save() async -> Bool {
        started = true
        return await withCheckedContinuation { continuation = $0 }
    }

    func finish(_ value: Bool) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}

@MainActor
private final class FileCardHost: UIViewController, FileRendererHost, LockedPage {
    let pageLock: ScopedLockTarget?
    var isOnScreen: Bool { true }

    init(lock: ScopedLockTarget?) {
        pageLock = lock
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func addPage(_ page: UIView) {
        page.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(page)
        NSLayoutConstraint.activate([
            page.topAnchor.constraint(equalTo: view.topAnchor),
            page.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            page.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            page.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
    }

    func mountChild<Attached>(_ controller: UIViewController, attach: () -> Attached) -> Attached {
        addChild(controller)
        let attached = attach()
        controller.didMove(toParent: self)
        return attached
    }

    func unavailable(_ state: LoadState) -> UIView { UIView() }
    func makeStateView(_ state: LoadState) -> UIContentUnavailableView { UIContentUnavailableView(loadState: state) }
    func removeStateView() {}
    func installOwnBackSwipe(on view: UIView) {}
    func mountReader(_ content: FullScreenCodeContent) -> UIView { UIView() }
    var readerSelectionContext: ReviewCommentSelectionContext? { nil }
    var addToChatDestination: ComposerCanvasDestination? { nil }
    var showsPictureCard: Bool { false }
    func navigateBack() {}
}
