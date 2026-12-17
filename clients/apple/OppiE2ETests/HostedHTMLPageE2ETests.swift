import Foundation
import XCTest

/// Paired-server proof that plain three.js pages, written the way the three.js
/// docs and examples write them, run hosted on their own `oppi-view://` origin
/// and offline on the bundled three.js, from every way in: a chat link to a
/// host file outside the workspace, the chat's Files panel, and the link a
/// note's `![[index.html]]` makes. Run through
/// `clients/apple/scripts/e2e.sh --native --only-testing OppiE2ETests/HostedHTMLPageE2ETests`.
///
/// Three pages share one scene: `index.html` (the owner's stage demo with
/// bare `three` imports and no Oppi helper, reading a sibling file),
/// `cdn.html` (unpkg and jsDelivr URLs) and `map.html` (its own standard
/// import map and a module file). Each prints its load status and a probe
/// line counting the orbit drags, pinch zooms and shape taps its own handlers
/// saw. A fourth page steers on raw touch events.
@MainActor
final class HostedHTMLPageE2ETests: E2ETestCase {
    nonisolated(unsafe) private var workspaceName = ""
    nonisolated(unsafe) private var hostFolder = ""

    override var e2eStartsInAutoCreatedChat: Bool { true }
    override var e2eRequiresFreshLaunch: Bool { true }
    override var e2eAutoOpenWorkspaceName: String { workspaceName }

    override func configureE2ELaunch(_ application: XCUIApplication) {
        application.launchEnvironment["OPPI_E2E_AUTO_CREATE_SESSION"] = "1"
        application.launchEnvironment["OPPI_E2E_DIAGNOSTICS"] = "1"
    }

    override func seedE2EFixtures() throws {
        let suffix = UUID().uuidString.prefix(8).lowercased()
        workspaceName = "hosted-page-\(suffix)"
        // The chat's workspace holds a copy for the Files panel.
        let workspaceFiles = try writeFixtureFolder("hosted-page-ws-\(suffix)", files: Self.pageFiles)
        _ = try createLabWorkspace(named: workspaceName, hostMount: workspaceFiles.hostMount)
        // A folder no workspace mounts: every page there is a plain host file.
        hostFolder = try writeFixtureFolder("stage-demo-host-\(suffix)", files: Self.pageFiles + [
            ("game.html", Self.gamePage),
            ("notes.md", Self.note),
        ]).folder
    }

    // MARK: Tests

    func testAHostFileChatLinkRunsTheStageDemoAndItsTouchesPickAndAnnotate() throws {
        try postLinks([
            "[[\(hostFolder)/index.html|Open the stage demo]]",
            "[[\(hostFolder)/cdn.html|Open the CDN page]]",
            "[[\(hostFolder)/map.html|Open the import map page]]",
            "[[\(hostFolder)/game.html|Open the steering game]]",
        ].joined(separator: "\n\n"))
        openChatLink("Open the stage demo")
        try expectThreeDRender(screenshot: "hosted-page-a-host-link", sibling: true)

        // Orbit drag, a tap on the middle shape and a pinch reach the page's own handlers.
        try expectTouchesReachThePage(screenshot: "hosted-page-a-touch")

        // Pick Element selects a rendered element and opens a targeted Comment.
        tap(app.buttons["fullscreen-code.pick.menu"], named: "Pick menu")
        tapMenuItem("Pick Element")
        let title = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'three.js demo'")).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 5), "The page title is not on screen: \(app.debugDescription)")
        title.tap()
        tap(app.buttons["fullscreen-code.pick.comment"], named: "picked element's Comment", timeout: 10)
        XCTAssertTrue(
            app.descendants(matching: .any)["review-comment.inline-composer"].waitForExistence(timeout: 10),
            "Comment on a picked element did not open the composer: \(app.debugDescription)"
        )
        try saveLabScreenshot(name: "hosted-page-a-pick-comment")
        tap(app.descendants(matching: .any)["review-comment.inline-dismiss"], named: "composer close")
        XCTAssertTrue(
            app.descendants(matching: .any)["review-comment.inline-composer"].waitUntilGone(timeout: 5),
            "The comment composer did not close"
        )
        // A keyboard stays up after the composer closes, over the Pick menu: leave
        // and reopen the page rather than reach under it.
        goBackToChat()
        openChatLink("Open the stage demo")
        try expectThreeDRender(screenshot: "hosted-page-a-reopened")
        let before = probe()
        dragAcrossCanvas()
        XCTAssertTrue(waitForProbe(timeout: 10) { $0.orbit > before.orbit }, "Reopened after Comment, a drag does not orbit: \(probe())")

        // Annotate draws on a snapshot of the rendered page.
        tap(app.buttons["fullscreen-code.annotate"], named: "Annotate")
        XCTAssertTrue(
            app.buttons["composer.canvas.addToChat"].waitForExistence(timeout: 15),
            "Annotate did not open the markup canvas: \(app.debugDescription)"
        )
        try saveLabScreenshot(name: "hosted-page-a-annotate")
        tap(app.buttons["composer.canvas.cancel"], named: "markup Cancel")
        let discard = app.buttons["Discard"]
        if discard.waitForExistence(timeout: 2) { discard.tap() }

        // Pages written with CDN URLs and with their own import map run on the bundled three.js.
        goBackToChat()
        openChatLink("Open the CDN page")
        try expectThreeDRender(screenshot: "hosted-page-cdn-imports")
        try expectTouchesReachThePage(screenshot: "hosted-page-cdn-touch", pinch: false)
        goBackToChat()
        openChatLink("Open the import map page")
        try expectThreeDRender(screenshot: "hosted-page-import-map")
        try expectTouchesReachThePage(screenshot: "hosted-page-import-map-touch", pinch: false)

        // A game that steers on raw touch events gets both drag directions.
        goBackToChat()
        openChatLink("Open the steering game")
        let steer = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'steer '")).firstMatch
        XCTAssertTrue(steer.waitForExistence(timeout: 20), "The game page did not run: \(app.debugDescription)")
        let web = app.webViews.firstMatch
        web.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.6))
            .press(forDuration: 0.05, thenDragTo: web.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.6)))
        web.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
            .press(forDuration: 0.05, thenDragTo: web.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)))
        XCTAssertTrue(
            waitFor(timeout: 10) {
                let counts = Self.counts(in: steer.exists ? steer.label : "")
                return (counts["x"] ?? 0) > 0 && (counts["y"] ?? 0) > 0
            },
            "The game's own touch handlers did not see both drags: \(steer.label)"
        )
        XCTAssertTrue(web.exists, "A vertical drag on the game dismissed the reader")
        try saveLabScreenshot(name: "hosted-page-game-steer")
    }

    func testTheFilesPanelAndANoteEmbedOpenTheStageDemoHosted() throws {
        // A note's `![[index.html]]` is a link to the page beside it.
        try postLinks("[[\(hostFolder)/notes.md|Open the stage notes]]")
        openChatLink("Open the stage notes")
        let embed = app.links.matching(NSPredicate(format: "label CONTAINS %@", "index.html")).firstMatch
        XCTAssertTrue(embed.waitForExistence(timeout: 20), "The note's page embed did not render: \(app.debugDescription)")
        tap(embed, named: "note's page embed")
        try expectThreeDRender(screenshot: "hosted-page-c-note-embed", sibling: true)
        try expectTouchesReachThePage(screenshot: "hosted-page-c-touch")
        goBackToChat()

        // The chat's Files panel opens the workspace copy.
        tap(app.buttons["chat.toolbar.files"], named: "Files panel")
        let row = app.staticTexts["index.html"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "The page is not listed in Files: \(app.debugDescription)")
        tap(row, named: "index.html row")
        try expectThreeDRender(screenshot: "hosted-page-b-files", sibling: true)
        try expectTouchesReachThePage(screenshot: "hosted-page-b-touch")
    }

    // MARK: Steps

    private func postLinks(_ message: String) throws {
        waitForRequiredSplitStreamCapabilities()
        waitForWebSocketConnected()
        let sessionId = waitForFocusedSessionId(timeout: 20)
        try clearE2EHarnessResponses(sessionId: sessionId)
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_start"])
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "text_delta", "delta": message])
        try sendE2EHarnessMessage(sessionId: sessionId, [
            "type": "message_end", "role": "assistant", "content": message, "persist": true,
        ])
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_end"])
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_settled"])
    }

    /// A menu item once the menu has opened: a tap while it animates in is lost.
    private func tapMenuItem(_ title: String) {
        let item = app.buttons[title]
        XCTAssertTrue(item.waitForExistence(timeout: 5), "\(title) is not in the menu: \(app.debugDescription)")
        // XCTest reports an item of the Pick menu, which opens over its own button, as not hittable.
        hold(for: 1)
        item.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    private func openChatLink(_ label: String) {
        let link = app.links.matching(NSPredicate(format: "label CONTAINS %@", label)).firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 20), "\(label) link did not appear: \(app.debugDescription)")
        tap(link, named: label)
        // The link's file lookup can be unavailable for a moment right after the
        // chat settles ("Could not resolve … right now"); a person taps again.
        let notice = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'right now'")).firstMatch
        if notice.waitForExistence(timeout: 3) {
            tap(app.buttons["Done"], named: "Notice Done")
            RunLoop.current.run(until: Date().addingTimeInterval(2))
            tap(link, named: label)
        }
    }

    private func goBackToChat() {
        let timeline = app.descendants(matching: .any)["chat.timeline"]
        for _ in 0..<4 where !timeline.isHittable {
            let back = app.navigationBars.buttons.element(boundBy: 0)
            guard back.waitForExistence(timeout: 5) else { break }
            back.tap()
            RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        }
        XCTAssertTrue(timeline.waitForExistence(timeout: 10), "Back did not return to chat")
    }

    /// The page's own status: three.js imported (the 3D render, not the 2D
    /// fallback), the scene rendering, and the sibling file read.
    private func expectThreeDRender(screenshot: String, sibling: Bool = false) throws {
        let rendering = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Rendering 3 shapes")).firstMatch
        let loaded = rendering.waitForExistence(timeout: 30)
        try saveLabScreenshot(name: screenshot)
        XCTAssertTrue(loaded, "The page did not reach its 3D render: \(app.debugDescription)")
        let status = rendering.label
        XCTAssertTrue(status.contains("three.js 187 loaded"), "Imports did not resolve: \(status)")
        if sibling {
            XCTAssertTrue(status.contains("Sibling scene.json: stage-demo"), "The sibling file did not load: \(status)")
        }
        XCTAssertFalse(status.contains("2D fallback"), "The page fell back to 2D: \(status)")
        XCTAssertFalse(
            app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "not available offline")).firstMatch.exists,
            "The page shows a load error"
        )
    }

    private func expectTouchesReachThePage(screenshot: String, pinch: Bool = true) throws {
        XCTAssertTrue(app.descendants(matching: .any).matching(Self.probePredicate).firstMatch.waitForExistence(timeout: 10), "No probe line")
        let start = probe()
        dragAcrossCanvas()
        XCTAssertTrue(waitForProbe(timeout: 10) { $0.orbit > start.orbit }, "An orbit drag did not reach OrbitControls: \(probe())")
        canvasCenter().tap()
        XCTAssertTrue(waitForProbe(timeout: 10) { $0.hits > start.hits }, "A tap on the middle shape did not hit it: \(probe())")
        if pinch {
            app.webViews.firstMatch.pinch(withScale: 2.0, velocity: 1)
            XCTAssertTrue(waitForProbe(timeout: 10) { $0.zoom > start.zoom }, "A pinch did not reach OrbitControls: \(probe())")
        }
        XCTAssertTrue(app.webViews.firstMatch.exists, "A touch on the page left the reader")
        try saveLabScreenshot(name: screenshot)
    }

    /// The canvas fills the page's viewport; its centre is where the middle shape stands.
    private func canvasCenter() -> XCUICoordinate {
        let web = app.webViews.firstMatch
        let frame = web.frame
        // The HUD sits 10 pt below the viewport's top; the viewport ends above the home indicator.
        let title = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'three.js demo'")).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 10), "The page's title is not in the accessibility tree")
        let hudTop = title.frame.minY
        let viewportTop = hudTop - 10
        let y = ((viewportTop + frame.maxY - 34) / 2 - frame.minY) / frame.height
        return web.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: y))
    }

    private func dragAcrossCanvas() {
        let center = canvasCenter()
        center.withOffset(CGVector(dx: -90, dy: 60))
            .press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: 90, dy: 90)))
    }

    private struct Probe { var orbit = 0, zoom = 0, hits = 0, label = "" }

    /// The probe line. WebKit reports a page's text as a static text or a text
    /// view from one query to the next, so the queries match any element type.
    private static let probePredicate = NSPredicate(format: "label CONTAINS 'orbit '")

    private func probe() -> Probe {
        // The web content's accessibility tree drops out for a moment after a
        // gesture; a read then finds nothing and the wait reads again.
        let element = app.descendants(matching: .any).matching(Self.probePredicate).firstMatch
        let label = element.exists ? element.label : ""
        let counts = Self.counts(in: label)
        return Probe(orbit: counts["orbit"] ?? 0, zoom: counts["zoom"] ?? 0, hits: counts["hits"] ?? 0, label: label)
    }

    private func waitForProbe(timeout: TimeInterval, _ condition: (Probe) -> Bool) -> Bool {
        waitFor(timeout: timeout) { condition(self.probe()) }
    }

    private func waitFor(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline
        return condition()
    }

    /// `orbit 2, zoom 1, hits 0` as named counts.
    private static func counts(in label: String) -> [String: Int] {
        var counts: [String: Int] = [:]
        for match in label.matches(of: /(\w+) (\d+)/) {
            counts[String(match.1)] = Int(match.2)
        }
        return counts
    }

    // MARK: Fixtures

    private struct FixtureFolder { let hostMount: String; let folder: String }

    private func writeFixtureFolder(_ directoryName: String, files: [(String, String)]) throws -> FixtureFolder {
        var folder = ""
        var mount = ""
        for (name, text) in files {
            let file = try createLabWorkspaceFileFixture(
                directoryName: directoryName,
                filename: name,
                base64: Data(text.utf8).base64EncodedString()
            )
            folder = (file.filePath as NSString).deletingLastPathComponent
            mount = file.hostMount
        }
        return FixtureFolder(hostMount: mount, folder: folder)
    }

    nonisolated private static var pageFiles: [(String, String)] {
        [
            ("index.html", page(head: "", imports: """
            import * as THREE from "three";
            import { OrbitControls } from "three/addons/controls/OrbitControls.js";
            """, readsSibling: true)),
            ("cdn.html", page(head: "", imports: """
            import * as THREE from "https://unpkg.com/three@0.160.0/build/three.module.js";
            import { OrbitControls } from "https://cdn.jsdelivr.net/npm/three@0.160.0/examples/jsm/controls/OrbitControls.js";
            """, readsSibling: false)),
            ("map.html", page(head: """
            <script type="importmap">
              {
                "imports": {
                  "three": "https://cdn.jsdelivr.net/npm/three@0.170.0/build/three.module.js",
                  "three/addons/": "https://cdn.jsdelivr.net/npm/three@0.170.0/examples/jsm/"
                }
              }
            </script>
            """, imports: """
            import * as THREE from "three";
            import { OrbitControls } from "three/addons/controls/OrbitControls.js";
            """, readsSibling: false)),
            ("scene.json", #"{"name": "stage-demo"}"#),
        ]
    }

    nonisolated private static let note = """
    # Stage notes

    The page beside this note:

    ![[index.html]]
    """

    /// The owner's stage demo as plain three.js, the way the three.js examples
    /// write a scene: a renderer canvas appended to `<body>`, `OrbitControls`
    /// and a raycast on click, plus a status line and a probe line. The middle
    /// shape stands at the origin, the canvas centre, so a tap there hits it.
    nonisolated private static func page(head: String, imports: String, readsSibling: Bool) -> String {
        """
        <!doctype html>
        <html>
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <style>
            :root { color-scheme: light dark; }
            body { margin: 0; background: #1c2230; color: #f2f4f8; font: 15px -apple-system, sans-serif; }
            #hud { position: absolute; top: 0; left: 0; padding: 10px 14px; }
            #status, #probe { font: 12px ui-monospace, monospace; opacity: 0.8; white-space: pre-wrap; }
          </style>
          \(head)
        </head>
        <body>
          <div id="hud">
            <div><b>three.js demo</b></div>
            <div id="status">Page loaded, starting script…</div>
            <div id="probe">orbit 0, zoom 0, hits 0</div>
          </div>
          <script>
            window.__log = (msg) => { document.getElementById("status").textContent += "\\n" + msg; };
            window.addEventListener("error", (e) => window.__log("Error: " + e.message));
          </script>
          <script type="module">
            \(imports)
            const log = window.__log;
            log("three.js " + THREE.REVISION + " loaded.");
            if (\(readsSibling)) {
              const sibling = await (await fetch("./scene.json")).json();
              log("Sibling scene.json: " + sibling.name);
            }

            const renderer = new THREE.WebGLRenderer({ antialias: true });
            renderer.setPixelRatio(devicePixelRatio);
            renderer.setSize(innerWidth, innerHeight);
            document.body.appendChild(renderer.domElement);
            const scene = new THREE.Scene();
            scene.background = new THREE.Color(0x1c2230);
            const camera = new THREE.PerspectiveCamera(50, innerWidth / innerHeight, 0.1, 100);
            camera.position.set(0, 2.5, 7);
            scene.add(new THREE.HemisphereLight(0xffffff, 0x334455, 1.5));
            const sun = new THREE.DirectionalLight(0xffffff, 2);
            sun.position.set(5, 8, 4);
            scene.add(sun);
            const shapes = [
              new THREE.Mesh(new THREE.TorusKnotGeometry(0.8, 0.25, 160, 24), new THREE.MeshStandardMaterial({ color: 0xe07020 })),
              new THREE.Mesh(new THREE.IcosahedronGeometry(0.9, 0), new THREE.MeshStandardMaterial({ color: 0x3fa7ff, flatShading: true })),
              new THREE.Mesh(new THREE.BoxGeometry(1, 1, 1), new THREE.MeshStandardMaterial({ color: 0x6ad28a })),
            ];
            shapes.forEach((m, i) => { m.position.x = (i - 1) * 2.4; scene.add(m); });
            const controls = new OrbitControls(camera, renderer.domElement);
            controls.enableDamping = true;
            addEventListener("resize", () => {
              camera.aspect = innerWidth / innerHeight;
              camera.updateProjectionMatrix();
              renderer.setSize(innerWidth, innerHeight);
            });
            const clock = new THREE.Clock();
            renderer.setAnimationLoop(() => {
              const dt = clock.getDelta();
              shapes[0].rotation.y += dt * 0.8;
              shapes[2].rotation.x += dt * 0.6;
              controls.update();
              renderer.render(scene, camera);
            });

            const probe = { orbit: 0, zoom: 0, hits: 0 };
            const show = () => { document.getElementById("probe").textContent = `orbit ${probe.orbit}, zoom ${probe.zoom}, hits ${probe.hits}`; };
            // A gesture counts once the camera has moved since the last one counted.
            let lastAngle = controls.getAzimuthalAngle(), lastDistance = controls.getDistance();
            controls.addEventListener("change", () => {
              if (Math.abs(controls.getAzimuthalAngle() - lastAngle) > 0.05) { probe.orbit++; lastAngle = controls.getAzimuthalAngle(); }
              if (Math.abs(controls.getDistance() - lastDistance) > 0.2) { probe.zoom++; lastDistance = controls.getDistance(); }
              show();
            });
            const ray = new THREE.Raycaster();
            renderer.domElement.addEventListener("click", (e) => {
              const r = renderer.domElement.getBoundingClientRect();
              ray.setFromCamera(new THREE.Vector2(((e.clientX - r.left) / r.width) * 2 - 1, -((e.clientY - r.top) / r.height) * 2 + 1), camera);
              const hit = ray.intersectObjects(shapes)[0];
              if (hit) { hit.object.material.color.setHSL(Math.random(), 0.7, 0.55); probe.hits++; show(); }
            });
            log("Rendering " + shapes.length + " shapes.");
          </script>
        </body>
        </html>
        """
    }

    /// A game that steers on raw touch events, cancelling the default itself.
    nonisolated private static let gamePage = #"""
    <!doctype html>
    <html>
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <style>html, body { margin: 0; height: 100%; overflow: hidden; background: #102018; color: #eef; font: 14px -apple-system, sans-serif; }</style>
    </head>
    <body>
      <div id="steer">steer 0, x 0, y 0</div>
      <script>
        let moves = 0, x = 0, y = 0, last = null;
        const show = () => { document.getElementById("steer").textContent = `steer ${moves}, x ${x}, y ${y}`; };
        document.addEventListener("touchstart", (e) => { last = e.touches[0]; e.preventDefault(); }, { passive: false });
        document.addEventListener("touchmove", (e) => {
          const t = e.touches[0];
          if (last) {
            if (Math.abs(t.clientX - last.clientX) > 0) x++;
            if (Math.abs(t.clientY - last.clientY) > 0) y++;
          }
          last = t; moves++; e.preventDefault(); show();
        }, { passive: false });
        document.addEventListener("touchend", () => { last = null; });
      </script>
    </body>
    </html>
    """#
}
