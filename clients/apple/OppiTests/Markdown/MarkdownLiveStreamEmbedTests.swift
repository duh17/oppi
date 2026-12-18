import Foundation
import Testing
import UIKit
@testable import Oppi

/// A live stream in a document follows the file embed rules: `![label](stream:name)` and
/// `![[stream:name]]` show it in place, without the bang they link to its viewer, in a table cell
/// they link, and an Org stream link without a description shows it too. In an export it is a
/// still card that never asks for a stream; live, it streams through the window's app root and
/// a tap opens the stream.
@Suite("Markdown live stream embed")
@MainActor
struct MarkdownLiveStreamEmbedTests {
    private func segments(_ markdown: String) -> [FlatSegment] {
        FlatSegment.build(from: parseCommonMark(markdown), themeID: .dark, serverID: "server-1", workspaceID: "ws")
    }

    private func streams(_ segments: [FlatSegment]) -> [MarkdownStreamEmbed] {
        segments.compactMap { if case .liveStream(let embed) = $0 { embed } else { nil } }
    }

    private func links(_ segments: [FlatSegment]) -> [String] {
        segments.flatMap { segment -> [String] in
            guard case .text(let text) = segment else { return [] }
            return text.runs.compactMap(\.link).map(\.absoluteString)
        }
    }

    @Test func bothDialectsEmbedAStreamOfTheDocumentsServer() {
        let built = segments("![Simulator](stream:sim)\n\n![[stream:desk-2|Desk|300x200]]\n\n![[stream:sim]]")
        #expect(streams(built) == [
            MarkdownStreamEmbed(name: "sim", label: "Simulator", size: nil, serverID: "server-1"),
            MarkdownStreamEmbed(name: "desk-2", label: "Desk", size: MarkdownEmbedSize("300x200"), serverID: "server-1"),
            MarkdownStreamEmbed(name: "sim", label: nil, size: nil, serverID: "server-1"),
        ])
    }

    @Test func withoutTheBangOrInACellAStreamIsALinkToItsViewer() {
        let built = segments("[Watch](stream:sim) or [[stream:desk-2]]\n\n| Source |\n| --- |\n| ![Sim](stream:sim) |")
        #expect(streams(built).isEmpty)
        #expect(links(built) == ["oppi://stream/sim", "oppi://stream/desk-2"])
        guard case .table(_, let rows, _)? = built.last,
              case .link(_, let destination)? = rows.first?.first?.first else {
            Issue.record("A stream embed in a cell is a link: \(built)")
            return
        }
        #expect(destination == "oppi://stream/sim")
    }

    @Test func aNameTheServerWouldNotTakeIsNoStream() {
        let built = segments("![Sim](stream:Sim_1)\n\n![[stream:]]\n\n[x](stream:a/b)")
        #expect(streams(built).isEmpty)
        #expect(!links(built).contains { $0.hasPrefix("oppi://stream") })
    }

    @Test func anOrgStreamLinkWithoutADescriptionShowsTheStream() {
        let markdown = DocumentRenderPipeline.orgToMarkdown("[[stream:sim]]\n\n[[stream:sim][The simulator]]", documentPath: "notes/run.org")
        let built = segments(markdown)
        #expect(streams(built).map(\.name) == ["sim"])
        #expect(links(built) == ["oppi://stream/sim"])
    }

    @Test func anExportShowsACardAndNeverAsksForAStream() throws {
        let (root, _) = makeRecordingAppRoot()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.traitOverrides.appRootEnvironment = root
        window.isHidden = false
        defer { window.isHidden = true }
        let embed = MarkdownStreamEmbed(name: "sim", label: "Simulator", size: nil, serverID: "server-1")

        let exported = NativeMarkdownLiveStreamView()
        exported.frame = CGRect(x: 0, y: 0, width: 360, height: 203)
        window.addSubview(exported)
        exported.apply(embed: embed, renderingMode: .export, preferredDisplayWidth: 360)
        exported.layoutIfNeeded()
        exported.updatePropertiesIfNeeded()
        #expect(exported.accessibilityValue == nil, "an export asked for a stream")
        let shown = exported.allSubviews(of: UILabel.self)
            .filter { !$0.isHidden && $0.superview?.isHidden == false }
            .compactMap(\.text)
        #expect(shown.contains("Simulator\nLive stream"), "\(shown)")
        let pictureHidden = exported.allSubviews(of: LiveStreamPictureView.self).allSatisfy(\.isHidden)
        #expect(pictureHidden)

        // The same embed live, on screen in the same window, asks the root for its stream.
        let live = NativeMarkdownLiveStreamView()
        live.frame = CGRect(x: 0, y: 220, width: 360, height: 203)
        window.addSubview(live)
        live.apply(embed: embed, renderingMode: .live, preferredDisplayWidth: 360)
        live.layoutIfNeeded()
        live.updatePropertiesIfNeeded()
        #expect(live.accessibilityValue != nil)
        live.removeFromSuperview()
        exported.removeFromSuperview()
    }

    @Test func anEmbedStreamsOnlyWhileItShowsInItsScrollView() {
        let (root, _) = makeRecordingAppRoot()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.traitOverrides.appRootEnvironment = root
        window.isHidden = false
        defer { window.isHidden = true }
        // A timeline whose bars cover its top 100 points and whose composer its bottom 300.
        let timeline = UIScrollView(frame: window.bounds)
        timeline.contentInsetAdjustmentBehavior = .never
        timeline.contentInset = UIEdgeInsets(top: 100, left: 0, bottom: 300, right: 0)
        timeline.contentSize = CGSize(width: 390, height: 2000)
        window.addSubview(timeline)
        let view = NativeMarkdownLiveStreamView()
        view.frame = CGRect(x: 15, y: 600, width: 360, height: 203)
        timeline.addSubview(view)
        view.apply(
            embed: MarkdownStreamEmbed(name: "sim", label: nil, size: nil, serverID: "server-1"),
            renderingMode: .live,
            preferredDisplayWidth: 360
        )
        view.layoutIfNeeded()
        view.updatePropertiesIfNeeded()
        #expect(view.accessibilityValue == nil, "it asked for its stream under the composer")

        // Scrolled into the open part of the timeline, it streams.
        timeline.contentOffset.y = 300
        view.updatePropertiesIfNeeded()
        #expect(![nil, "idle"].contains(view.accessibilityValue), "\(view.accessibilityValue ?? "nil")")

        // Its timeline hidden, the next layout stops it.
        timeline.isHidden = true
        view.setNeedsLayout()
        view.layoutIfNeeded()
        view.updatePropertiesIfNeeded()
        #expect(view.accessibilityValue == "idle")
        timeline.removeFromSuperview()
    }

    /// An embed in a scroll view inside another (a tool row's Markdown viewport in the timeline)
    /// stops when the outer one scrolls it away, and starts again when it scrolls back: it
    /// watches every scroll view it is in. A clipping view that cuts it off hides it too.
    @Test func anEmbedStopsWhenAnyScrollViewItIsInScrollsItAway() {
        let (root, _) = makeRecordingAppRoot()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.traitOverrides.appRootEnvironment = root
        window.isHidden = false
        defer { window.isHidden = true }
        let timeline = UIScrollView(frame: window.bounds)
        timeline.contentInsetAdjustmentBehavior = .never
        timeline.contentSize = CGSize(width: 390, height: 3000)
        window.addSubview(timeline)
        let viewport = UIScrollView(frame: CGRect(x: 0, y: 200, width: 390, height: 300))
        viewport.contentInsetAdjustmentBehavior = .never
        viewport.contentSize = CGSize(width: 390, height: 600)
        timeline.addSubview(viewport)
        let view = NativeMarkdownLiveStreamView()
        view.frame = CGRect(x: 15, y: 20, width: 360, height: 203)
        viewport.addSubview(view)
        view.apply(
            embed: MarkdownStreamEmbed(name: "sim", label: nil, size: nil, serverID: "server-1"),
            renderingMode: .live,
            preferredDisplayWidth: 360
        )
        view.layoutIfNeeded()
        view.updatePropertiesIfNeeded()
        #expect(view.isShowingOnScreen)
        #expect(![nil, "idle"].contains(view.accessibilityValue), "\(view.accessibilityValue ?? "nil")")

        // The timeline scrolls the whole viewport above the window: no layout, only the scroll.
        timeline.contentOffset.y = 1200
        view.updatePropertiesIfNeeded()
        #expect(!view.isShowingOnScreen)
        #expect(view.accessibilityValue == "idle", "the outer scroll did not stop it")

        timeline.contentOffset.y = 0
        view.updatePropertiesIfNeeded()
        #expect(![nil, "idle"].contains(view.accessibilityValue), "\(view.accessibilityValue ?? "nil")")

        // The inner viewport scrolls it out of its own visible part.
        viewport.contentOffset.y = 280
        view.updatePropertiesIfNeeded()
        #expect(!view.isShowingOnScreen)
        viewport.contentOffset.y = 0

        // A clipping view that is not a scroll view cuts it off as well.
        let clip = UIView(frame: CGRect(x: 0, y: 600, width: 390, height: 40))
        clip.clipsToBounds = true
        window.addSubview(clip)
        view.removeFromSuperview()
        view.frame = CGRect(x: 15, y: 60, width: 360, height: 203)
        clip.addSubview(view)
        #expect(!view.isShowingOnScreen, "it lies wholly below the clipping view's bounds")
        clip.bounds.size.height = 100
        #expect(view.isShowingOnScreen)
        view.removeFromSuperview()
        clip.removeFromSuperview()
        timeline.removeFromSuperview()
    }

    /// A paused stream's embed says Stopped, and follows its resume to Not live with no tap: the
    /// server says both on the embed's own socket.
    @Test(.timeLimit(.minutes(1)))
    func anEmbedOfAPausedStreamSaysStoppedUntilItIsResumed() async throws {
        let scope = TestURLProtocol.routeScope { request in
            try mockJSONResponse(status: 404, json: #"{"error":"Not found"}"#, for: request)
        }
        let sockets = ScriptedStreamSockets()
        let serverId = "sha256:embed-paused"
        let root = try await makeLiveStreamTestRoot(serverId: serverId, sockets: sockets)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.traitOverrides.appRootEnvironment = root
        window.isHidden = false
        let view = NativeMarkdownLiveStreamView()
        view.frame = CGRect(x: 15, y: 100, width: 360, height: 203)
        window.addSubview(view)
        view.apply(
            embed: MarkdownStreamEmbed(name: "sim", label: "Simulator", size: nil, serverID: serverId),
            renderingMode: .live,
            preferredDisplayWidth: 360
        )
        view.layoutIfNeeded()
        func settles(_ value: String) async -> Bool {
            await waitForMainActorCondition(timeout: .seconds(5)) {
                view.setNeedsUpdateProperties()
                view.updatePropertiesIfNeeded()
                return view.accessibilityValue == value
            }
        }
        func shownWords() -> [String] {
            view.allSubviews(of: UILabel.self).filter { label in
                sequence(first: label as UIView, next: { $0 === view ? nil : $0.superview }).allSatisfy { !$0.isHidden }
            }.compactMap(\.text)
        }

        let socket = try await sockets.socket(0)
        socket.hello(live: false, paused: true)
        #expect(await settles("paused"))
        #expect(shownWords().contains("Stopped"), "\(shownWords())")
        socket.state(live: false, paused: false)
        #expect(await settles("notLive"))
        #expect(shownWords().contains("Not live"), "\(shownWords())")
        #expect(sockets.count == 1, "the resume came on the same socket")

        view.removeFromSuperview()
        hideTestWindow(window)
        _ = await scope.settle()
        scope.end()
    }

    /// A tool row's live view keeps the last picture when the publish ends while the agent works,
    /// says so over it at the same height, and plays the next publish by itself.
    @Test(.timeLimit(.minutes(1)))
    func aToolRowsLiveViewKeepsItsLastPictureWhileNothingPublishes() async throws {
        let scope = TestURLProtocol.routeScope { request in
            try mockJSONResponse(status: 404, json: #"{"error":"Not found"}"#, for: request)
        }
        let sockets = ScriptedStreamSockets()
        let serverId = "sha256:embed-frozen"
        let root = try await makeLiveStreamTestRoot(serverId: serverId, sockets: sockets)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.traitOverrides.appRootEnvironment = root
        window.isHidden = false
        let row = LiveStreamTimelineRowContentView(configuration: LiveStreamTimelineRowConfiguration(
            tail: TimelineLiveStreamTail(stream: ToolLiveStream(name: "sim", label: "Simulator"), serverID: serverId)
        ))
        window.addSubview(row)
        let view = try #require(row.allSubviews(of: NativeMarkdownLiveStreamView.self).first)
        // The row at the height the timeline measures for it, as a self-sizing cell is.
        func measuredHeight() -> CGFloat {
            row.systemLayoutSizeFitting(
                CGSize(width: 390, height: UIView.layoutFittingCompressedSize.height),
                withHorizontalFittingPriority: .required,
                verticalFittingPriority: .fittingSizeLevel
            ).height
        }
        func layOut() {
            row.frame = CGRect(x: 0, y: 100, width: 390, height: measuredHeight())
            row.layoutIfNeeded()
            view.setNeedsUpdateProperties()
            view.updatePropertiesIfNeeded()
        }
        func settles(_ value: String) async -> Bool {
            await waitForMainActorCondition(timeout: .seconds(5)) {
                layOut()
                return view.accessibilityValue == value
            }
        }
        func shownWords() -> [String] {
            view.allSubviews(of: UILabel.self).filter { label in
                sequence(first: label as UIView, next: { $0 === view ? nil : $0.superview }).allSatisfy { !$0.isHidden }
            }.compactMap(\.text)
        }
        let frames = try ScriptedStreamSockets.h264Frames()
        layOut()

        let socket = try await sockets.socket(0)
        socket.hello(live: true)
        for frame in frames { socket.yield(frame) }
        #expect(await settles("live"))
        let liveHeight = measuredHeight()

        socket.state(live: false)
        #expect(await settles("frozen"))
        #expect(shownWords() == ["Paused · waiting for the agent"], "\(shownWords())")
        #expect(view.allSubviews(of: LiveStreamPictureView.self).allSatisfy { !$0.isHidden })
        #expect(measuredHeight() == liveHeight, "the row keeps its height")

        socket.state(live: true)
        for frame in frames.prefix(2) { socket.yield(frame) }
        #expect(await settles("live"))
        #expect(shownWords() == ["Live"], "\(shownWords())")
        #expect(sockets.count == 1)

        row.removeFromSuperview()
        hideTestWindow(window)
        _ = await scope.settle()
        scope.end()
    }

    @Test func tappingAnEmbedOpensItsStreamOnTheDocumentsServer() {
        let (root, recorder) = makeRecordingAppRoot()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.traitOverrides.appRootEnvironment = root
        let view = NativeMarkdownLiveStreamView()
        window.addSubview(view)
        view.apply(
            embed: MarkdownStreamEmbed(name: "sim", label: nil, size: nil, serverID: "server-1"),
            renderingMode: .live,
            preferredDisplayWidth: 360
        )
        #expect(view.accessibilityActivate())
        #expect(recorder.requests == [.pane(PaneLink(server: nil, route: .stream("sim")), sourceServerID: "server-1")])
        view.removeFromSuperview()
    }
}

private extension UIView {
    func allSubviews<T: UIView>(of type: T.Type) -> [T] {
        subviews.flatMap { subview in [subview as? T].compactMap { $0 } + subview.allSubviews(of: type) }
    }
}
