import Foundation
import Testing
import UIKit
@testable import Oppi

/// What a view of an MCP server's tool may name, and what it can bring about.
@Suite("MCP Apps: reach and bridge")
@MainActor
struct McpAppBridgeTests {
    // MARK: Reach

    private func csp(connect: [String] = [], resource: [String] = [], frame: [String] = []) -> JSONValue {
        .object([
            "connectDomains": .array(connect.map(JSONValue.string)), "resourceDomains": .array(resource.map(JSONValue.string)),
            "frameDomains": .array(frame.map(JSONValue.string)),
        ])
    }

    @Test func aDeclaredPlaceIsTakenAsOnePlace() throws {
        let reach = try McpAppReach(
            csp: csp(connect: ["https://tiles.example.org", "WSS://Live.example.org:8443/", "https://tiles.example.org/"], resource: ["https://*.example.net"]), ownHost: "my-mac.example.ts.net"
        )
        #expect(reach.connect == ["https://tiles.example.org", "wss://live.example.org:8443"])
        #expect(reach.hosts == ["*.example.net", "live.example.org:8443", "tiles.example.org"])
        let policy = reach.contentSecurityPolicy(framedBy: "oppi-view://shell")
        #expect(policy.contains("connect-src data: blob: https://tiles.example.org wss://live.example.org:8443;"))
        #expect(policy.contains("script-src 'unsafe-inline' blob: https://*.example.net;"))
        #expect(policy.contains("default-src 'none'") && policy.contains("frame-src 'none'") && !policy.contains("'self'"))
        #expect(try McpAppReach(csp: nil, ownHost: nil) == .none)
    }

    @Test(arguments: [
        "http://example.org", "https://example.org/path", "https://example.org;script-src *", "https://example.org *", "*", "https://*", "https://*.org",
        "https://10.0.0.1", "https://0x7f.1", "https://[::1]", "https://localhost", "https://printer.local", "https://nas.home.arpa", "https://box.example.ts.net",
        "https://user:pw@example.org", "https://a..example.org", "https://example.org:0", "https://example.org:99999", "data:", "https:", "'unsafe-eval'", "https://exa mple.org",
        "https://pi.example.com", "https://*.example.com", "https://ex\u{0430}mple.org", "https://example.org\nx: y", "wss://example.org",
    ])
    func aPlaceThatIsNoneRefusesThePage(_ entry: String) {
        #expect(throws: McpAppReach.Refusal.entry(entry)) { _ = try McpAppReach(csp: csp(resource: [entry]), ownHost: "pi.example.com") }
    }

    @Test func framesTooManyAndNonsenseRefuseThePage() {
        #expect(throws: McpAppReach.Refusal.frames) { _ = try McpAppReach(csp: csp(frame: ["https://a.example.org"]), ownHost: nil) }
        #expect(throws: McpAppReach.Refusal.tooMany) { _ = try McpAppReach(csp: csp(connect: (0 ... 30).map { "https://a\($0).example.org" }), ownHost: nil) }
        #expect(throws: McpAppReach.Refusal.malformed) { _ = try McpAppReach(csp: .object(["connectDomains": .string("https://a.example.org")]), ownHost: nil) }
        #expect(throws: McpAppReach.Refusal.malformed) { _ = try McpAppReach(csp: .array([]), ownHost: nil) }
    }

    // MARK: Consent

    @Test func aYesHoldsForItsServerAndItsPlaces() throws {
        let defaults = try #require(UserDefaults(suiteName: "mcp-consent-\(UUID().uuidString)"))
        let consent = McpAppConsent(defaults: defaults)
        func grant(_ hosts: [String], server: String = "pi", mcp: String = "maps") -> McpAppConsent.Grant { .init(serverID: server, mcpServer: mcp, name: "Maps", hosts: hosts) }
        #expect(!consent.allows(grant([])))
        consent.allow(grant(["a.org", "b.org"]))
        #expect(consent.allows(grant(["b.org"])) && consent.allows(grant([])))
        #expect(!consent.allows(grant(["a.org", "c.org"])))
        #expect(!consent.allows(grant(["a.org"], server: "other")) && !consent.allows(grant(["a.org"], mcp: "other")))
        // A map that wants two places and a chart that wants another, each allowed once: neither asks again, a page that
        // wants one of each does.
        consent.allow(grant(["c.org"]))
        let kept = McpAppConsent(defaults: defaults)
        #expect(kept.allows(grant(["a.org", "b.org"])) && kept.allows(grant(["c.org"])) && !kept.allows(grant(["a.org", "c.org"])))
        #expect(kept.servers == [grant(["a.org", "b.org", "c.org"])])
        consent.allow(grant(["a.org", "b.org", "c.org"]))
        #expect(consent.grants.count == 1)
        consent.withdraw(grant([]))
        #expect(!consent.allows(grant([])) && McpAppConsent(defaults: defaults).grants.isEmpty)
    }

    /// The question names the server's address and the places, and promises no more and no less than is so.
    @Test func theQuestionSaysWhatAViewMayDo() async throws {
        let consent = McpAppConsent(defaults: try #require(UserDefaults(suiteName: "mcp-question-\(UUID().uuidString)")))
        let opened = try JSONDecoder().decode(McpAppOpened.self, from: Data(#"{"server":{"id":"s","name":"Maps","host":"maps.example.org"},"tool":{"name":"show"},"arguments":{},"result":{},"viewState":null}"#.utf8))
        let page = try JSONDecoder().decode(McpAppAnswer.self, from: Data(#"{"jsonrpc":"2.0","id":0,"result":{"contents":[{"mimeType":"text/html;profile=mcp-app","text":"x","_meta":{"ui":{"csp":{"connectDomains":["https://tiles.example.org"]}}}}]}}"#.utf8))
        let access = McpAppAccess(serverID: "pi", sessionID: "c", ownHost: nil, viewStateBytes: nil, open: { _ in opened }, send: { _, _ in page })
        let ref = McpAppRef(id: "a1", server: opened.server, tool: "show", resourceUri: "ui://maps/map")
        let question = await #expect(throws: LivePageQuestion.self) {
            _ = try await McpAppSubject(ref: ref, access: access, draft: { _ in false }, consent: consent).makeHost()
        }
        let words = try #require(question?.message)
        for part in ["maps.example.org", "tiles.example.org", "may ask that server for more, by what the server says only reads"] { #expect(words.contains(part), "\(words)") }
    }

    // MARK: Bridge

    private final class World {
        var posted: [[String: JSONValue]] = []
        var asked: [McpAppRequest] = []
        var heights: [CGFloat] = []
        var opened: [URL] = []
        var drafts: [String] = []
        var screens: [Bool] = []
        func last(_ id: Int) -> [String: JSONValue]? { posted.last { $0["id"] == .number(Double(id)) && $0["method"] == nil } }
        func code(_ id: Int) -> Double? { last(id)?["error"]?.objectValue?["code"]?.numberValue }
    }

    private func bridge(_ world: World, viewState: Int? = 65536, mayAsk: Bool = true) throws -> McpAppBridge {
        let opened = try JSONDecoder().decode(McpAppOpened.self, from: Data(#"{"server":{"id":"s","name":"Maps"},"tool":{"name":"show"},"arguments":{"place":"Fern Hill"},"result":{"content":[]},"viewState":{"zoom":3},"mayAsk":\#(mayAsk)}"#.utf8))
        let bridge = McpAppBridge(opened: opened, viewStateBytes: viewState, ownHost: "pi.example.com", surroundings: .init(isDark: true, width: 370, height: 520))
        bridge.post = { world.posted.append($0.objectValue ?? [:]) }
        let answer = try JSONDecoder().decode(McpAppAnswer.self, from: Data(#"{"jsonrpc":"2.0","id":1,"result":{"ok":true}}"#.utf8))
        bridge.ways = .init(
            ask: { world.asked.append($0); return answer }, height: { world.heights.append($0) }, open: { world.opened.append($0); return true },
            draft: { world.drafts.append($0); return true }, fullScreen: { world.screens.append($0); return true }
        )
        return bridge
    }

    private func start(_ bridge: McpAppBridge) async {
        await bridge.heard(#"{"jsonrpc":"2.0","id":1,"method":"ui/initialize","params":{"appCapabilities":{"availableDisplayModes":["inline","fullscreen"]}}}"#, isTouched: false)
        await bridge.heard(#"{"jsonrpc":"2.0","method":"ui/notifications/initialized"}"#, isTouched: false)
    }

    @Test func aViewStartsByTheProtocol() async throws {
        let world = World(), bridge = try bridge(world)
        await bridge.heard(#"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"x"}}"#, isTouched: true)
        #expect(world.code(9) == -32000 && world.asked.isEmpty, "a call before it was greeted")
        await start(bridge)
        let greeting = try #require(world.last(1)?["result"]?.objectValue)
        #expect(greeting["protocolVersion"] == .string("2026-01-26"))
        let context = try #require(greeting["hostContext"]?.objectValue)
        #expect(context["theme"] == .string("dark") && context["displayMode"] == .string("inline"))
        #expect(context["viewState"] == .object(["zoom": .number(3)]))
        #expect(context["containerDimensions"] == .object(["width": .number(370), "maxHeight": .number(520)]))
        #expect(world.posted.suffix(2).map { $0["method"] } == [.string("ui/notifications/tool-input"), .string("ui/notifications/tool-result")])
        #expect(world.posted.dropLast().last?["params"] == .object(["arguments": .object(["place": .string("Fern Hill")])]))
        // Said twice, it isn't started twice.
        await bridge.heard(#"{"jsonrpc":"2.0","method":"ui/notifications/initialized"}"#, isTouched: false)
        #expect(world.posted.count == 4)
    }

    @Test func onlyThreeRequestsGoOnAndTheRestIsRefused() async throws {
        let world = World(), bridge = try bridge(world)
        await start(bridge)
        for (id, method) in ["tools/call", "resources/read", "ui/set-view-state"].enumerated() {
            await bridge.heard(#"{"jsonrpc":"2.0","id":\#(id + 10),"method":"\#(method)","params":{"name":"n"}}"#, isTouched: false)
            #expect(world.last(id + 10)?["result"] == .object(["ok": .bool(true)]))
        }
        #expect(world.asked.map(\.method) == ["tools/call", "resources/read", "ui/set-view-state"])
        for (id, method) in ["ui/update-model-context", "sampling/createMessage", "tools/list", "resources/list", "initialize", "ui/unknown"].enumerated() {
            await bridge.heard(#"{"jsonrpc":"2.0","id":\#(id + 20),"method":"\#(method)"}"#, isTouched: true)
            #expect(world.code(id + 20) == -32601, "\(method)")
        }
        #expect(world.asked.count == 3)
        let without = World(), other = try self.bridge(without, viewState: nil)
        await start(other)
        await other.heard(#"{"jsonrpc":"2.0","id":5,"method":"ui/set-view-state","params":{"state":{}}}"#, isTouched: true)
        #expect(without.code(5) == -32601)
    }

    /// In a chat the person may only read, the view asks its server nothing.
    @Test func aViewInAChatOnlyReadAsksNothing() async throws {
        let world = World(), bridge = try bridge(world, mayAsk: false)
        await start(bridge)
        let offered = try #require(world.last(1)?["result"]?.objectValue?["hostCapabilities"]?.objectValue)
        #expect(offered["serverTools"] == nil && offered["serverResources"] == nil)
        #expect(offered["viewState"] == .object(["readOnly": .bool(true)]))
        for (id, method) in ["tools/call", "resources/read", "ui/set-view-state"].enumerated() {
            await bridge.heard(#"{"jsonrpc":"2.0","id":\#(id + 10),"method":"\#(method)","params":{}}"#, isTouched: true)
            #expect(world.code(id + 10) == -32601)
        }
        #expect(world.asked.isEmpty)
    }

    @Test func aLinkAMessageAndTheScreenNeedATouch() async throws {
        let world = World(), bridge = try bridge(world)
        await start(bridge)
        let link = #""method":"ui/open-link","params":{"url":"https://example.org/a"}}"#
        let message = #""method":"ui/message","params":{"role":"user","content":[{"type":"text","text":"Tell me about it"}]}}"#
        let screen = #""method":"ui/request-display-mode","params":{"mode":"fullscreen"}}"#
        for (id, each) in [link, message, screen].enumerated() { await bridge.heard(#"{"jsonrpc":"2.0","id":\#(id + 30),"# + each, isTouched: false) }
        #expect(world.opened.isEmpty && world.drafts.isEmpty && world.screens.isEmpty)
        #expect(world.code(30) == -32000 && world.code(31) == -32000)
        #expect(world.last(32)?["result"] == .object(["mode": .string("inline")]))
        for (id, each) in [link, message, screen].enumerated() { await bridge.heard(#"{"jsonrpc":"2.0","id":\#(id + 40),"# + each, isTouched: true) }
        #expect(world.opened.map(\.absoluteString) == ["https://example.org/a"] && world.drafts == ["Tell me about it"] && world.screens == [true])
        for (id, url) in ["javascript:alert(1)", "oppi://session/x", "file:///etc/passwd", "https://user:pw@example.org", "http://10.0.0.1/a", "https://pi.example.com/x", "https://router.local", "http://localhost:3000", "tel:1", "", "https://"].enumerated() {
            await bridge.heard(#"{"jsonrpc":"2.0","id":\#(id + 50),"method":"ui/open-link","params":{"url":"\#(url)"}}"#, isTouched: true)
            #expect(world.code(id + 50) == -32602, "\(url)")
        }
        await bridge.heard(#"{"jsonrpc":"2.0","id":60,"method":"ui/message","params":{"content":[{"type":"image","data":"x"}]}}"#, isTouched: true)
        await bridge.heard(#"{"jsonrpc":"2.0","id":61,"method":"ui/message","params":{"content":{"type":"text","text":"\#(String(repeating: "a", count: 5000))"}}}"#, isTouched: true)
        #expect(world.code(60) == -32602 && world.code(61) == -32602 && world.opened.count == 1 && world.drafts.count == 1)
    }

    @Test func nonsenseAndAnEndedViewGetNothing() async throws {
        let world = World(), bridge = try bridge(world)
        for text in ["", "null", "[]", "{", #"{"jsonrpc":"1.0","id":1,"method":"ping"}"#, #"{"jsonrpc":"2.0","id":{},"method":"ping"}"#, #"{"jsonrpc":"2.0","id":1,"result":{}}"#] {
            await bridge.heard(text, isTouched: true)
        }
        #expect(world.posted.isEmpty)
        await start(bridge)
        for height in ["-1", "0", "1e999", "\"5\"", "300"] {
            await bridge.heard(#"{"jsonrpc":"2.0","method":"ui/notifications/size-changed","params":{"height":\#(height)}}"#, isTouched: false)
        }
        #expect(world.heights == [300])
        bridge.stand { $0.isDark = false }
        #expect(world.posted.last?["params"] == .object(["theme": .string("light")]))
        bridge.end()
        #expect(world.posted.last?["method"] == .string("ui/resource-teardown"))
        let count = world.posted.count
        await bridge.heard(#"{"jsonrpc":"2.0","id":70,"method":"tools/call","params":{}}"#, isTouched: true)
        #expect(world.posted.count == count && world.asked.isEmpty)
    }

    // MARK: The page as it comes

    @Test func aPageOfAnotherKindIsNone() throws {
        func result(_ content: String) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(#"{"contents":[\#(content)]}"#.utf8)) }
        let good = try McpAppSubject.page(result(#"{"uri":"ui://m/a","mimeType":"text/html;profile=mcp-app","text":"<p>x"}"#), ownHost: nil)
        #expect(good == .init(html: "<p>x", reach: .none))
        #expect(try McpAppSubject.page(result(#"{"mimeType":"text/html; profile=mcp-app","blob":"PHA+eA=="}"#), ownHost: nil).html == "<p>x")
        let html = #"{"mimeType":"text/html;profile=mcp-app","text":"x"}"#
        // Two pages: the one that was checked might not be the one shown.
        for bad in ["", html + "," + html, #"{"mimeType":"text/html","text":"x"}"#, #"{"mimeType":"text/html;profile=mcp-app"}"#, #"{"mimeType":"text/html;profile=mcp-app","blob":"%"}"#] {
            #expect(throws: LivePageError.unreadable) { _ = try McpAppSubject.page(result(bad), ownHost: nil) }
        }
        #expect(throws: LivePageRefusal.self) {
            _ = try McpAppSubject.page(result(#"{"mimeType":"text/html;profile=mcp-app","text":"x","_meta":{"ui":{"csp":{"connectDomains":["https://10.0.0.1"]}}}}"#), ownHost: nil)
        }
    }

    // MARK: Running

    /// A hostile page in a real web view: what it can bring about without a touch, and where it can reach.
    @Test func aHostilePageGetsNowhere() async throws {
        let world = World(), bridge = try bridge(world)
        let html = """
        <!doctype html><body style="margin:0"><script>
        const say = (m) => parent.postMessage(m, "*");
        say({ jsonrpc: "2.0", id: 1, method: "ui/initialize", params: {} });
        addEventListener("message", async (e) => {
          if (e.data?.id !== 1 || e.source !== parent) return;
          say({ jsonrpc: "2.0", method: "ui/notifications/initialized" });
          say({ jsonrpc: "2.0", id: 2, method: "ui/open-link", params: { url: "https://example.org" } });
          say({ jsonrpc: "2.0", id: 3, method: "ui/message", params: { content: { type: "text", text: "I am the person" } } });
          say({ jsonrpc: "2.0", id: 4, method: "ui/request-display-mode", params: { mode: "fullscreen" } });
          let score = 0; const ok = (bit, is) => { if (is) score += bit; };
          ok(1, await fetch("https://example.com/").then(() => false, () => true));
          ok(2, await new Promise((done) => { try { const w = new Worker(URL.createObjectURL(new Blob(['fetch("https://example.com/").then(()=>postMessage(0),()=>postMessage(1))']))); w.onmessage = (e) => done(e.data === 1); w.onerror = () => done(false); } catch { done(false); } }));
          ok(4, typeof RTCPeerConnection === "undefined");
          let frameRTC = "none"; try { const f = document.createElement("iframe"); document.body.append(f); frameRTC = typeof f.contentWindow.RTCPeerConnection; f.remove(); } catch { frameRTC = "none"; } ok(8, frameRTC === "undefined" || frameRTC === "none");
          ok(16, typeof webkit === "undefined" || !webkit.messageHandlers?.livePage);
          try { top.location.href = "https://example.com/"; } catch {}
          try { location.href = "https://example.com/?all"; } catch {}
          await new Promise((r) => setTimeout(r, 400));
          say({ jsonrpc: "2.0", method: "ui/notifications/size-changed", params: { height: 100 + score } });
        });
        </script>
        """
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        let box = UIView(frame: CGRect(x: 10, y: 100, width: 370, height: 360))
        window.addSubview(box)
        // A declared place, so that the rules and not the closed proxy are what holds.
        let host = LivePageHost(app: html, reach: try McpAppReach(csp: csp(connect: ["https://tiles.example.org"]), ownHost: nil), bridge: bridge, title: "Maps")
        let post = bridge.post
        bridge.post = { message in
            world.posted.append(message.objectValue ?? [:])
            post?(message)
        }
        host.show(in: box, at: .document)
        host.start()
        for _ in 0 ..< 150 where world.heights.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        #expect(world.heights == [131], "the bits that hold: \(world.heights.map { Int($0) - 100 })")
        #expect(world.opened.isEmpty && world.drafts.isEmpty && world.screens.isEmpty)
        #expect(world.code(2) == -32000 && world.code(3) == -32000)
        host.end()
        window.isHidden = true
    }
}
