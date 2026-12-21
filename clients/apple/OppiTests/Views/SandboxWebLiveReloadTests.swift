import Foundation
import Testing
import UIKit
import WebKit

@testable import Oppi

// MARK: - Unit tests (deterministic, no WebView)

@Suite("Sandbox web folder fingerprint and debouncer")
struct SandboxWebFolderWatcherUnitTests {
    private func computeFingerprint(
        rootURL: URL,
        maxFiles: Int = SandboxWebFolderFingerprint.defaultMaxFiles,
        maxDepth: Int = SandboxWebFolderFingerprint.defaultMaxDepth
    ) throws -> SandboxWebFolderFingerprint {
        let standardized = rootURL.standardizedFileURL
        let realPath = try #require(SandboxWebFolderFingerprint.realpathString(standardized.path))
        return try #require(
            SandboxWebFolderFingerprint.compute(
                rootURL: standardized,
                rootRealPath: realPath,
                maxFiles: maxFiles,
                maxDepth: maxDepth
            )
        )
    }

    @Test("fingerprint detects create, edit, delete, and nested folders up to maxDepth while ignoring deeper folders")
    func fingerprintDetectsChangesUpToMaxDepth() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("oppi-fp-depth-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let entry = root.appendingPathComponent("index.html")
        try Data("<h1>v1</h1>".utf8).write(to: entry)

        let baseline = try computeFingerprint(rootURL: root)
        #expect(baseline.fileCount == 1)
        #expect(!baseline.wasCapped)
        #expect(try computeFingerprint(rootURL: root) == baseline)

        // Create a sibling file -> fingerprint changes.
        let sibling = root.appendingPathComponent("app.js")
        try Data("export const v = 1;".utf8).write(to: sibling)
        let afterCreate = try computeFingerprint(rootURL: root)
        #expect(afterCreate.fileCount == 2)
        #expect(afterCreate != baseline)

        // Edit the sibling (same length, newer mtime) -> fingerprint changes.
        let futureDate = Date().addingTimeInterval(5)
        try Data("export const v = 2;".utf8).write(to: sibling)
        try fm.setAttributes([.modificationDate: futureDate], ofItemAtPath: sibling.path)
        let afterEdit = try computeFingerprint(rootURL: root)
        #expect(afterEdit != afterCreate)

        // Nested subfolder at exact depth 6 -> included.
        let depth6Dir = root.appendingPathComponent("d1/d2/d3/d4/d5/d6", isDirectory: true)
        try fm.createDirectory(at: depth6Dir, withIntermediateDirectories: true)
        let depth6File = depth6Dir.appendingPathComponent("ok.js")
        try Data("export const ok = true;".utf8).write(to: depth6File)
        let afterDepth6 = try computeFingerprint(rootURL: root, maxDepth: 6)
        #expect(afterDepth6.fileCount == 3)
        #expect(afterDepth6 != afterEdit)

        // Deeper folder at depth 7 -> ignored when maxDepth is 6.
        let depth7Dir = depth6Dir.appendingPathComponent("d7", isDirectory: true)
        try fm.createDirectory(at: depth7Dir, withIntermediateDirectories: true)
        try Data("export const tooDeep = true;".utf8).write(to: depth7Dir.appendingPathComponent("ignored.js"))
        let afterDepth7 = try computeFingerprint(rootURL: root, maxDepth: 6)
        #expect(afterDepth7 == afterDepth6)
        #expect(afterDepth7.fileCount == 3)

        // Delete sibling -> fingerprint changes again.
        try fm.removeItem(at: sibling)
        let afterDelete = try computeFingerprint(rootURL: root, maxDepth: 6)
        #expect(afterDelete.fileCount == 2)
        #expect(afterDelete != afterDepth7)
    }

    @Test("fingerprint ignores file symlinks, directory symlinks, and dangling symlinks")
    func fingerprintIgnoresSymlinks() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("oppi-fp-sym-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("page", isDirectory: true)
        let outside = base.appendingPathComponent("outside", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let entry = root.appendingPathComponent("index.html")
        try Data("<html></html>".utf8).write(to: entry)
        let outsideFile = outside.appendingPathComponent("secret.js")
        try Data("const a = 1;".utf8).write(to: outsideFile)

        let baseline = try computeFingerprint(rootURL: root)
        #expect(baseline.fileCount == 1)

        // Add internal file symlink, outside file symlink, outside dir symlink, and dangling symlink.
        try fm.createSymbolicLink(at: root.appendingPathComponent("alias.html"), withDestinationURL: entry)
        try fm.createSymbolicLink(at: root.appendingPathComponent("escape.js"), withDestinationURL: outsideFile)
        try fm.createSymbolicLink(at: root.appendingPathComponent("escape-dir"), withDestinationURL: outside)
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("dangling.js").path, withDestinationPath: "/nonexistent/file")

        let withSymlinks = try computeFingerprint(rootURL: root)
        #expect(withSymlinks == baseline)
        #expect(withSymlinks.fileCount == 1)

        // Modifying the symlinked outside target must not change the fingerprint.
        try Data("const a = 99999;".utf8).write(to: outsideFile)
        let afterOutsideEdit = try computeFingerprint(rootURL: root)
        #expect(afterOutsideEdit == baseline)
    }

    @Test("fingerprint skips hidden entries and node_modules without consuming file budget")
    func fingerprintSkipsHiddenEntriesAndNodeModules() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("oppi-fp-skip-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        try Data("<h1>root</h1>".utf8).write(to: root.appendingPathComponent("index.html"))
        let baseline = try computeFingerprint(rootURL: root, maxFiles: 3)
        #expect(baseline.fileCount == 1)
        #expect(!baseline.wasCapped)

        // Populate .git, dotfiles, nested hidden dirs, and top-level/nested node_modules.
        let gitObjects = root.appendingPathComponent(".git/objects/aa", isDirectory: true)
        try fm.createDirectory(at: gitObjects, withIntermediateDirectories: true)
        try Data("ref: refs/heads/main\n".utf8).write(to: root.appendingPathComponent(".git/HEAD"))
        try Data("obj".utf8).write(to: gitObjects.appendingPathComponent("bb"))
        try Data("secret".utf8).write(to: root.appendingPathComponent(".env"))
        try Data("ds".utf8).write(to: root.appendingPathComponent(".DS_Store"))

        let nestedHidden = root.appendingPathComponent("src/.cache", isDirectory: true)
        try fm.createDirectory(at: nestedHidden, withIntermediateDirectories: true)
        try Data("cached".utf8).write(to: nestedHidden.appendingPathComponent("bundle.js"))

        let rootNodeModules = root.appendingPathComponent("node_modules/pkg", isDirectory: true)
        try fm.createDirectory(at: rootNodeModules, withIntermediateDirectories: true)
        for i in 0..<6 {
            try Data("export const x = \(i);".utf8).write(to: rootNodeModules.appendingPathComponent("m\(i).js"))
        }

        let nestedNodeModules = root.appendingPathComponent("src/node_modules/dep", isDirectory: true)
        try fm.createDirectory(at: nestedNodeModules, withIntermediateDirectories: true)
        try Data("export default 1;".utf8).write(to: nestedNodeModules.appendingPathComponent("index.js"))

        let afterIgnoredNoise = try computeFingerprint(rootURL: root, maxFiles: 3)
        #expect(afterIgnoredNoise == baseline)
        #expect(afterIgnoredNoise.fileCount == 1)
        #expect(!afterIgnoredNoise.wasCapped)

        // A visible sibling file still changes the fingerprint and fits under maxFiles.
        try Data("export const ok = 1;".utf8).write(to: root.appendingPathComponent("src/app.js"))
        let afterVisibleFile = try computeFingerprint(rootURL: root, maxFiles: 3)
        #expect(afterVisibleFile != baseline)
        #expect(afterVisibleFile.fileCount == 2)
        #expect(!afterVisibleFile.wasCapped)
    }

    @Test("fingerprint respects maxFiles cap deterministically")
    func fingerprintRespectsMaxFilesCap() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("oppi-fp-cap-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        for i in 0..<8 {
            try Data("file-\(i)".utf8).write(to: root.appendingPathComponent(String(format: "f%02d.txt", i)))
        }

        let capped = try computeFingerprint(rootURL: root, maxFiles: 5)
        #expect(capped.fileCount == 5)
        #expect(capped.wasCapped)

        // Modifying a file sorted past the cap (f07.txt) does not change the capped fingerprint.
        try Data("file-7-edited-longer".utf8).write(to: root.appendingPathComponent("f07.txt"))
        let afterTailEdit = try computeFingerprint(rootURL: root, maxFiles: 5)
        #expect(afterTailEdit == capped)

        // Modifying a file inside the cap (f00.txt) does change it.
        try Data("file-0-edited-longer".utf8).write(to: root.appendingPathComponent("f00.txt"))
        let afterHeadEdit = try computeFingerprint(rootURL: root, maxFiles: 5)
        #expect(afterHeadEdit != capped)
    }

    @Test("debouncer fires once after a change stabilizes for debounceInterval")
    func debouncerChangeThenStabilityFiresOnce() {
        var debouncer = SandboxWebFolderReloadDebouncer<String>(debounceInterval: .milliseconds(300))

        // First observation establishes baseline without reloading.
        let t0 = debouncer.tick(fingerprint: "f0", at: .milliseconds(0))
        #expect(!t0)
        #expect(debouncer.pendingFingerprint == nil)

        // Unchanged poll does nothing.
        let t1 = debouncer.tick(fingerprint: "f0", at: .milliseconds(500))
        #expect(!t1)

        // Change observed at t=1000ms -> pending, not yet stable.
        let t2 = debouncer.tick(fingerprint: "f1", at: .milliseconds(1000))
        #expect(!t2)
        #expect(debouncer.pendingFingerprint == "f1")
        #expect(debouncer.remainingDebounce(at: .milliseconds(1100)) == .milliseconds(200))

        // Still unchanged at t=1250ms (250ms < 300ms) -> not yet.
        let t3 = debouncer.tick(fingerprint: "f1", at: .milliseconds(1250))
        #expect(!t3)

        // Stable at t=1300ms (300ms >= 300ms) -> exactly one reload.
        let t4 = debouncer.tick(fingerprint: "f1", at: .milliseconds(1300))
        #expect(t4)
        #expect(debouncer.pendingFingerprint == nil)
        #expect(debouncer.committedFingerprint == "f1")

        // Subsequent polls with same fingerprint do not reload again.
        let t5 = debouncer.tick(fingerprint: "f1", at: .milliseconds(1800))
        let t6 = debouncer.tick(fingerprint: "f1", at: .milliseconds(2300))
        #expect(!t5)
        #expect(!t6)
    }

    @Test("debouncer coalesces a multi-file burst into a single reload")
    func debouncerMultiFileBurstFiresOnce() {
        var debouncer = SandboxWebFolderReloadDebouncer<String>(debounceInterval: .milliseconds(300))
        var reloads = 0

        let steps: [(String, Int)] = [
            ("v0", 0),
            ("v1", 500),
            ("v2", 700),
            ("v3", 900),
            ("v4", 1050),
            ("v4", 1250),
            ("v4", 1350),
            ("v4", 1850),
        ]
        for (fp, ms) in steps {
            if debouncer.tick(fingerprint: fp, at: .milliseconds(ms)) {
                reloads += 1
            }
        }
        #expect(reloads == 1)
        #expect(debouncer.committedFingerprint == "v4")
    }

    @Test("debouncer ignores transient revert to baseline and nil samples")
    func debouncerIgnoresTransientRevertAndNil() {
        var debouncer = SandboxWebFolderReloadDebouncer<String>(debounceInterval: .milliseconds(300))
        let r0 = debouncer.tick(fingerprint: "v0", at: .milliseconds(0))
        let r1 = debouncer.tick(fingerprint: nil, at: .milliseconds(500))
        #expect(!r0)
        #expect(!r1)
        #expect(debouncer.committedFingerprint == "v0")

        // Temp file appears then disappears before settling -> zero reloads.
        let r2 = debouncer.tick(fingerprint: "v1-tmp", at: .milliseconds(1000))
        let r3 = debouncer.tick(fingerprint: "v0", at: .milliseconds(1200))
        #expect(!r2)
        #expect(!r3)
        #expect(debouncer.pendingFingerprint == nil)
        let r4 = debouncer.tick(fingerprint: "v0", at: .milliseconds(1600))
        #expect(!r4)
    }

    @MainActor
    @Test("folder watcher maps scene activation states and scopes background notifications to its own windowScene")
    func folderWatcherBackgroundStateAndSceneScoping() throws {
        #expect(!SandboxWebFolderWatcher.isBackgroundState(.foregroundActive))
        #expect(!SandboxWebFolderWatcher.isBackgroundState(.foregroundInactive))
        #expect(SandboxWebFolderWatcher.isBackgroundState(.background))
        #expect(SandboxWebFolderWatcher.isBackgroundState(.unattached))

        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("oppi-scene-watch-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let center = NotificationCenter()
        let watcher = SandboxWebFolderWatcher(rootURL: root, notificationCenter: center) {}
        defer { watcher.updateAttachment(onScreen: false, windowScene: nil) }

        guard let activeScene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { !SandboxWebFolderWatcher.isBackgroundState($0.activationState) })
        else {
            return
        }

        watcher.updateAttachment(onScreen: true, windowScene: activeScene)
        #expect(watcher.isPolling)

        // Background notification from another scene must not pause this watcher.
        center.post(name: UIScene.didEnterBackgroundNotification, object: NSObject())
        #expect(watcher.isPolling)

        // Background notification for this scene pauses polling; foreground resumes it.
        center.post(name: UIScene.didEnterBackgroundNotification, object: activeScene)
        #expect(!watcher.isPolling)

        center.post(name: UIScene.willEnterForegroundNotification, object: activeScene)
        #expect(watcher.isPolling)
    }
}

// MARK: - Simulator integration tests (real WKWebView)

@MainActor
@Suite("Sandbox web live reload integration")
struct SandboxWebLiveReloadIntegrationTests {
    @Test("local folder live reload updates sibling JS module and entry HTML without changing origin or losing sessionStorage")
    func localFolderLiveReloadUpdatesSiblingAndPreservesSessionStorage() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("oppi-live-reload-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let indexURL = dir.appendingPathComponent("index.html")
        let modURL = dir.appendingPathComponent("mod.js")
        let initialHTML = """
        <!doctype html>
        <html>
        <body>
          <div id="status">loading</div>
          <script type="module">
            import { label } from "./mod.js";
            document.getElementById("status").textContent = label;
          </script>
        </body>
        </html>
        """
        try Data(initialHTML.utf8).write(to: indexURL)
        try Data("export const label = 'module-v1';\n".utf8).write(to: modURL)

        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            guard request.url?.path == "/files/current" else { return nil }
            let body = try Data(contentsOf: indexURL)
            return try mockBinaryResponse(status: 200, contentType: "text/html; charset=utf-8", body: body, for: request)
        })
        defer { routes.end() }
        let client = makeTestURLProtocolClient(host: "local-live-reload.test")

        let viewer = FileViewerViewController(
            configuration: .init(
                workspaceId: "ws-local-live",
                serverId: "srv-local-live-\(UUID().uuidString)",
                filePath: "index.html",
                fileName: "index.html",
                chromeMode: .pushed
            ),
            services: .init(
                apiClient: client,
                localWorkspaceRoot: { _ in dir }
            )
        )
        let navigation = UINavigationController(rootViewController: viewer)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        window.rootViewController = navigation
        window.isHidden = false
        navigation.loadViewIfNeeded()
        window.layoutIfNeeded()
        defer {
            window.rootViewController = nil
            window.isHidden = true
        }

        #expect(await waitForMainActorCondition(timeout: .seconds(10)) {
            window.layoutIfNeeded()
            guard let htmlView = viewer.reader?.installedBodyView as? HTMLRenderView else { return false }
            return htmlView.isRenderReady
        })
        let renderView = try #require(viewer.reader?.installedBodyView as? HTMLRenderView)
        #expect(renderView.isFolderWatcherPollingForTesting)
        #expect(await waitForJSString(renderView.webViewForTesting, "document.getElementById('status')?.textContent || ''", equals: "module-v1"))

        let initialHost = renderView.hostedViewHostForTesting
        let initialOrigin = try await renderView.webViewForTesting.evaluateJavaScript("location.origin") as? String
        #expect(initialOrigin == "oppi-view://\(initialHost)")

        // Save state in sessionStorage; it must survive live reload on the same origin.
        _ = try await renderView.webViewForTesting.evaluateJavaScript("sessionStorage.setItem('gameState', 'level-4')")
        let storedBefore = try await renderView.webViewForTesting.evaluateJavaScript("sessionStorage.getItem('gameState')") as? String
        #expect(storedBefore == "level-4")

        // Rewrite only the sibling JS module on disk -> watcher notifies viewer, which reloads in place with force: true.
        try Data("export const label = 'module-v2-updated';\n".utf8).write(to: modURL, options: .atomic)

        #expect(await waitForJSString(
            renderView.webViewForTesting,
            "document.getElementById('status')?.textContent || ''",
            equals: "module-v2-updated",
            timeout: .seconds(10)
        ))
        let originAfterSiblingReload = try await renderView.webViewForTesting.evaluateJavaScript("location.origin") as? String
        let storedAfterSiblingReload = try await renderView.webViewForTesting.evaluateJavaScript("sessionStorage.getItem('gameState')") as? String
        #expect(viewer.reader?.installedBodyView as? HTMLRenderView === renderView)
        #expect(renderView.hostedViewHostForTesting == initialHost)
        #expect(originAfterSiblingReload == initialOrigin)
        #expect(storedAfterSiblingReload == "level-4")

        // Rewrite the entry HTML itself on disk -> reloads fresh HTML through the viewer's readText path on the same origin.
        let updatedHTML = initialHTML.replacingOccurrences(of: "id=\"status\"", with: "id=\"status\" data-entry=\"v3\"")
        try Data(updatedHTML.utf8).write(to: indexURL, options: .atomic)
        #expect(await waitForJSString(
            renderView.webViewForTesting,
            "document.getElementById('status')?.dataset?.entry || ''",
            equals: "v3",
            timeout: .seconds(10)
        ))
        let storedAfterEntryReload = try await renderView.webViewForTesting.evaluateJavaScript("sessionStorage.getItem('gameState')") as? String
        #expect(storedAfterEntryReload == "level-4")

        // Removing the view from its window stops polling.
        renderView.removeFromSuperview()
        #expect(!renderView.isFolderWatcherPollingForTesting)
    }

    @Test("This iPhone page with a kept draft stays on the draft after a sibling file change and still reloads")
    func localFolderKeptDraftSurvivesSiblingChangeAndReloads() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("oppi-live-draft-\(UUID().uuidString)", isDirectory: true)
        let draftDir = fm.temporaryDirectory.appendingPathComponent("oppi-live-draft-store-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: dir)
            try? fm.removeItem(at: draftDir)
        }

        let indexURL = dir.appendingPathComponent("index.html")
        let modURL = dir.appendingPathComponent("mod.js")
        let diskHTML = """
        <!doctype html><html><body>
          <div id="source">DISK</div>
          <div id="status">loading</div>
          <script type="module">
            import { label } from "./mod.js";
            document.getElementById("status").textContent = label;
          </script>
        </body></html>
        """
        let draftHTML = diskHTML.replacingOccurrences(of: ">DISK<", with: ">KEPT-DRAFT<")
        try Data(diskHTML.utf8).write(to: indexURL)
        try Data("export const label = 'sibling-v1';\n".utf8).write(to: modURL)

        let serverId = "srv-local-draft-\(UUID().uuidString)"
        let workspaceId = "ws-local-draft"
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            guard let url = request.url else { return nil }
            if url.path == "/server/info" {
                let body = Data("""
                {"name":"Test","version":"1.0","uptime":1,"os":"darwin","arch":"arm64","hostname":"test","nodeVersion":"22","piVersion":"1","configVersion":1,"capabilities":{"currentFiles":{"version":1},"workspaceFileEditing":{"version":1,"maxBytes":1048576}},"stats":{"workspaceCount":0,"activeSessionCount":0,"totalSessionCount":0,"skillCount":0,"modelCount":0}}
                """.utf8)
                return try mockBinaryResponse(status: 200, contentType: "application/json", body: body, for: request)
            }
            if url.path == "/files/current" {
                let body = try Data(contentsOf: indexURL)
                let response = try #require(HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": "text/html; charset=utf-8",
                        "ETag": "\"sha256:disk-html\"",
                    ]
                ))
                return (body, response)
            }
            return nil
        })
        defer { routes.end() }

        let client = makeTestURLProtocolClient(host: "local-draft-reload.test")
        _ = try await client.serverInfo()

        // Seed a kept unsaved draft in the live edit session registry (Auto-Save off, Done -> Keep Draft).
        let identity = WorkspaceFileEditIdentity(
            serverId: serverId,
            workspaceId: workspaceId,
            worktreeId: nil,
            path: "index.html"
        )
        let draftStore = WorkspaceFileDraftStore(directory: draftDir)
        let maybeSession = WorkspaceFileEditSession(
            identity: identity,
            disk: WorkspaceFileDiskSnapshot(bytes: Data(diskHTML.utf8), etag: "\"sha256:disk-html\""),
            maxBytes: 1_048_576,
            transport: .api(client),
            draftStore: draftStore,
            isAutoSaveOn: { false }
        )
        let session = try #require(maybeSession)
        session.attachEditor { draftHTML }
        session.noteEdit()
        session.detachEditor()
        WorkspaceFileEditSessionRegistry.shared.register(session)
        defer {
            _ = session.discardChanges()
        }

        let viewer = FileViewerViewController(
            configuration: .init(
                workspaceId: workspaceId,
                serverId: serverId,
                filePath: "index.html",
                fileName: "index.html",
                chromeMode: .pushed
            ),
            services: .init(
                apiClient: client,
                localWorkspaceRoot: { _ in dir }
            )
        )
        let navigation = UINavigationController(rootViewController: viewer)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        window.rootViewController = navigation
        window.isHidden = false
        navigation.loadViewIfNeeded()
        window.layoutIfNeeded()
        defer {
            window.rootViewController = nil
            window.isHidden = true
        }

        #expect(await waitForMainActorCondition(timeout: .seconds(10)) {
            window.layoutIfNeeded()
            guard let htmlView = viewer.reader?.installedBodyView as? HTMLRenderView else { return false }
            return htmlView.isRenderReady
        })
        let htmlView = try #require(viewer.reader?.installedBodyView as? HTMLRenderView)
        let initialHost = htmlView.hostedViewHostForTesting

        #expect(await waitForJSString(htmlView.webViewForTesting, "document.getElementById('source')?.textContent || ''", equals: "KEPT-DRAFT"))
        #expect(await waitForJSString(htmlView.webViewForTesting, "document.getElementById('status')?.textContent || ''", equals: "sibling-v1"))
        _ = try await htmlView.webViewForTesting.evaluateJavaScript("sessionStorage.setItem('draftState', 'kept')")

        // Modify only the sibling JS module on disk -> page must reload the new sibling while staying on KEPT-DRAFT.
        try Data("export const label = 'sibling-v2';\n".utf8).write(to: modURL, options: .atomic)
        #expect(await waitForJSString(
            htmlView.webViewForTesting,
            "document.getElementById('status')?.textContent || ''",
            equals: "sibling-v2",
            timeout: .seconds(10)
        ))
        let sourceAfterSibling = try await htmlView.webViewForTesting.evaluateJavaScript("document.getElementById('source')?.textContent || ''") as? String
        let storageAfterSibling = try await htmlView.webViewForTesting.evaluateJavaScript("sessionStorage.getItem('draftState')") as? String
        #expect(sourceAfterSibling == "KEPT-DRAFT")
        #expect(storageAfterSibling == "kept")
        #expect(viewer.reader?.installedBodyView as? HTMLRenderView === htmlView)
        #expect(htmlView.hostedViewHostForTesting == initialHost)
    }

    @Test("hosted reload keeps document scroll position")
    func hostedReloadPreservesScrollPosition() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("oppi-live-scroll-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let indexURL = dir.appendingPathComponent("index.html")
        func makeDoc(_ version: String) -> String {
            """
            <!doctype html>
            <html>
            <head>
              <meta charset="utf-8">
              <meta name="viewport" content="width=device-width, initial-scale=1">
            </head>
            <body style="margin:0">
              <div id="ver" style="height:2400px; padding-top:20px;">\(version)</div>
            </body>
            </html>
            """
        }
        let v1 = makeDoc("doc-v1")
        try Data(v1.utf8).write(to: indexURL)

        let context = try #require(SandboxWebPageContext(
            pageSource: LocalFolderPageSource(rootURL: dir),
            entryRelativePath: "index.html"
        ))
        let renderView = HTMLRenderView(
            htmlString: v1,
            reviewCommentRouter: nil,
            sourceContext: nil,
            pageContext: context
        )
        renderView.onHostedFolderChanged = { [weak renderView] in
            guard let fresh = try? String(contentsOf: indexURL, encoding: .utf8) else { return }
            renderView?.load(fresh, force: true)
        }
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        renderView.frame = window.bounds
        window.addSubview(renderView)
        window.isHidden = false
        window.layoutIfNeeded()
        defer {
            renderView.removeFromSuperview()
            window.isHidden = true
        }

        #expect(await waitForMainActorCondition(timeout: .seconds(10)) {
            renderView.isRenderReady && renderView.webViewForTesting.scrollView.contentSize.height >= 2000
        })

        let scrollView = renderView.webViewForTesting.scrollView
        let targetY: CGFloat = 320
        scrollView.setContentOffset(CGPoint(x: 0, y: targetY - scrollView.adjustedContentInset.top), animated: false)
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            abs(scrollView.contentOffset.y + scrollView.adjustedContentInset.top - targetY) < 2
        })

        // Trigger a live folder reload and verify the scroll offset survives.
        try Data(makeDoc("doc-v2").utf8).write(to: indexURL, options: .atomic)
        #expect(await waitForJSString(
            renderView.webViewForTesting,
            "document.getElementById('ver')?.textContent || ''",
            equals: "doc-v2",
            timeout: .seconds(10)
        ))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            let scrolledY = scrollView.contentOffset.y + scrollView.adjustedContentInset.top
            return renderView.isRenderReady && abs(scrolledY - targetY) < 40
        })
    }

    @Test("pushState to a non-file path still reloads entryURL on content swap and crash recovery")
    func pushStatePageReloadsEntryURLWithout404() async throws {
        let v1 = """
        <!doctype html><html><body>
          <h1 id="title">spa-v1</h1>
        </body></html>
        """
        let v2 = """
        <!doctype html><html><body>
          <h1 id="title">spa-v2</h1>
        </body></html>
        """
        let context = try #require(SandboxWebPageContext(
            pageSource: MemoryPageSourceForLiveTests(files: ["index.html": (Data(v1.utf8), "text/html")]),
            entryRelativePath: "index.html"
        ))
        let renderView = HTMLRenderView(
            htmlString: v1,
            reviewCommentRouter: nil,
            sourceContext: nil,
            pageContext: context
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        renderView.frame = window.bounds
        window.addSubview(renderView)
        window.isHidden = false
        window.layoutIfNeeded()
        defer {
            renderView.removeFromSuperview()
            window.isHidden = true
        }

        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { renderView.isRenderReady })
        let entryURL = renderView.hostedEntryURLForTesting

        // Mutate the URL to a non-existent virtual SPA path.
        _ = try await renderView.webViewForTesting.evaluateJavaScript("history.pushState({}, '', '/page/nonexistent-spa-route')")
        let pushedPath = try await renderView.webViewForTesting.evaluateJavaScript("location.pathname") as? String
        #expect(pushedPath == "/page/nonexistent-spa-route")

        // Content swap must load entryURL cleanly (not 404 on the pushed virtual route).
        renderView.load(v2)
        #expect(await waitForJSString(renderView.webViewForTesting, "document.getElementById('title')?.textContent || ''", equals: "spa-v2", timeout: .seconds(10)))
        #expect(renderView.webViewForTesting.url == entryURL)

        // Push another virtual route and simulate web content process termination.
        _ = try await renderView.webViewForTesting.evaluateJavaScript("history.pushState({}, '', '/page/another-virtual-route')")
        renderView.webViewWebContentProcessDidTerminate(renderView.webViewForTesting)
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) {
            renderView.isRenderReady && renderView.webViewForTesting.url == entryURL
        })
        #expect(await waitForJSString(renderView.webViewForTesting, "document.getElementById('title')?.textContent || ''", equals: "spa-v2"))
    }

    @Test("link confirm unable to present resets asking state so a later link still prompts")
    func linkConfirmUnableToPresentResetsAskingState() async throws {
        let html = "<!doctype html><html><body><p>Confirm test</p></body></html>"
        let context = try #require(SandboxWebPageContext(
            pageSource: MemoryPageSourceForLiveTests(files: ["index.html": (Data(html.utf8), "text/html")]),
            entryRelativePath: "index.html"
        ))
        let renderView = HTMLRenderView(
            htmlString: html,
            reviewCommentRouter: nil,
            sourceContext: nil,
            pageContext: context
        )
        let host = UIViewController()
        host.loadViewIfNeeded()
        renderView.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        host.view.addSubview(renderView)

        // Host has no window yet -> AlertAnchor.present fails via onUnableToPresent and must reset .asking to .ready.
        let blockedURL = try #require(URL(string: "https://example.com/while-detached"))
        var policy: WKNavigationActionPolicy?
        renderView.webView(
            renderView.webViewForTesting,
            decidePolicyFor: LiveReloadNavigationAction(url: blockedURL, type: .linkActivated)
        ) { policy = $0 }
        #expect(policy == .cancel)
        #expect(host.presentedViewController == nil)

        // Now attach host to a real window; a subsequent link must present its confirm (not stuck in .asking).
        let (root, _) = makeRecordingAppRoot()
        let window = makeAppRootWindow(root)
        window.rootViewController = host
        window.layoutIfNeeded()
        defer {
            host.presentedViewController?.dismiss(animated: false)
            window.isHidden = true
        }

        let secondURL = try #require(URL(string: "https://example.com/after-reattach"))
        renderView.webView(
            renderView.webViewForTesting,
            decidePolicyFor: LiveReloadNavigationAction(url: secondURL, type: .linkActivated)
        ) { _ in }

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            host.presentedViewController is UIAlertController
        })
        let confirm = try #require(host.presentedViewController as? UIAlertController)
        #expect(confirm.message == "https://example.com/after-reattach")
    }

    @Test("reload while a link confirm is showing: cancelling old confirm lets new page show exactly one confirm")
    func reloadWhileConfirmIsShowingThenCancelOldConfirm() async throws {
        let oldHTML = """
        <!doctype html><html><body>
        <a id="go" href="https://example.com/old">Old</a>
        <script>
          setTimeout(() => { document.getElementById("go").click(); }, 50);
        </script>
        </body></html>
        """
        let newHTML = """
        <!doctype html><html><body>
        <a id="go" href="https://example.com/new">New</a>
        <script>
          window.__newClicks = 0;
          setInterval(() => {
            window.__newClicks += 1;
            document.getElementById("go").click();
          }, 100);
        </script>
        </body></html>
        """
        let context = try #require(SandboxWebPageContext(
            pageSource: MemoryPageSourceForLiveTests(files: ["index.html": (Data(oldHTML.utf8), "text/html")]),
            entryRelativePath: "index.html"
        ))
        let renderView = HTMLRenderView(
            htmlString: oldHTML,
            reviewCommentRouter: nil,
            sourceContext: nil,
            pageContext: context
        )
        let (root, recorder) = makeRecordingAppRoot()
        let window = makeAppRootWindow(root)
        let host = UIViewController()
        window.rootViewController = host
        renderView.frame = host.view.bounds
        host.view.addSubview(renderView)
        window.layoutIfNeeded()
        defer {
            host.presentedViewController?.dismiss(animated: false)
            window.isHidden = true
        }

        // Old page shows its confirm.
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { host.presentedViewController is UIAlertController })
        let oldConfirm = try #require(host.presentedViewController as? UIAlertController)
        #expect(oldConfirm.message == "https://example.com/old")

        // Reload while oldConfirm is still on screen: the new page keeps clicking,
        // yet must NOT stack a second confirm while oldConfirm is showing.
        renderView.load(newHTML)
        let clickDeadline = ContinuousClock.now + .seconds(10)
        var newClicks = 0
        while ContinuousClock.now < clickDeadline, newClicks < 3 {
            newClicks = (try? await renderView.webViewForTesting.evaluateJavaScript("window.__newClicks || 0") as? Int) ?? 0
            if newClicks < 3 { try? await Task.sleep(for: .milliseconds(15)) }
        }
        #expect(newClicks >= 3)
        #expect(host.presentedViewController === oldConfirm)

        // Cancel the old confirm: must NOT mark the new load as refused.
        try await tap("sandbox-web.open-link-cancel", on: oldConfirm)

        // New page's link still gets a confirm — and only one at a time.
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            host.presentedViewController is UIAlertController && host.presentedViewController !== oldConfirm
        })
        let newConfirm = try #require(host.presentedViewController as? UIAlertController)
        #expect(newConfirm.message == "https://example.com/new")
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(400)) {
            host.presentedViewController === newConfirm
        })

        // Cancelling the new load's own confirm suppresses further confirms on this load.
        try await tap("sandbox-web.open-link-cancel", on: newConfirm)
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(600)) {
            host.presentedViewController == nil
        })
        #expect(recorder.requests.isEmpty)
    }

    @Test("reload while a link confirm is showing: tapping Open on old confirm ignores stale link and unlocks new load")
    func reloadWhileConfirmIsShowingThenOpenOldConfirmIgnoresStaleLink() async throws {
        let oldHTML = """
        <!doctype html><html><body>
        <a id="go" href="https://example.com/stale-old">Old</a>
        <script>setTimeout(() => { document.getElementById("go").click(); }, 50);</script>
        </body></html>
        """
        let newHTML = """
        <!doctype html><html><body>
        <a id="go" href="https://example.com/fresh-new">New</a>
        <script>setInterval(() => { document.getElementById("go").click(); }, 100);</script>
        </body></html>
        """
        let context = try #require(SandboxWebPageContext(
            pageSource: MemoryPageSourceForLiveTests(files: ["index.html": (Data(oldHTML.utf8), "text/html")]),
            entryRelativePath: "index.html"
        ))
        let renderView = HTMLRenderView(
            htmlString: oldHTML,
            reviewCommentRouter: nil,
            sourceContext: nil,
            pageContext: context
        )
        let (root, recorder) = makeRecordingAppRoot()
        let window = makeAppRootWindow(root)
        let host = UIViewController()
        window.rootViewController = host
        renderView.frame = host.view.bounds
        host.view.addSubview(renderView)
        window.layoutIfNeeded()
        defer {
            host.presentedViewController?.dismiss(animated: false)
            window.isHidden = true
        }

        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { host.presentedViewController is UIAlertController })
        let oldConfirm = try #require(host.presentedViewController as? UIAlertController)
        #expect(oldConfirm.message == "https://example.com/stale-old")

        // Reload while old confirm is up, then tap Open on the stale confirm.
        renderView.load(newHTML)
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { renderView.isRenderReady })
        try await tap("sandbox-web.open-link", on: oldConfirm)

        // Stale Open must not open the old URL, and the new page gets its own confirm.
        #expect(recorder.requests.isEmpty)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            host.presentedViewController is UIAlertController && host.presentedViewController !== oldConfirm
        })
        let newConfirm = try #require(host.presentedViewController as? UIAlertController)
        #expect(newConfirm.message == "https://example.com/fresh-new")
    }

    @Test("paired server workspaceFilesChanged reloads hosted HTML in place with same origin and sessionStorage")
    func pairedServerFileChangeReloadsHostedHTMLInPlace() async throws {
        let serverId = "srv-live-html-\(UUID().uuidString)"
        let workspaceId = "ws-live-html"
        let htmlBox = LockedString("""
        <!doctype html><html><body><h1 id="title">server-v1</h1></body></html>
        """)

        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            guard request.url?.path == "/files/current" else { return nil }
            let body = Data(htmlBox.value.utf8)
            return try mockBinaryResponse(status: 200, contentType: "text/html; charset=utf-8", body: body, for: request)
        })
        defer { routes.end() }
        let client = makeTestURLProtocolClient(host: "file-viewer-live-html.test")

        let viewer = FileViewerViewController(
            configuration: .init(
                workspaceId: workspaceId,
                serverId: serverId,
                filePath: "demo/index.html",
                fileName: "index.html",
                chromeMode: .pushed
            ),
            services: .init(apiClient: client)
        )
        let navigation = UINavigationController(rootViewController: viewer)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        window.rootViewController = navigation
        window.isHidden = false
        navigation.loadViewIfNeeded()
        window.layoutIfNeeded()
        defer { window.isHidden = true }

        #expect(await waitForMainActorCondition(timeout: .seconds(10)) {
            window.layoutIfNeeded()
            guard let htmlView = viewer.reader?.installedBodyView as? HTMLRenderView else { return false }
            return htmlView.isRenderReady
        })

        let htmlView = try #require(viewer.reader?.installedBodyView as? HTMLRenderView)
        let initialHost = htmlView.hostedViewHostForTesting
        #expect(await waitForJSString(htmlView.webViewForTesting, "document.getElementById('title')?.textContent || ''", equals: "server-v1"))
        _ = try await htmlView.webViewForTesting.evaluateJavaScript("sessionStorage.setItem('srvState', 'keep-me')")

        // Update entry HTML on the server and deliver the existing workspace change notification.
        htmlBox.value = "<!doctype html><html><body><h1 id=\"title\">server-v2</h1></body></html>"
        ServerConnection.postWorkspaceFilesChanged(
            serverId: serverId,
            workspaceId: workspaceId,
            worktreeId: nil
        )

        #expect(await waitForJSString(
            htmlView.webViewForTesting,
            "document.getElementById('title')?.textContent || ''",
            equals: "server-v2",
            timeout: .seconds(10)
        ))
        // Must reuse the exact same HTMLRenderView and oppi-view origin.
        let currentHTMLView = try #require(viewer.reader?.installedBodyView as? HTMLRenderView)
        #expect(currentHTMLView === htmlView)
        #expect(currentHTMLView.hostedViewHostForTesting == initialHost)
        let preserved = try await currentHTMLView.webViewForTesting.evaluateJavaScript("sessionStorage.getItem('srvState')") as? String
        #expect(preserved == "keep-me")
    }

    @Test("older slow read does not overwrite newer hosted HTML")
    func staleSlowReadDoesNotOverwriteNewerHostedHTML() async throws {
        let serverId = "srv-read-order-\(UUID().uuidString)"
        let workspaceId = "ws-read-order"
        let gate = BlockingReadGate()

        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            guard request.url?.path == "/files/current" else { return nil }
            let host = request.url?.host ?? ""
            if host == "file-viewer-read-order-fast.test" {
                let html = "<!doctype html><html><body><h1 id=\"title\">fresh-v3</h1></body></html>"
                return try mockBinaryResponse(status: 200, contentType: "text/html; charset=utf-8", body: Data(html.utf8), for: request)
            }
            let html: String
            if gate.consumeSlowReadSlot() {
                // Slow older read on clientSlow's session: waits while clientFast finishes on its own session.
                gate.waitForSlowReadRelease()
                gate.markSlowReadCompleted()
                html = "<!doctype html><html><body><h1 id=\"title\">stale-v2</h1></body></html>"
            } else {
                html = "<!doctype html><html><body><h1 id=\"title\">v1</h1></body></html>"
            }
            return try mockBinaryResponse(status: 200, contentType: "text/html; charset=utf-8", body: Data(html.utf8), for: request)
        })
        defer {
            gate.releaseSlowRead()
            routes.end()
        }
        let clientSlow = makeTestURLProtocolClient(host: "file-viewer-read-order-slow.test")
        let clientFast = makeTestURLProtocolClient(host: "file-viewer-read-order-fast.test")
        var activeClient = clientSlow

        let viewer = FileViewerViewController(
            configuration: .init(
                workspaceId: workspaceId,
                serverId: serverId,
                filePath: "demo/index.html",
                fileName: "index.html",
                chromeMode: .pushed
            ),
            services: .init(
                apiClientProvider: { activeClient }
            )
        )
        let navigation = UINavigationController(rootViewController: viewer)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        window.rootViewController = navigation
        window.isHidden = false
        navigation.loadViewIfNeeded()
        window.layoutIfNeeded()
        defer { window.isHidden = true }

        #expect(await waitForMainActorCondition(timeout: .seconds(10)) {
            window.layoutIfNeeded()
            guard let htmlView = viewer.reader?.installedBodyView as? HTMLRenderView else { return false }
            return htmlView.isRenderReady
        })
        let htmlView = try #require(viewer.reader?.installedBodyView as? HTMLRenderView)
        #expect(await waitForJSString(htmlView.webViewForTesting, "document.getElementById('title')?.textContent || ''", equals: "v1"))

        // Arm the slow gate, then start a slow server-triggered read on clientSlow.
        gate.armSlowRead()
        ServerConnection.postWorkspaceFilesChanged(
            serverId: serverId,
            workspaceId: workspaceId,
            worktreeId: nil
        )
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { gate.hasStartedSlowRead })

        // Trigger a newer re-show read on clientFast's separate URLSession (-> fresh-v3) while call #2 is still in flight.
        activeClient = clientFast
        viewer.viewIsAppearing(false)
        #expect(await waitForJSString(
            htmlView.webViewForTesting,
            "document.getElementById('title')?.textContent || ''",
            equals: "fresh-v3",
            timeout: .seconds(10)
        ))

        // Release the stale older read (call #2 -> stale-v2); it must not overwrite fresh-v3.
        gate.releaseSlowRead()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { gate.hasCompletedSlowRead })
        let holdDeadline = ContinuousClock.now + .milliseconds(400)
        while ContinuousClock.now < holdDeadline {
            let currentTitle = try? await htmlView.webViewForTesting.evaluateJavaScript("document.getElementById('title')?.textContent || ''") as? String
            #expect(currentTitle == "fresh-v3")
            try? await Task.sleep(for: .milliseconds(15))
        }
    }

    // MARK: - Helpers

    private func waitForJSString(
        _ webView: WKWebView,
        _ expression: String,
        equals expected: String,
        timeout: Duration = .seconds(5)
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let value = try? await webView.evaluateJavaScript(expression) as? String,
               value == expected {
                return true
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    private func tap(_ identifier: String, on alert: UIAlertController) async throws {
        let action = try #require(alert.actions.first { $0.accessibilityIdentifier == identifier })
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        let block = unsafeBitCast(try #require(action.value(forKey: "handler") as AnyObject?), to: Handler.self)
        alert.dismiss(animated: false)
        block(action)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { alert.presentingViewController == nil })
    }
}

@MainActor
private final class LiveReloadNavigationAction: WKNavigationAction {
    private let requestedURL: URL
    private let type: WKNavigationType

    init(url: URL, type: WKNavigationType) {
        requestedURL = url
        self.type = type
        super.init()
    }

    override var request: URLRequest { URLRequest(url: requestedURL) }
    override var navigationType: WKNavigationType { type }
}

private struct MemoryPageSourceForLiveTests: PageSource {
    let files: [String: (Data, String)]

    func read(relativePath: String) async throws -> (data: Data, mimeType: String) {
        let normalized = try SandboxWebPathConfinement.normalizeRelativePath(relativePath)
        guard let entry = files[normalized] else {
            throw PageSourceError.notFound
        }
        return entry
    }
}

private final class LockedString: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: String

    init(_ value: String) {
        self.storage = value
    }

    var value: String {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

private final class BlockingReadGate: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    private var slowStarted = false
    private var slowReleased = false
    private var slowCompleted = false
    private let semaphore = DispatchSemaphore(value: 0)

    func armSlowRead() {
        lock.withLock { armed = true }
    }

    func consumeSlowReadSlot() -> Bool {
        lock.withLock {
            guard armed, !slowStarted else { return false }
            slowStarted = true
            return true
        }
    }

    var hasStartedSlowRead: Bool {
        lock.withLock { slowStarted }
    }

    var hasCompletedSlowRead: Bool {
        lock.withLock { slowCompleted }
    }

    func markSlowReadCompleted() {
        lock.withLock { slowCompleted = true }
    }

    func waitForSlowReadRelease() {
        _ = semaphore.wait(timeout: .now() + 5)
    }

    func releaseSlowRead() {
        let shouldSignal: Bool = lock.withLock {
            guard !slowReleased else { return false }
            slowReleased = true
            return true
        }
        if shouldSignal {
            semaphore.signal()
        }
    }
}
