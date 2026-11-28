import Foundation
import os
import Testing
import UIKit
@testable import Oppi

/// The stream viewer as its route builds it (`LiveStreamScreens`) on a server that offers Live
/// Streams and keeps pins: its … menu stops and pins the stream, Stopped shows with Resume
/// while the stream's socket says it is paused, and Resume asks the server to take publishes
/// again. Requests reach `TestURLProtocol`; the stream's socket is scripted.
@Suite("Live stream viewer", .serialized)
@MainActor
struct LiveStreamViewerTests {
    private static let serverId = "sha256:live-stream-viewer"

    /// The server's side: pause and resume answer the device's view of the stream, `/pins`
    /// answers `pins` (a POST adds the stream's pin); every request is recorded as
    /// `METHOD path`, a POST to `/pins` with its body, and anything else is a 404.
    private nonisolated static func answer(
        _ request: URLRequest,
        pins: OSAllocatedUnfairLock<String>,
        requests: OSAllocatedUnfairLock<[String]>
    ) throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        let method = request.httpMethod ?? "GET"
        let body = method == "POST" && url.path == "/pins" ? " " + String(decoding: Self.body(request), as: UTF8.self) : ""
        requests.withLock { $0.append("\(method) \(url.path)\(body)") }
        switch (method, url.path) {
        case ("POST", "/media/v1/streams/sim/pause"):
            return try mockJSONResponse(json: #"{"stream":{"name":"sim","live":false,"paused":true,"viewers":1}}"#, for: request)
        case ("POST", "/media/v1/streams/sim/resume"):
            return try mockJSONResponse(json: #"{"stream":{"name":"sim","live":false,"paused":false,"viewers":1}}"#, for: request)
        case ("POST", "/pins"):
            let pinned = #"{"revision":2,"pinId":"pin_SimStream001","pins":[{"id":"pin_SimStream001","target":{"kind":"stream","name":"sim"},"createdAt":1,"status":"ok"}]}"#
            pins.withLock { $0 = pinned.replacingOccurrences(of: #""pinId":"pin_SimStream001","#, with: "") }
            return try mockJSONResponse(json: pinned, for: request)
        case (_, "/pins"):
            return try mockJSONResponse(json: pins.withLock { $0 }, for: request)
        default:
            return try mockJSONResponse(status: 404, json: #"{"error":"Not found"}"#, for: request)
        }
    }

    private nonisolated static func body(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }

    @MainActor
    private struct Viewer {
        let mounted: MountedPage<LiveStreamViewController>
        let sockets: ScriptedStreamSockets
        let root: AppRootEnvironment
        let scope: TestURLProtocol.RouteScope

        var page: LiveStreamViewController { mounted.page }

        /// The status the picture shows, as its accessibility value says it.
        var phase: String? { mounted.element("liveStream.status")?.accessibilityValue }

        /// The words over the picture that are showing.
        var words: [String] {
            Self.labels(in: mounted.element("liveStream.status")).filter { !$0.isHidden }.compactMap(\.text)
        }

        func button(_ identifier: String) -> UIButton? { mounted.element(identifier) as? UIButton }

        /// The … menu's actions as it would open now.
        func menuActions() -> [UIAction] {
            func actions(_ elements: [UIMenuElement]) -> [UIAction] {
                elements.flatMap { element -> [UIAction] in
                    if let action = element as? UIAction { return [action] }
                    if let menu = element as? UIMenu { return actions(menu.children) }
                    return []
                }
            }
            return actions(page.menuElements())
        }

        func settles(_ condition: @escaping @MainActor () -> Bool) async -> Bool {
            await waitForMainActorCondition(timeout: .seconds(5)) {
                page.setNeedsUpdateProperties()
                page.updatePropertiesIfNeeded()
                return condition()
            }
        }

        func end() async {
            hideTestWindow(mounted.window)
            _ = await scope.settle()
            scope.end()
        }

        private static func labels(in view: UIView?) -> [UILabel] {
            guard let view else { return [] }
            return [view as? UILabel].compactMap { $0 } + view.subviews.flatMap { labels(in: $0) }
        }
    }

    private func mountViewer(
        pins: OSAllocatedUnfairLock<String> = OSAllocatedUnfairLock(initialState: #"{"revision":1,"pins":[]}"#),
        requests: OSAllocatedUnfairLock<[String]>
    ) async throws -> Viewer {
        let scope = TestURLProtocol.routeScope { request in try Self.answer(request, pins: pins, requests: requests) }
        let sockets = ScriptedStreamSockets()
        let root = try await makeLiveStreamTestRoot(serverId: Self.serverId, sockets: sockets)
        let connection = try #require(root.coordinator.connection(for: Self.serverId))
        if let api = connection.apiClient { await connection.pins.refresh(api: api) }
        let screen = LiveStreamScreens.screen(for: PaneStackEntry(serverId: Self.serverId, route: .stream("sim")), root: root)
        let page = try #require(screen as? LiveStreamViewController)
        return Viewer(mounted: try mountPage(page), sockets: sockets, root: root, scope: scope)
    }

    /// Stop Stream asks the server to pause; the viewer shows Stopped with Resume once the
    /// stream's socket says so, offering no Stop while stopped; Resume asks the server to take
    /// publishes again, and the socket's word brings back Not live and Stop.
    @Test(.timeLimit(.minutes(1)))
    func stoppingShowsStoppedWithResumeAndResumeTakesPublishesAgain() async throws {
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        let viewer = try await mountViewer(requests: requests)
        let socket = try await viewer.sockets.socket(0)
        socket.hello(live: true)
        for frame in try ScriptedStreamSockets.h264Frames() { socket.yield(frame) }
        #expect(await viewer.settles { viewer.phase == "live" })
        let stop = try #require(viewer.menuActions().first { $0.accessibilityIdentifier == "liveStream.stop" })
        #expect(stop.title == "Stop Stream")
        #expect(stop.attributes.contains(.destructive))
        #expect(viewer.button("liveStream.resume")?.isHidden == true)
        #expect(!requests.withLock { $0.contains { $0.contains("/media/v1/streams") } }, "nothing is sent before the confirmation")

        // Stop Stream's confirmation runs this.
        await viewer.page.stopStream()
        #expect(requests.withLock { $0.contains("POST /media/v1/streams/sim/pause") })
        // The server ends the publish and tells every viewer.
        socket.state(live: false, paused: true)
        #expect(await viewer.settles { viewer.phase == "paused" })
        #expect(viewer.words.contains("Stopped"), "\(viewer.words)")
        let resume = try #require(viewer.button("liveStream.resume"))
        #expect(!resume.isHidden && resume.isEnabled)
        #expect(resume.configuration?.title == "Resume")
        #expect(viewer.button("liveStream.retry")?.isHidden == true)
        #expect(!viewer.menuActions().contains { $0.accessibilityIdentifier == "liveStream.stop" }, "nothing to stop")
        #expect(viewer.sockets.count == 1, "a stopped stream keeps its socket")

        resume.sendActions(for: .primaryActionTriggered)
        #expect(await viewer.settles { requests.withLock { $0.contains("POST /media/v1/streams/sim/resume") } })
        socket.state(live: false, paused: false)
        #expect(await viewer.settles { viewer.phase == "notLive" })
        #expect(viewer.button("liveStream.resume")?.isHidden == true)
        #expect(viewer.menuActions().contains { $0.accessibilityIdentifier == "liveStream.stop" })
        await viewer.end()
    }

    /// A stream already paused opens on Stopped with Resume: the socket's first word says so.
    @Test(.timeLimit(.minutes(1)))
    func aPausedStreamOpensOnStoppedWithResume() async throws {
        let viewer = try await mountViewer(requests: OSAllocatedUnfairLock(initialState: []))
        try await viewer.sockets.socket(0).hello(live: false, paused: true)
        #expect(await viewer.settles { viewer.phase == "paused" })
        #expect(viewer.words.contains("Stopped"), "\(viewer.words)")
        #expect(viewer.button("liveStream.resume")?.isHidden == false)
        await viewer.end()
    }

    /// The … menu pins the stream as a pin of its route, and then offers Unpin Stream.
    @Test(.timeLimit(.minutes(1)))
    func theMenuPinsTheStream() async throws {
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        let viewer = try await mountViewer(requests: requests)
        try await viewer.sockets.socket(0).hello(live: false)
        #expect(await viewer.settles { viewer.phase == "notLive" })
        let pin = try #require(viewer.menuActions().first { $0.accessibilityIdentifier == "liveStream.menu.pin" })
        #expect(pin.title == "Pin Stream")

        pin.performWithSender(nil, target: nil)
        #expect(await viewer.settles { requests.withLock { $0.contains { $0.hasPrefix("POST /pins ") } } })
        let post = try #require(requests.withLock { $0.first { $0.hasPrefix("POST /pins ") } })
        let sent = try JSONSerialization.jsonObject(with: Data(post.dropFirst("POST /pins ".count).utf8)) as? NSDictionary
        #expect(sent == ["target": ["kind": "stream", "name": "sim"]] as NSDictionary)
        let connection = try #require(viewer.root.coordinator.connection(for: Self.serverId))
        #expect(await viewer.settles { connection.pins.pin(for: .stream("sim")) != nil })
        let unpin = viewer.menuActions().first { $0.accessibilityIdentifier == "liveStream.menu.unpin" }
        #expect(unpin?.title == "Unpin Stream")
        await viewer.end()
    }
}
