import Foundation
import Observation
import OSLog
import UIKit

private let renderPreviewLogger = Logger(subsystem: AppIdentifiers.subsystem, category: "RenderPreview")

/// One server as `RenderPreviewController` talks to it (`ServerConnection+RenderPreview`).
@MainActor
protocol RenderPreviewServer: AnyObject {
    /// `/server/info` offers render preview v1: nothing is sent to a server without it.
    var offersRenderPreview: Bool { get }
    /// Sends `frame` on the app-event stream; false while the stream is down.
    func sendRenderProviderFrame(_ frame: RenderProviderFrame) async -> Bool
    func fetchRenderRequest(id: String) async throws -> RenderPreviewRequest
    func postRenderState(id: String, _ state: RenderPreviewStatePost) async throws
    func putRenderPage(id: String, n: Int, png: Data) async throws
    /// The reads `document` makes, as the reader of that file builds them.
    func renderResourceAccess(
        caller: RenderPreviewRequest.Caller,
        document: RenderPreviewRequest.Subject.Document
    ) -> MarkdownResourceAccess
}

/// The app's one owner of render preview: a server asks this app to draw a Markdown document
/// off screen for an agent (`oppi render`), and the app draws it at once, asking nobody.
///
/// - **Offer.** It declares the app on each server that offers render preview v1, with a
///   `render_provider` frame on that server's app-event stream: after `app_events_connected`,
///   and again whenever the scene's phase, App Lock, or Settings > Privacy & Security > Draw
///   Previews for Agents (`SettingsCatalog.renderPreviews`, `announce`) changes. The server asks
///   only an app that declared itself available, and skips a locked one and an iOS app that is
///   not in front.
/// - **Answer.** On `render_requested` it reads the request, then refuses it for a machine
///   reason (a subject kind it does not know, the switch off, App Lock on, an iOS app not in
///   front, or another request in hand on any server) or says it draws. One request is in hand
///   at a time across every server.
/// - **Draw.** It draws the document through the Markdown export at the request's window, less
///   the surface's insets (`RenderPreviewWidth`), loading its data sources without "Load live
///   data", uploads each page, then posts `done` with the report. The drawing is never on
///   screen: no window, controller or first responder, and the app's theme, text size and
///   window stay as they are.
/// - **End.** `render_settled` (cancelled, timed out) stops the draw. A draw under way on iOS
///   finishes inside the short background window the app already borrows
///   (`BackgroundKeepAlive`), or is abandoned with `not_active` when that window closes
///   (`backgroundWindowClosing`); switching previews off or App Lock locking abandons it with
///   `switched_off` or `locked`. A stopped draw still holds the app until its export returns.
///   The Mac app draws while hidden or minimized, without coming forward.
@MainActor
final class RenderPreviewController {
    static let shared = RenderPreviewController(environment: .live)

    /// What one drawing needs: the request's document and page, read through `access`.
    struct Drawing {
        let document: String
        let sourceFilePath: String?
        let access: MarkdownResourceAccess
        let page: FileShareService.MarkdownExportPage
        let idiom: RenderPreviewDeviceReport.Idiom
        let surface: RenderPreviewDeviceReport.Surface
        let window: Double
    }

    /// Where this app runs and what it reads of itself; `.live` in the app, a fake in tests.
    struct Environment {
        var idiom: RenderPreviewDeviceReport.Idiom
        /// The Mac app draws while it is not in front; iOS only while active.
        var worksInBackground: Bool
        /// Draw Previews for Agents is on.
        var isEnabled: @MainActor () -> Bool
        /// App Lock covers the app, or would as it comes forward (a hidden Mac app past its timeout).
        var isLocked: @MainActor () -> Bool
        /// The app's window, `[width, height]` in points.
        var window: @MainActor () -> [Double]
        var build: String
        var chatStyle: @MainActor () -> ChatTimelineChromeStyle
        var draw: @MainActor (Drawing) async -> FileShareService.MarkdownExportPages
    }

    private let environment: Environment
    private var servers: @MainActor () -> [String: any RenderPreviewServer] = { [:] }
    private var phase: RenderProviderFrame.Phase = .inactive
    /// The one request in hand: claimed once read, then drawn by `task`. It stays held until that
    /// task really ends, even after the request was settled or abandoned: the export does not
    /// stop on cancellation, so a request that comes meanwhile is refused as `busy` rather than
    /// started as a second export beside it.
    private var held: Held?
    private var observesLock = false

    private struct Held {
        let serverId: String
        let requestId: String
        var task: Task<Void, Never>?
        /// Settled by the server or abandoned by this app: its draw is cancelled and answered.
        var ended = false
    }

    init(environment: Environment) {
        self.environment = environment
    }

    // MARK: - Servers and the offer

    /// Reads its servers from `coordinator`'s connections, and declares the app again whenever
    /// App Lock locks or unlocks. Safe to call again.
    func start(coordinator: ConnectionCoordinator) {
        servers = { [weak coordinator] in coordinator?.connections ?? [:] }
        guard !observesLock else { return }
        observesLock = true
        observeLock()
    }

    /// Tests hand their own servers.
    func attach(servers: @escaping @MainActor () -> [String: any RenderPreviewServer]) {
        self.servers = servers
    }

    /// The frame this app declares itself with now.
    var providerFrame: RenderProviderFrame {
        RenderProviderFrame(
            available: environment.isEnabled(),
            phase: phase,
            locked: environment.isLocked(),
            idiom: environment.idiom,
            window: environment.window(),
            build: environment.build
        )
    }

    /// `serverId`'s app-event stream is up (`app_events_connected`): declare the app there.
    func streamConnected(serverId: String) {
        guard let server = servers()[serverId], server.offersRenderPreview else { return }
        let frame = providerFrame
        Task { _ = await server.sendRenderProviderFrame(frame) }
    }

    /// The scene moved: declare the new phase everywhere.
    func scenePhaseChanged(_ next: RenderProviderFrame.Phase) {
        guard next != phase else { return }
        phase = next
        announce()
    }

    /// The short background window the app borrowed is closing its sockets: a draw still under
    /// way is abandoned with `not_active` rather than left for the server's clock.
    func backgroundWindowClosing() {
        guard !environment.worksInBackground else { return }
        abandon(.notActive)
    }

    /// Declares the app's current frame on every server that offers render preview: after a
    /// phase or App Lock change, and when Draw Previews for Agents is switched. A draw under way
    /// when the switch goes off or App Lock locks is abandoned first, with that reason.
    func announce() {
        if !environment.isEnabled() {
            abandon(.switchedOff)
        } else if environment.isLocked() {
            abandon(.locked)
        }
        let frame = providerFrame
        for server in servers().values where server.offersRenderPreview {
            Task { _ = await server.sendRenderProviderFrame(frame) }
        }
    }

    private func observeLock() {
        withObservationTracking {
            _ = environment.isLocked()
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.announce()
                self.observeLock()
            }
        }
    }

    // MARK: - Requests

    /// `render_requested` from `serverId`: read the request within the server's 3 s, then refuse
    /// it or draw it.
    func requested(serverId: String, requestId: String) {
        guard let server = servers()[serverId] else { return }
        Task { await take(requestId, from: server, serverId: serverId) }
    }

    /// `render_settled`: the server ended the request. Its draw stops uploading and posting.
    func settled(serverId: String, requestId: String) {
        guard let held, !held.ended, held.serverId == serverId, held.requestId == requestId else { return }
        held.task?.cancel()
        self.held?.ended = true
    }

    /// Stops the draw in hand and tells its server why; the draw's end releases it.
    private func abandon(_ refusal: RenderPreviewRefusal) {
        guard let held, !held.ended, let task = held.task else { return }
        task.cancel()
        self.held?.ended = true
        guard let server = servers()[held.serverId] else { return }
        renderPreviewLogger.info("Render draw abandoned: \(refusal.rawValue, privacy: .public)")
        Task { try? await server.postRenderState(id: held.requestId, .refused(refusal)) }
    }

    private func take(_ requestId: String, from server: any RenderPreviewServer, serverId: String) async {
        let request: RenderPreviewRequest
        do {
            request = try await server.fetchRenderRequest(id: requestId)
        } catch {
            renderPreviewLogger.error("Render request read failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        if let refusal = refusal(for: request) {
            renderPreviewLogger.info("Render request refused: \(refusal.rawValue, privacy: .public)")
            try? await server.postRenderState(id: requestId, .refused(refusal))
            return
        }
        guard case .document(let document) = request.subject else { return }
        // Claimed before the next await: a second request read meanwhile is refused as busy.
        held = Held(serverId: serverId, requestId: requestId)
        let task = Task { await self.draw(request, document: document, on: server, serverId: serverId) }
        held?.task = task
    }

    /// Why this app cannot take `request` now, or nil when it draws it.
    private func refusal(for request: RenderPreviewRequest) -> RenderPreviewRefusal? {
        guard case .document = request.subject else { return .unsupportedSubject }
        if !environment.isEnabled() { return .switchedOff }
        if environment.isLocked() { return .locked }
        if !environment.worksInBackground, phase != .active { return .notActive }
        if held != nil { return .busy }
        return nil
    }

    // MARK: - Drawing

    private func draw(
        _ request: RenderPreviewRequest,
        document: RenderPreviewRequest.Subject.Document,
        on server: any RenderPreviewServer,
        serverId: String
    ) async {
        let id = request.id
        defer { if held?.serverId == serverId, held?.requestId == id { held = nil } }
        do {
            try await server.postRenderState(id: id, .drawing)
            try Task.checkCancellation()
            let started = ContinuousClock.now
            let pages = await environment.draw(drawing(for: request, document: document, server: server))
            try Task.checkCancellation()
            renderPreviewLogger.info(
                """
                Render drawn: \(pages.pngs.count, privacy: .public) pages in \(started.elapsedMs(), privacy: .public) ms, \
                main thread held \(pages.mainThreadMs, privacy: .public) ms
                """
            )
            ClientLog.info("RenderPreview", "Drawn", metadata: [
                "pages": String(pages.pngs.count),
                "drawMs": String(started.elapsedMs()),
                "mainThreadMs": String(pages.mainThreadMs),
            ])
            for (index, png) in pages.pngs.enumerated() {
                try await server.putRenderPage(id: id, n: index + 1, png: png)
                try Task.checkCancellation()
            }
            try await server.postRenderState(id: id, .done(report: pages.report))
        } catch {
            // Settled or abandoned: whoever stopped it has answered.
            guard !Task.isCancelled else { return }
            renderPreviewLogger.error("Render draw failed: \(error.localizedDescription, privacy: .public)")
            try? await server.postRenderState(id: id, .failed(message: UserFacingErrorText.normalize(error.localizedDescription)))
        }
    }

    private func drawing(
        for request: RenderPreviewRequest,
        document: RenderPreviewRequest.Subject.Document,
        server: any RenderPreviewServer
    ) -> Drawing {
        let page = request.page
        let contentWidth = CGFloat(RenderPreviewWidth.contentWidth(
            window: page.window, surface: document.surface, chatStyle: environment.chatStyle()
        ))
        // The page is the window's width, the document where the surface puts it, with a
        // margin of its own above and below.
        let padding = max(0, (CGFloat(page.window) - contentWidth) / 2).rounded(.down)
        return Drawing(
            document: Self.drawnText(of: document),
            sourceFilePath: document.sourceFilePath,
            access: server.renderResourceAccess(caller: request.caller, document: document)
                .reading(Self.liveReads(of: document)),
            page: FileShareService.MarkdownExportPage(
                contentWidth: contentWidth,
                scale: CGFloat(page.scale),
                horizontalPadding: padding,
                verticalPadding: Self.pageMargin,
                pageHeight: CGFloat(page.pageHeight),
                maxPages: page.maxPages
            ),
            idiom: environment.idiom,
            surface: document.surface,
            window: page.window
        )
    }

    /// Above the document's top and below its end on a drawn page.
    static let pageMargin: CGFloat = 24

    /// The text the surface draws: a plugin page's row reads its front matter and draws the rest;
    /// a chat reply draws all of it.
    static func drawnText(of document: RenderPreviewRequest.Subject.Document) -> String {
        guard document.surface == .page else { return document.markdown }
        return LiveDocumentFrontMatter(document.markdown)?.body ?? document.markdown
    }

    /// The document's data sources load at its controls' defaults, as after "Load live data":
    /// nobody is there to tap it, and Draw Previews for Agents is the owner's consent.
    static func liveReads(of document: RenderPreviewRequest.Subject.Document) -> LiveDocumentReads {
        let frontMatter = document.surface == .page ? LiveDocumentFrontMatter(document.markdown) : nil
        return LiveDocumentModel(frontMatter: frontMatter, refreshes: false, loadsOnOpen: true, key: nil).reads
    }
}

// MARK: - Width

/// The width a requested document is laid out at: the window width the agent asked for, less
/// what the surface puts around a document there. The server and the agent pass a window; the
/// insets are this app's own.
@MainActor
enum RenderPreviewWidth {
    /// - `chat`: the chat's row column (`ChatTimelineCachedHeightLayout.rowColumn`: 16 pt each
    ///   side, capped at the readable width), less the reply's own padding in the transcript style.
    /// - `page`: a plugin page's document section, an inset-grouped list capped at the readable
    ///   width (`ReadableContentWidth`), less the list's side margins: 20 pt in a regular-width
    ///   window, 16 in a compact one.
    static func contentWidth(
        window: Double, surface: RenderPreviewDeviceReport.Surface, chatStyle: ChatTimelineChromeStyle
    ) -> Double {
        let width = CGFloat(window)
        switch surface {
        case .chat:
            let padding = chatStyle.assistantBubble.padding
            return Double(ChatTimelineCachedHeightLayout.rowColumn(boundsWidth: width).width - padding.leading - padding.trailing)
        case .page:
            let margin: CGFloat = width >= regularWidth ? 20 : 16
            return Double(min(width, ReadableContentWidth.column) - margin * 2)
        }
    }

    /// The narrowest window this draws as regular width: an iPad's split halves and slide-over
    /// are compact below it, an iPad mini's full window is regular above it.
    static let regularWidth: CGFloat = 600
}

// MARK: - Live environment

@MainActor
extension RenderPreviewController.Environment {
    static var live: Self {
        Self(
            idiom: PlatformCapabilities.reportsAsMac
                ? .mac
                : UIDevice.current.userInterfaceIdiom == .pad ? .pad : .phone,
            worksInBackground: !PlatformCapabilities.suspendsInBackground,
            isEnabled: { AppPreferenceStore.RenderPreview.isEnabled },
            isLocked: { AppLockService.shared.requiresUnlock() },
            window: {
                let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
                let size = scene?.keyWindow?.bounds.size ?? scene?.windows.first?.bounds.size ?? .zero
                return [Double(size.width), Double(size.height)]
            },
            build: FileShareService.currentBuild,
            chatStyle: { ChatTimelineChromeStyle.for(AppPreferences.ChatDisplay.style) },
            draw: { drawing in
                await FileShareService.markdownExportPages(
                    document: drawing.document,
                    sourceFilePath: drawing.sourceFilePath,
                    resourceAccess: drawing.access,
                    page: drawing.page,
                    idiom: drawing.idiom,
                    surface: drawing.surface,
                    window: CGFloat(drawing.window)
                )
            }
        )
    }
}
