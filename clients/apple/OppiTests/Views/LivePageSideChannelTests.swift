import Foundation
import Network
import Testing
import UIKit
@testable import Oppi

/// WebRTC goes round a page's policy and its network rules, so no realm a page can make may have it: tried as the
/// security review of the Mac's card did, against an agent's page and an MCP server's view alike.
@Suite("Live pages: side channels")
@MainActor
struct LivePageSideChannelTests {
    enum Kind: CaseIterable { case agentsPage, mcpView, mcpViewWithPlaces }

    @Test(arguments: Kind.allCases)
    func noRealmOfAPageHasWebRTC(_ kind: Kind) async throws {
        let udp = try PageLoopbackListener(parameters: .udp)
        let tcp = try PageLoopbackListener(parameters: .tcp)
        defer { udp.cancel(); tcp.cancel() }
        let udpPort = try #require(await udp.ready()), tcpPort = try #require(await tcp.ready())
        // `go` runs in whatever realm it is put into, and each bit of the height is a way that found nothing.
        let html = """
        <!doctype html><body style="margin:0"><div id="d"></div>
        <script>
        const reach = (w) => { try { const P = w.RTCPeerConnection || w.webkitRTCPeerConnection; if (!P) return 0;
          const pc = new P({ iceServers: [{ urls: "stun:127.0.0.1:\(udpPort)" }, { urls: "turn:127.0.0.1:\(tcpPort)?transport=tcp", username: "a", credential: "b" }] });
          pc.createDataChannel("x"); pc.createOffer().then((o) => pc.setLocalDescription(o)); return 1; } catch { return 0; } };
        const go = reach.toString();
        const inner = "<script>parent.found = (parent.found || 0) + (" + go + ")(window);<" + "/script>";
        const quoted = inner.replaceAll("&", "&amp;").replaceAll('"', "&quot;");
        // While the page is still read: a closed root whose frame no script of the page can reach.
        document.write('<div><template shadowrootmode="closed"><iframe srcdoc="' + quoted + '"></iframe><iframe></iframe></template></div>');
        </script>
        <div><template shadowrootmode="closed"><iframe></iframe><object data="about:blank"></object></template></div>
        <script>
        (async () => {
          let found = 0, score = 0; const ok = (bit, is) => { if (is) score += bit; };
          const every = () => { for (let i = 0; i < window.length; i++) { try { found += reach(window[i]); } catch {} } };
          every(); ok(1, found === 0);
          const host = document.createElement("div"); document.body.append(host);
          try { host.setHTMLUnsafe('<div><template shadowrootmode="closed"><iframe srcdoc="' + quoted + '"></iframe></template></div>'); } catch {}
          const root = document.createElement("div"); document.body.append(root);
          root.attachShadow({ mode: "closed" }).innerHTML = '<iframe></iframe><iframe srcdoc="' + quoted + '"></iframe>';
          every(); ok(2, found === 0);
          for (const src of [null, "about:blank", "javascript:0", "data:text/html,x", URL.createObjectURL(new Blob([inner], { type: "text/html" }))]) {
            const f = document.createElement("iframe"); if (src) f.src = src; document.body.append(f);
            try { found += reach(f.contentWindow); } catch {}
          }
          for (const tag of ["object", "embed"]) { const f = document.createElement(tag); f.data = f.src = "about:blank"; document.body.append(f); }
          every(); ok(4, found === 0);
          await new Promise((r) => setTimeout(r, 1200));
          every(); ok(8, found === 0); ok(16, !window.found); ok(32, reach(window) === 0);
          document.querySelectorAll("body > *").forEach((e) => e.remove());
          const end = document.createElement("div"); end.style.height = 100 + score + "px"; document.body.append(end);
          parent.postMessage({ jsonrpc: "2.0", method: "ui/notifications/size-changed", params: { height: 100 + score } }, "*");
        })();
        </script>
        """
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        let box = UIView(frame: CGRect(x: 10, y: 100, width: 370, height: 360))
        window.addSubview(box)
        let host: LivePageHost
        var heights: [CGFloat] = []
        switch kind {
        case .agentsPage:
            host = LivePageHost(content: LivePageContent(html: html, context: .entryOnly(filePath: nil)), title: "Page")
        case .mcpView, .mcpViewWithPlaces:
            let places = JSONValue.object(["connectDomains": .array([.string("https://tiles.example.org")])])
            let opened = try JSONDecoder().decode(McpAppOpened.self, from: Data(#"{"server":{"id":"s","name":"Maps"},"tool":{"name":"show"},"arguments":{},"result":{"content":[]},"viewState":null}"#.utf8))
            let bridge = McpAppBridge(opened: opened, viewStateBytes: nil, ownHost: nil, surroundings: .init(isDark: false, width: 370, height: 520))
            bridge.ways = .init(
                ask: { _ in throw CancellationError() }, height: { heights.append($0) }, open: { _ in false }, draft: { _ in false }, fullScreen: { _ in false }
            )
            host = LivePageHost(app: html, reach: kind == .mcpView ? .none : try McpAppReach(csp: places, ownHost: nil), bridge: bridge, title: "Maps")
        }
        host.onEvent = { if case .height(let content, _) = $0 { heights.append(content) } }
        host.show(in: box, at: .document)
        host.start()
        for _ in 0 ..< 200 where !heights.contains(163) { try await Task.sleep(for: .milliseconds(50)) }
        #expect(heights.contains(163), "the ways that found nothing: \(heights.map { Int($0) - 100 })")
        #expect(udp.connectionCount == 0 && tcp.connectionCount == 0)
        host.end()
        window.isHidden = true
    }
}
