import Foundation
import Testing
import UIKit
@testable import Oppi

@Suite("Markdown inline USDZ contract")
struct MarkdownInlineUSDZTests {
    @Test("embed syntax produces USDZ while ordinary wiki syntax stays a link")
    func syntaxAndSourcePolicy() throws {
        let baseURL = testUnwrap(URL(string: "https://server.example.com"))
        let segments = FlatSegment.build(
            from: parseCommonMark("![[models/scene.usdz]]\n\n[[models/scene.usdz]]\n\n![[notes/readme.md]]"),
            themeID: .dark,
            serverID: "server-a",
            workspaceID: "workspace-a",
            sessionID: "session-a",
            serverBaseURL: baseURL
        )

        let models = usdzEmbeds(in: segments)
        #expect(models.count == 1)
        #expect(models.first?.reference.fileCandidatePath == "models/scene.usdz")
        #expect(models.first?.reference.kind == .workspaceFile)

        let renderedText = segments.compactMap { segment -> AttributedString? in
            guard case .text(let text) = segment else { return nil }
            return text
        }
        let uniqueLinkTargets = Set(renderedText.flatMap { $0.runs.compactMap(\.link) })
        #expect(uniqueLinkTargets.count == 2)
        #expect(!renderedText.map { String($0.characters) }.joined().contains("!"))
        #expect(segments.allSatisfy { if case .image = $0 { return false }; return true })
        #expect(segments.allSatisfy { if case .video = $0 { return false }; return true })
        #expect(segments.allSatisfy { if case .audio = $0 { return false }; return true })
    }

    @Test(
        "every 3D model format embeds in the same viewer as USDZ",
        arguments: ["usd", "usda", "usdc", "reality", "stl", "OBJ", "ply", "abc"]
    )
    func everyModelFormatEmbeds(ext: String) throws {
        let embed = try makeEmbed("![[parts/model.\(ext)]]")
        #expect(embed.reference.fileCandidatePath == "parts/model.\(ext)")
        let markdown = try makeEmbed("![part](parts/model.\(ext))")
        #expect(markdown.reference.fileCandidatePath == "parts/model.\(ext)")
    }

    @Test("markdown bang USDZ embeds the same native node as wiki bang")
    func markdownBangUSDZEmbedsLikeWikiBang() throws {
        let baseURL = testUnwrap(URL(string: "https://server.example.com"))
        let wiki = build("![[scene.usdz]]", baseURL: baseURL)
        let markdown = build("![x](scene.usdz)", baseURL: baseURL)
        let hostMarkdown = build("![x](/tmp/scene.usdz)", baseURL: baseURL)

        let wikiModels = usdzEmbeds(in: wiki.segments)
        let markdownModels = usdzEmbeds(in: markdown.segments)
        let hostModels = usdzEmbeds(in: hostMarkdown.segments)
        #expect(wikiModels.count == 1)
        #expect(markdownModels.count == 1)
        #expect(hostModels.count == 1)
        #expect(wikiModels.first?.reference.fileCandidatePath == "scene.usdz")
        #expect(markdownModels.first?.reference.fileCandidatePath == "scene.usdz")
        #expect(markdownModels.first?.reference.kind == .workspaceFile)
        #expect(hostModels.first?.reference.kind == .hostFile)
        #expect(hostModels.first?.reference.fileCandidatePath == "/tmp/scene.usdz")
        #expect(markdown.segments.allSatisfy { if case .image = $0 { return false }; return true })
    }

    @Test("remote USDZ markdown bang, LAN, data, attachment, and HTML make no USDZ and no image fetch URL")
    func remoteAndUnsafeTargetsNeverBecomeUSDZOrLoadableImage() throws {
        let baseURL = testUnwrap(URL(string: "https://server.example.com"))
        let markdown = """
        ![x](https://example.com/a.usdz)

        ![x](http://192.168.1.20/a.usdz)

        ![x](data:model/vnd.usdz+zip;base64,AAAA)

        ![x](attachment:stored-usdz)

        ![[https://example.com/demo.usdz]]
        """
        let segments = FlatSegment.build(
            from: parseCommonMark(markdown),
            themeID: .dark,
            serverID: "server-a",
            workspaceID: "workspace-a",
            sessionID: "session-a",
            serverBaseURL: baseURL
        )
        #expect(usdzEmbeds(in: segments).isEmpty)
        #expect(segments.allSatisfy { segment in
            if case .video = segment { return false }
            if case .audio = segment { return false }
            return true
        })
        let imageURLs = segments.compactMap { segment -> URL? in
            guard case .image(_, let url, _) = segment else { return nil }
            return url
        }
        #expect(imageURLs.isEmpty)
    }

    @Test("host files are eligible but blend and glb never embed")
    func sourcePolicyRejectsNonUSDZAndUnsafeTargets() throws {
        let baseURL = testUnwrap(URL(string: "https://server.example.com"))
        let markdown = """
        ![[/tmp/demo.usdz]]

        ![[models/scene.blend]]

        ![[models/scene.glb]]
        """
        let segments = FlatSegment.build(
            from: parseCommonMark(markdown),
            themeID: .dark,
            serverID: "server-a",
            workspaceID: "workspace-a",
            sessionID: "session-a",
            serverBaseURL: baseURL
        )

        let models = usdzEmbeds(in: segments)
        #expect(models.count == 1)
        #expect(models.first?.reference.kind == .hostFile)
        #expect(models.first?.reference.fileCandidatePath == "/tmp/demo.usdz")
    }

    private final class FetchFlag: @unchecked Sendable {
    var value = false
}

    private func usdzEmbeds(in segments: [FlatSegment]) -> [MarkdownUSDZEmbed] {
        segments.compactMap { segment in
            guard case .usdz(let embed) = segment else { return nil }
            return embed
        }
    }

    @Test("export uses a static card and does not fetch")
    @MainActor
    func exportUsesStaticCardWithoutFetching() throws {
        let embed = try makeEmbed("![[models/scene.usdz]]")
        let fetched = FetchFlag()
        let view = NativeMarkdownUSDZView()
        view.bounds = CGRect(x: 0, y: 0, width: 240, height: 10)
        view.apply(
            embed: embed,
            fileProvider: { _ in
                fetched.value = true
                throw CocoaError(.fileNoSuchFile)
            },
            renderingMode: .export,
            preferredDisplayWidth: 240
        )
        #expect(view.isStaticFallback)
        #expect(!fetched.value)
        #expect(view.reservedHeight == 240)
        view.prepareForRemoval()
    }

    @Test("prepareForRemoval cancels a pending load")
    @MainActor
    func prepareForRemovalCancelsPendingLoad() async throws {
        let embed = try makeEmbed("![[models/scene.usdz]]")
        let view = NativeMarkdownUSDZView()
        view.apply(
            embed: embed,
            fileProvider: { _ in
                try await Task.sleep(for: .seconds(30))
                throw CocoaError(.fileNoSuchFile)
            },
            renderingMode: .live,
            preferredDisplayWidth: 200
        )
        view.prepareForRemoval()
        #expect(view.debugIsInteractingForTesting == false)
    }

    @Test("expanded scene shows Retry and Open file after a failed load, and Retry asks the provider again")
    @MainActor
    func expandedSceneRetryReloads() async throws {
        let embed = try makeEmbed("![[models/scene.usdz]]")
        let calls = FetchCounter()
        let controller = FullScreenUSDZViewController(
            embed: embed,
            initialHandle: nil,
            fileProvider: { _ in
                calls.count += 1
                throw CocoaError(.fileNoSuchFile)
            }
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.isHidden = false
        defer { hideTestWindow(window) }

        func failureStatus() -> UIContentUnavailableConfiguration? {
            controller.view.subviews.lazy
                .compactMap { ($0 as? UIContentUnavailableView)?.configuration as? UIContentUnavailableConfiguration }
                .first { $0.text == "Unable to load 3D scene" }
        }
        func waitForFailure(afterCalls expected: Int) async throws -> UIContentUnavailableConfiguration {
            for _ in 0..<200 {
                if calls.count == expected, let status = failureStatus() { return status }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw TestFailure("no failure status after \(expected) provider calls")
        }

        let failed = try await waitForFailure(afterCalls: 1)
        #expect(failed.button.title == "Retry")
        #expect(failed.secondaryButton.title == "Open file")

        let retry = try #require(failed.buttonProperties.primaryAction)
        retry.performWithSender(nil, target: nil)
        _ = try await waitForFailure(afterCalls: 2)
    }

    @Test("Interact's scroll lock ends when the card expands or leaves the screen")
    @MainActor
    func interactScrollLockEndsOnExpandAndRemoval() async throws {
        let embed = try makeEmbed("![[models/scene.usdz]]")
        let controller = UIViewController()
        let window = makeAppRootWindow(makeTestAppRoot())
        window.rootViewController = controller
        defer { hideTestWindow(window) }
        let scroll = UIScrollView(frame: controller.view.bounds)
        scroll.contentSize = CGSize(width: 390, height: 4000)
        controller.view.addSubview(scroll)
        // Below the viewport: the card's chrome works, and RealityKit never loads it.
        let card = NativeMarkdownUSDZView()
        card.translatesAutoresizingMaskIntoConstraints = true
        card.frame = CGRect(x: 0, y: 2000, width: 300, height: 300)
        scroll.addSubview(card)
        let key = "scroll-lock-\(UUID().uuidString)"
        card.apply(
            embed: embed,
            fileProvider: { _ in
                try await USDZLocalFileStore.shared.store(key: key, pathExtension: "usdz", data: Data("model".utf8))
            },
            renderingMode: .live,
            preferredDisplayWidth: 300
        )
        defer { card.prepareForRemoval() }

        func button(_ identifier: String) throws -> UIButton {
            func find(_ view: UIView) -> UIButton? {
                if let button = view as? UIButton, button.accessibilityIdentifier == identifier { return button }
                return view.subviews.lazy.compactMap(find).first
            }
            return try #require(find(card))
        }
        let interact = try button("markdown-usdz-interact")
        for _ in 0..<200 where interact.superview?.isHidden != false {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(interact.superview?.isHidden == false, "The scene installed its chrome")

        interact.sendActions(for: .touchUpInside)
        #expect(!scroll.isScrollEnabled, "Interact holds the chat still")
        // Full screen takes the gestures; the card goes back to scrolling with the chat.
        try button("markdown-usdz-expand").sendActions(for: .touchUpInside)
        #expect(scroll.isScrollEnabled)
        #expect(card.debugIsInteractingForTesting == false)
        #expect(!interact.isHidden)
        controller.presentedViewController?.dismiss(animated: false)

        interact.sendActions(for: .touchUpInside)
        #expect(!scroll.isScrollEnabled)
        // Parked or recycled while interacting: the lock goes with it.
        card.removeFromSuperview()
        #expect(scroll.isScrollEnabled)
        #expect(card.debugIsInteractingForTesting == false)
    }

    private struct TestFailure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private final class FetchCounter: @unchecked Sendable {
        var count = 0
    }

    @Test("reserved geometry is 1:1")
    func reservedGeometryIsSquare() {
        #expect(MarkdownInlineUSDZLayout.reservedHeight(forWidth: 180) == 180)
        #expect(MarkdownInlineUSDZLayout.reservedHeight(forWidth: 320) == 320)
    }

    /// The reader's park releases a cell's views and then tears its applier
    /// down (`prepareForRemoval`, which cancels the card's download). Installing
    /// the parked views again is the card's return, and the card must end up
    /// with its scene: before the fix it stayed on "Loading 3D scene" for good.
    @Test("a 3D card the reader parks mid-load gets its scene when it is installed again")
    @MainActor
    func parked3DCardLoadsWhenItReturns() async throws {
        let provider = GatedUSDZProvider()
        let segment = try #require(
            build("![[models/scene.usdz]]", baseURL: testUnwrap(URL(string: "https://server.example.com")))
                .segments
                .first { if case .usdz = $0 { return true } else { return false } }
        )
        let config = AssistantMarkdownContentView.Configuration.make(
            content: "![[models/scene.usdz]]",
            isStreaming: false,
            themeID: .dark,
            resourceAccess: MarkdownResourceAccess(
                identity: .init(
                    serverID: "server-a",
                    workspaceID: "workspace-a",
                    sessionID: "session-a",
                    serverBaseURL: testUnwrap(URL(string: "https://server.example.com"))
                ),
                makeMarkdownUSDZFile: { embed in try await provider.provide(embed) }
            ),
            renderingMode: .staticReader
        )
        let delegate = TextViewDelegateStub()
        let cell = FullScreenMarkdownSegmentCell(
            frame: CGRect(x: 0, y: 0, width: 300, height: 300)
        )
        cell.contentView.bounds.size.width = 300
        cell.bindReaderChrome(
            lineAnchorModeEnabled: false,
            textViewDelegate: delegate,
            doubleTapActivation: nil
        )
        cell.apply(
            segment: segment,
            config: config,
            sourceLineRange: nil,
            lineAnchorModeEnabled: false,
            palette: ThemeID.dark.palette,
            textViewDelegate: delegate,
            doubleTapActivation: nil,
            canonicalWidth: 300
        )
        let card = try #require(timelineFirstView(ofType: NativeMarkdownUSDZView.self, in: cell))
        try await waitForCondition("the card starts its download") { provider.requestCount == 1 }

        // The reader's park: the views leave the cell and the applier tears down.
        let parked = cell.yieldArrangedSegmentViews()
        cell.resetApplierAfterYield()
        #expect(!card.debugHasSceneForTesting, "a card parked mid-load has no scene yet")
        provider.open()

        // The reader installs the same views when the card comes back.
        cell.installArrangedSegmentViews(parked)
        try await waitForCondition(
            "the returning card installs its scene",
            timeout: .seconds(2)
        ) { card.debugHasSceneForTesting }
    }

    private final class TextViewDelegateStub: NSObject, UITextViewDelegate {}

    /// One restart per return, counted where the reader's own parking and
    /// runway cannot add requests of their own.
    @Test("a returning 3D card restarts its download exactly once")
    @MainActor
    func returning3DCardRestartsOnce() async throws {
        let embed = try makeEmbed("![[models/scene.usdz]]")
        let provider = GatedUSDZProvider()
        let card = NativeMarkdownUSDZView()
        card.apply(
            embed: embed,
            fileProvider: { embed in try await provider.provide(embed) },
            renderingMode: .live,
            preferredDisplayWidth: 300
        )
        try await waitForCondition("the card starts its download") { provider.requestCount == 1 }

        card.prepareForRemoval()
        card.resumeLoadingIfNeeded()
        card.resumeLoadingIfNeeded()
        try await waitForCondition("the returning card asks for the file again") {
            provider.requestCount == 2
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(provider.requestCount == 2, "a second return with no park in between asks for nothing")
        card.prepareForRemoval()
    }

    @Test("a 3D card that failed does not retry itself when it comes back")
    @MainActor
    func failed3DCardDoesNotRetryOnReturn() async throws {
        let embed = try makeEmbed("![[models/scene.usdz]]")
        let calls = FetchCounter()
        let card = NativeMarkdownUSDZView()
        card.apply(
            embed: embed,
            fileProvider: { _ in
                calls.count += 1
                throw CocoaError(.fileNoSuchFile)
            },
            renderingMode: .live,
            preferredDisplayWidth: 300
        )
        try await waitForCondition("the card fails") { calls.count == 1 }
        try await Task.sleep(for: .milliseconds(50))

        // The failure keeps its own Retry button; a return must not spend
        // another download on a model that cannot load.
        card.prepareForRemoval()
        card.resumeLoadingIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        #expect(calls.count == 1, "a failed card waits for Retry instead of retrying on return")
    }

    /// Serves a 3D model through a continuation so the test decides when each
    /// download finishes. Main-actor only, like the card's own task.
    @MainActor
    private final class GatedUSDZProvider {
        private(set) var requestCount = 0
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private let key = "usdz-reload-\(UUID().uuidString)"

        func provide(_ embed: MarkdownUSDZEmbed) async throws -> USDZLocalFileStore.Handle {
            requestCount += 1
            if !isOpen {
                await withCheckedContinuation { waiters.append($0) }
            }
            return try await USDZLocalFileStore.shared.store(
                key: key,
                pathExtension: "usdz",
                data: Data("model".utf8)
            )
        }

        func open() {
            isOpen = true
            let pending = waiters
            waiters = []
            for waiter in pending { waiter.resume() }
        }
    }

    @MainActor
    private func waitForCondition(
        _ description: String,
        timeout: Duration = .seconds(3),
        _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("timed out waiting for \(description)")
    }

    private func makeEmbed(_ markdown: String) throws -> MarkdownUSDZEmbed {
        let baseURL = testUnwrap(URL(string: "https://server.example.com"))
        let embed = usdzEmbeds(in: build(markdown, baseURL: baseURL).segments).first
        return try #require(embed)
    }

    private func build(_ markdown: String, baseURL: URL) -> FlatSegment.BuildResult {
        FlatSegment.buildWithSourceLineRanges(
            from: parseCommonMarkLocated(markdown),
            themeID: .dark,
            serverID: "server-a",
            workspaceID: "workspace-a",
            sessionID: "session-a",
            serverBaseURL: baseURL,
            mergeAdjacentTextSegments: false
        )
    }
}
