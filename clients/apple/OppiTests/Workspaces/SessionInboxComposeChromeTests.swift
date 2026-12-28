import Foundation
import UIKit
import Testing
@testable import Oppi

@Suite("Session inbox compose chrome")
struct SessionInboxComposeChromeTests {
    @Test func showsDictationWhenIdle() {
        #expect(
            SessionInboxComposeChrome.showsDictationShortcut(
                hasActivePlayback: false
            )
        )
    }

    @Test func hidesDictationWhileNowPlayingOwnsTheBar() {
        #expect(
            !SessionInboxComposeChrome.showsDictationShortcut(
                hasActivePlayback: true
            )
        )
    }

    @Test func folderIsEnabledWhenAServerIsConnected() {
        #expect(SessionInboxComposeChrome.canOpenFiles(hasServer: true))
        #expect(!SessionInboxComposeChrome.canOpenFiles(hasServer: false))
    }

    @Test func expandsMessageCapsuleAtCompactOrUnknownWidthWhenIdle() {
        #expect(SessionInboxComposeChrome.expandsMessageCapsule(horizontalSizeClass: .compact, hasActivePlayback: false))
        #expect(SessionInboxComposeChrome.expandsMessageCapsule(horizontalSizeClass: nil, hasActivePlayback: false))
    }

    /// Regular width covers iPad and the iPhone Duo inner display alike.
    @Test func doesNotExpandMessageCapsuleAtRegularWidth() {
        #expect(!SessionInboxComposeChrome.expandsMessageCapsule(horizontalSizeClass: .regular, hasActivePlayback: false))
    }

    @Test func doesNotExpandMessageCapsuleWhileNowPlayingOwnsTheBar() {
        #expect(!SessionInboxComposeChrome.expandsMessageCapsule(horizontalSizeClass: .compact, hasActivePlayback: true))
        #expect(!SessionInboxComposeChrome.expandsMessageCapsule(horizontalSizeClass: .regular, hasActivePlayback: true))
    }

    @Test func messageCapsuleMinWidthUsesReserveAndFloorWhenExpanded() {
        let reserve = SessionInboxComposeChrome.messageCapsuleFolderReserve
        let floor = SessionInboxComposeChrome.messageCapsuleMinWidthFloor

        #expect(reserve > 0)
        #expect(floor > 0)
        #expect(
            SessionInboxComposeChrome.messageCapsuleMinWidth(
                screenWidth: 393,
                expands: true
            ) == max(floor, 393 - reserve)
        )
        #expect(
            SessionInboxComposeChrome.messageCapsuleMinWidth(
                screenWidth: 320,
                expands: true
            ) == max(floor, 320 - reserve)
        )
        #expect(
            SessionInboxComposeChrome.messageCapsuleMinWidth(
                screenWidth: floor + reserve - 40,
                expands: true
            ) == floor
        )
        #expect(
            SessionInboxComposeChrome.messageCapsuleMinWidth(
                screenWidth: 0,
                expands: true
            ) == floor
        )
    }

    @Test func messageCapsuleMinWidthIsNilWhenNotExpanded() {
        #expect(
            SessionInboxComposeChrome.messageCapsuleMinWidth(
                screenWidth: 393,
                expands: false
            ) == nil
        )
        #expect(
            SessionInboxComposeChrome.messageCapsuleMinWidth(
                screenWidth: 1024,
                expands: false
            ) == nil
        )
    }
}

/// The Message capsule's state: which width it takes, whether the mic shows, and what each
/// tap runs. The size class comes from a window, as a bar's would.
@Suite("Session inbox Message capsule")
@MainActor
final class SessionInboxMessageCapsuleTests {
    private var retainedWindows: [UIWindow] = []

    private final class Taps {
        var starts = 0
        var dictations = 0
    }

    private func capsule(
        _ content: SessionInboxMessageCapsule.Content,
        sizeClass: UIUserInterfaceSizeClass = .compact,
        taps: Taps = Taps()
    ) -> SessionInboxMessageCapsule {
        let capsule = SessionInboxMessageCapsule(
            content: content,
            onStart: { taps.starts += 1 },
            onDictate: { taps.dictations += 1 }
        )
        // The size class reaches a view through its window, as a bar's would.
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 100))
        window.traitOverrides.horizontalSizeClass = sizeClass
        window.addSubview(capsule)
        retainedWindows.append(window)
        return capsule
    }

    @Test func compactWidthTakesTheColumnMinusTheFolderReserveAndRegularWidthFitsItsContent() {
        let content = SessionInboxMessageCapsule.Content(showsDictation: true, columnWidth: 393)
        let reserve = SessionInboxComposeChrome.messageCapsuleFolderReserve

        let compact = capsule(content, sizeClass: .compact)
        #expect(compact.intrinsicContentSize.width == 393 - reserve)
        #expect(compact.intrinsicContentSize.height == SessionInboxComposeChrome.compactBarHitHeight)

        let regular = capsule(content, sizeClass: .regular)
        let natural = regular.intrinsicContentSize.width
        #expect(natural > SessionInboxComposeChrome.compactBarMicWidth)
        #expect(natural < 393 - reserve, "A regular-width capsule hugs its mic and placeholder")
    }

    @Test func nowPlayingSharingTheBarAndDroppedMicShrinkTheCapsule() {
        let idle = SessionInboxMessageCapsule.Content(showsDictation: true, columnWidth: 393)
        let compactWidth = capsule(idle).intrinsicContentSize.width

        var playing = idle
        playing.hasActivePlayback = true
        #expect(capsule(playing).intrinsicContentSize.width < compactWidth, "Now playing keeps the capsule intrinsic")

        var narrow = SessionInboxMessageCapsule.Content(showsDictation: true, columnWidth: 100)
        #expect(
            capsule(narrow).intrinsicContentSize.width == SessionInboxComposeChrome.messageCapsuleMinWidthFloor,
            "The capsule never shrinks below its floor"
        )
        narrow.hasActivePlayback = true
        let withMic = capsule(narrow, sizeClass: .regular).intrinsicContentSize.width
        narrow.showsDictation = false
        let withoutMic = capsule(narrow, sizeClass: .regular).intrinsicContentSize.width
        #expect(withMic - withoutMic == SessionInboxComposeChrome.compactBarMicWidth - 16, "The mic's slot replaces the leading padding")
    }

    /// A bar item sizes a custom view from its intrinsic size. The capsule once kept
    /// the autoresizing mask on, so the bar took its empty frame and drew a dot.
    @Test func aBarItemSizesTheCapsuleToItsIntrinsicWidth() throws {
        let capsule = capsule(SessionInboxMessageCapsule.Content(showsDictation: true, columnWidth: 393))
        let window = try #require(retainedWindows.last)
        let toolbar = UIToolbar(frame: CGRect(x: 0, y: 0, width: 393, height: 50))
        window.addSubview(toolbar)
        toolbar.items = [UIBarButtonItem(customView: capsule), .flexibleSpace()]
        toolbar.layoutIfNeeded()
        capsule.layoutIfNeeded()

        #expect(capsule.intrinsicContentSize.width > SessionInboxComposeChrome.compactBarMicWidth)
        #expect(
            abs(capsule.frame.width - capsule.intrinsicContentSize.width) < 1,
            "The bar drew the capsule \(capsule.frame.size), not its intrinsic \(capsule.intrinsicContentSize)"
        )
    }

    /// A bar caps the category it hands its items. The mic is drawn at the `body` size of
    /// the capsule's own category, as the placeholder is, and follows it when it changes:
    /// a symbol sized from the app's category (or scaled twice) came out about twice the
    /// size the SwiftUI capsule drew it at, beside the same text.
    @Test func theMicIsDrawnAtTheBodySizeOfTheCapsulesOwnCategory() async throws {
        let capsule = capsule(SessionInboxMessageCapsule.Content(showsDictation: true, columnWidth: 393))
        let window = try #require(retainedWindows.last)
        let mic = try #require(capsule.subviews.compactMap { $0 as? UIButton }.first)

        func bodyMicHeight() throws -> CGFloat {
            let size = UIFont.preferredFont(forTextStyle: .body, compatibleWith: capsule.traitCollection).pointSize
            let configuration = UIImage.SymbolConfiguration(pointSize: size, weight: .regular, scale: .default)
            return try #require(UIImage(systemName: "mic", withConfiguration: configuration)).size.height
        }
        var seen: [CGFloat] = []
        for category in [UIContentSizeCategory.extraExtraLarge, .large, .accessibilityExtraExtraExtraLarge] {
            capsule.traitOverrides.preferredContentSizeCategory = category
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
            window.layoutIfNeeded()
            let expected = try bodyMicHeight()
            seen.append(expected)
            let actual = try #require(mic.currentImage).size.height
            #expect(abs(actual - expected) < 0.5, "At \(category.rawValue) the mic is \(actual) pt tall, not the body size's \(expected)")
        }
        // The category is set on the capsule itself, so no bar caps it here: sizes rise with it.
        // (A bar's own cap is the bar's; see the capsule's doc comment.)
        #expect(seen[1] < seen[0] && seen[0] < seen[2], "Body sizes for XXL, large, AX5 should rise large < XXL < AX5: \(seen)")
    }

    @Test func applyingNewContentRemeasuresTheCapsule() {
        let capsule = capsule(SessionInboxMessageCapsule.Content(showsDictation: true, columnWidth: 300))
        let before = capsule.intrinsicContentSize.width
        capsule.apply(SessionInboxMessageCapsule.Content(showsDictation: true, columnWidth: 400), palette: nil)
        #expect(capsule.intrinsicContentSize.width == before + 100)
    }

    @Test func theMicShowsOnlyWhileDictationIsAvailableAndTheCustomActionFollowsIt() {
        let taps = Taps()
        let capsule = capsule(SessionInboxMessageCapsule.Content(showsDictation: true, columnWidth: 393), taps: taps)
        capsule.layoutIfNeeded()
        let mic = capsule.subviews.compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == "workspace.quickSession.dictate" }
        #expect(mic?.isHidden == false)
        #expect(capsule.accessibilityCustomActions?.map(\.name) == ["Dictate Quick Session"])

        // Live Voice owns the microphone: no mic, and no Dictate action to refuse.
        capsule.apply(SessionInboxMessageCapsule.Content(showsDictation: false, columnWidth: 393), palette: nil)
        #expect(mic?.isHidden == true)
        #expect(capsule.accessibilityCustomActions == nil)
    }

    @Test func tapsAndAccessibilityRunTheirOwnActionAndKeepTheIdentifiers() throws {
        let taps = Taps()
        let capsule = capsule(SessionInboxMessageCapsule.Content(showsDictation: true, columnWidth: 393), taps: taps)
        capsule.layoutIfNeeded()

        #expect(capsule.accessibilityIdentifier == "workspace.quickSession.start")
        #expect(capsule.accessibilityLabel == "Start Quick Session")
        #expect(capsule.isAccessibilityElement)

        capsule.sendActions(for: .touchUpInside)
        #expect(taps.starts == 1 && taps.dictations == 0)

        let mic = try #require(capsule.subviews.compactMap { $0 as? UIButton }.first)
        mic.sendActions(for: .touchUpInside)
        #expect(taps.starts == 1 && taps.dictations == 1, "The mic dictates and does not start a plain session")

        let action = try #require(capsule.accessibilityCustomActions?.first)
        _ = action.actionHandler?(action)
        #expect(taps.dictations == 2)
    }
}

@Suite("Session inbox search scope")
struct SessionInboxSearchScopeTests {
    @Test func allSessionsSearchOmitsWorkspaceId() {
        #expect(SessionInboxSearchScope.workspaceId(scopedTo: nil) == nil)
        #expect(SessionInboxSearchScope.workspaceId(scopedTo: "") == nil)
        #expect(SessionInboxSearchScope.workspaceId(scopedTo: "   ") == nil)
    }

    @Test func workspaceListSearchKeepsWorkspaceId() {
        #expect(SessionInboxSearchScope.workspaceId(scopedTo: "ws-1") == "ws-1")
        #expect(SessionInboxSearchScope.workspaceId(scopedTo: "  ws-1  ") == "ws-1")
    }
}

@Suite("Quick Session dictation launch")
struct QuickSessionDictationLaunchTests {
    @Test func autoStartsOnlyWhenPendingAndReady() {
        #expect(
            QuickSessionDictationLaunch.shouldAutoStartDictation(
                pendingStart: true,
                isComposerReady: true
            )
        )
        #expect(
            !QuickSessionDictationLaunch.shouldAutoStartDictation(
                pendingStart: false,
                isComposerReady: true
            )
        )
        #expect(
            !QuickSessionDictationLaunch.shouldAutoStartDictation(
                pendingStart: true,
                isComposerReady: false
            )
        )
    }

    @Test func micSkipsTypingFocusAndPencilKeepsIt() {
        #expect(
            QuickSessionDictationLaunch.afterComposerReady(
                pendingStart: true
            ) == .startDictation
        )
        #expect(
            QuickSessionDictationLaunch.afterComposerReady(
                pendingStart: false
            ) == .focusForTyping
        )
    }
}

/// The Message capsule's width in the laid-out bottom bar, and how it follows
/// whether Files shares the bar.
@MainActor
@Suite("Session list Message bar width")
struct SessionListMessageBarWidthTests {
    private struct LaidOutBar {
        let window: UIWindow
        let capsule: SessionInboxMessageCapsule
        let items: [UIBarButtonItem]

        func frameInWindow(_ view: UIView) -> CGRect {
            view.convert(view.bounds, to: window)
        }
    }

    private func filesItem() -> UIBarButtonItem {
        SessionListBarItems.files(
            isEnabled: true,
            accessibilityLabel: "Files",
            railTitle: nil,
            palette: ThemeID.light.palette,
            action: {}
        )
    }

    private func layoutBar(
        width: CGFloat,
        sizeClass: UIUserInterfaceSizeClass? = nil,
        showsFiles: Bool,
        hasActivePlayback: Bool = false,
        parksNowPlaying: Bool = false
    ) throws -> LaidOutBar {
        let window = makeSceneWindow()
        window.frame = CGRect(x: 0, y: 0, width: width, height: 874)
        if let sizeClass { window.traitOverrides.horizontalSizeClass = sizeClass }
        let root = makeTestAppRoot()
        let host = UIViewController()
        let navigation = UINavigationController(rootViewController: host)
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        navigation.setToolbarHidden(false, animated: false)
        let bar = SessionListBottomBar(root: root, onStart: {}, onDictate: {}, onNowPlaying: {})
        let toolbar = InAppNowPlayingChrome.sessionListToolbar(
            hasActivePlayback: hasActivePlayback,
            isSearchPresented: parksNowPlaying
        )
        bar.update(
            showsDictation: !hasActivePlayback,
            hasActivePlayback: hasActivePlayback,
            toolbar: toolbar,
            player: hasActivePlayback ? AudioPlayerService() : nil,
            columnWidth: width,
            trailingReserve: SessionInboxComposeChrome.messageCapsuleTrailingReserve(showsFiles: showsFiles)
        )
        let items = bar.items(
            showsNowPlaying: toolbar.showsNowPlayingPill,
            parksNowPlayingNextToCompose: toolbar.parksNowPlayingNextToCompose,
            files: showsFiles ? filesItem() : nil
        )
        host.setToolbarItems(items, animated: false)
        window.layoutIfNeeded()
        navigation.view.layoutIfNeeded()
        let capsule = try #require(bar.messageCapsule)
        capsule.layoutIfNeeded()
        return LaidOutBar(window: window, capsule: capsule, items: items)
    }

    @Test func trailingReserveFollowsWhetherFilesShows() {
        #expect(
            SessionInboxComposeChrome.messageCapsuleTrailingReserve(showsFiles: true)
                == SessionInboxComposeChrome.messageCapsuleFolderReserve
        )
        #expect(SessionInboxComposeChrome.messageCapsuleTrailingReserve(showsFiles: false) == 0)
        let reserve = SessionInboxComposeChrome.messageCapsuleTrailingReserve(showsFiles: false)
        #expect(
            SessionInboxComposeChrome.messageCapsuleMinWidth(
                screenWidth: 402, expands: true, reserve: reserve
            ) == 402
        )
    }

    /// Without Files the capsule fills the bar on both phone widths: its right
    /// edge is as far from the screen edge as its left edge, and its left edge
    /// sits where it does beside a Files button.
    @Test func withoutFilesTheCapsuleFillsTheBarWithEvenMarginsOnCompactPhones() throws {
        for width in [402.0, 375.0] {
            let withFiles = try layoutBar(width: width, showsFiles: true)
            let filesFrame = withFiles.frameInWindow(withFiles.capsule)
            let filesLeft = filesFrame.minX
            let filesWidth = filesFrame.width
            #expect(withFiles.items.contains { $0.accessibilityIdentifier == "workspace.files.open" })
            hideTestWindow(withFiles.window)

            let withoutFiles = try layoutBar(width: width, showsFiles: false)
            defer { hideTestWindow(withoutFiles.window) }
            let frame = withoutFiles.frameInWindow(withoutFiles.capsule)
            #expect(!withoutFiles.items.contains { $0.accessibilityIdentifier == "workspace.files.open" })
            #expect(abs(frame.minX - filesLeft) <= 1, "At \(width) pt the leading margin moved from \(filesLeft) to \(frame.minX)")
            #expect(
                abs((width - frame.maxX) - frame.minX) <= 1,
                "At \(width) pt the capsule margins are \(frame.minX) left and \(width - frame.maxX) right"
            )
            #expect(frame.width > filesWidth, "At \(width) pt the capsule did not grow when Files went")
        }
    }

    @Test func withFilesTheCapsuleKeepsTheFolderReserve() throws {
        for width in [402.0, 375.0] {
            let laidOut = try layoutBar(width: width, showsFiles: true)
            defer { hideTestWindow(laidOut.window) }
            let frame = laidOut.frameInWindow(laidOut.capsule)
            let intrinsic = laidOut.capsule.intrinsicContentSize.width
            #expect(
                abs(intrinsic - (width - SessionInboxComposeChrome.messageCapsuleFolderReserve)) <= 1,
                "At \(width) pt the reserved capsule is \(intrinsic) wide"
            )
            #expect(frame.width <= intrinsic + 1)
            #expect((width - frame.maxX) > frame.minX + 1, "Files keeps trailing room at \(width) pt")
        }
    }

    @Test func whileNowPlayingTheCapsuleStaysIntrinsic() throws {
        let laidOut = try layoutBar(width: 402, showsFiles: false, hasActivePlayback: true)
        defer { hideTestWindow(laidOut.window) }
        let frame = laidOut.frameInWindow(laidOut.capsule)
        #expect(laidOut.items.contains { $0.customView is InAppNowPlayingPillView }, "Now Playing still shares the bar")
        #expect(abs(frame.width - laidOut.capsule.intrinsicContentSize.width) <= 1)
        #expect(frame.width < 402 - SessionInboxComposeChrome.messageCapsuleFolderReserve)
    }

    @Test func onRegularWidthWithoutFilesTheCapsuleStaysIntrinsicAndLeading() throws {
        let withFiles = try layoutBar(width: 744, sizeClass: .regular, showsFiles: true)
        let filesLeft = withFiles.frameInWindow(withFiles.capsule).minX
        hideTestWindow(withFiles.window)

        let laidOut = try layoutBar(width: 744, sizeClass: .regular, showsFiles: false)
        defer { hideTestWindow(laidOut.window) }
        let frame = laidOut.frameInWindow(laidOut.capsule)
        #expect(laidOut.capsule.traitCollection.horizontalSizeClass == .regular)
        #expect(abs(frame.width - laidOut.capsule.intrinsicContentSize.width) <= 1)
        #expect(abs(frame.minX - filesLeft) <= 1, "Regular width keeps the capsule at the leading edge")
        #expect(frame.width < 744 - SessionInboxComposeChrome.messageCapsuleFolderReserve)
    }

    @Test func addingFilesOnTheSameBarKeepsTheCapsuleAndItsLeadingEdge() throws {
        let width = 402.0
        let window = makeSceneWindow()
        window.frame = CGRect(x: 0, y: 0, width: width, height: 874)
        defer { hideTestWindow(window) }
        let root = makeTestAppRoot()
        let host = UIViewController()
        let navigation = UINavigationController(rootViewController: host)
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        navigation.setToolbarHidden(false, animated: false)
        let bar = SessionListBottomBar(root: root, onStart: {}, onDictate: {}, onNowPlaying: {})
        let toolbar = InAppNowPlayingChrome.sessionListToolbar(hasActivePlayback: false)

        func sync(showsFiles: Bool) throws -> CGRect {
            bar.update(
                showsDictation: true,
                hasActivePlayback: false,
                toolbar: toolbar,
                player: nil,
                columnWidth: width,
                trailingReserve: SessionInboxComposeChrome.messageCapsuleTrailingReserve(showsFiles: showsFiles)
            )
            host.setToolbarItems(
                bar.items(
                    showsNowPlaying: false,
                    parksNowPlayingNextToCompose: false,
                    files: showsFiles ? filesItem() : nil
                ),
                animated: false
            )
            window.layoutIfNeeded()
            navigation.view.layoutIfNeeded()
            let capsule = try #require(bar.messageCapsule)
            capsule.layoutIfNeeded()
            return capsule.convert(capsule.bounds, to: window)
        }

        let filled = try sync(showsFiles: false)
        let capsule = try #require(bar.messageCapsule)
        let withFiles = try sync(showsFiles: true)
        #expect(bar.messageCapsule === capsule)
        #expect(abs(filled.minX - withFiles.minX) <= 1, "Files appearing moved the capsule from \(filled.minX) to \(withFiles.minX)")
        #expect(withFiles.width < filled.width)
        #expect(
            abs(capsule.intrinsicContentSize.width - (width - SessionInboxComposeChrome.messageCapsuleFolderReserve)) <= 1
        )
    }
}
