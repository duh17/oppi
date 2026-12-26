import CryptoKit
import UIKit

/// Why an embedded page can't run where it stands.
enum LivePageError: Error, Equatable {
    case notFound
    case tooLarge
    case unreadable
    /// It ran in circles.
    case stuck
}

/// Reads an embedded page (`MarkdownPageEmbed`) anew each time it starts.
typealias LivePageProvider = @MainActor (_ embed: MarkdownPageEmbed) async throws -> LivePageContent

/// A page as it runs in place: its HTML, and the folder its own files load from.
struct LivePageContent: Sendable {
    /// The largest page file that runs in place. A larger one still opens in the reader.
    static let maxBytes = 5 * 1024 * 1024

    let html: String
    let context: SandboxWebPageContext
    var revision: Int { html.hashValue }

    init(html: String, context: SandboxWebPageContext) {
        self.html = html
        self.context = context
    }

    /// The page `read` answers. Without a `context` it loads alone, under the name of `path`.
    @MainActor
    init(read: () async throws -> Data, context: SandboxWebPageContext?, path: String) async throws {
        let data: Data
        do {
            data = try await read()
        } catch let APIError.server(status, _) where status == 404 {
            throw LivePageError.notFound
        } catch let APIError.codedServer(status, _, _) where status == 404 {
            throw LivePageError.notFound
        }
        guard data.count <= Self.maxBytes else { throw LivePageError.tooLarge }
        guard let html = String(data: data, encoding: .utf8) else { throw LivePageError.unreadable }
        self.init(html: html, context: context ?? .entryOnly(filePath: path))
    }
}

/// The page an embed shows, by its file: two embeds of one file, whatever each calls it, are
/// one page.
struct LivePageID: Hashable, Sendable {
    let server: String?
    let workspace: String?
    let session: String?
    let path: String

    /// The view of one call of a chat (`McpAppRef.id`).
    init(app: String, session: String, server: String?) {
        self.server = server
        workspace = nil
        self.session = session
        // No path of a file has it.
        path = "\0mcp-app/\(app)"
    }

    init(_ embed: MarkdownPageEmbed) {
        server = embed.reference.sourceServerID
        workspace = embed.reference.workspaceID
        session = embed.reference.sourceSessionID
        path = embed.filePath
    }
}

/// How tall a page stands in a document: what it last asked for at that width, within bounds.
///
/// A page says its height once it is drawn, and again as it changes. `asks(_:at:)` answers the
/// height to take, or nil for none: a page as tall as whatever box it gets (`100vh`, with or
/// without a margin) would grow at each answer, so the second same difference ends it.
struct LivePageHeight: Equatable {
    static let fallback: CGFloat = 360
    static let least: CGFloat = 80
    static let most: CGFloat = 520

    private(set) var box: CGFloat
    /// The page is taller than it may stand here.
    private(set) var isCut = false
    private var lastExcess: CGFloat?

    init(_ box: CGFloat = Self.fallback) { self.box = Self.bounded(box) }

    static func bounded(_ height: CGFloat) -> CGFloat {
        height.isFinite ? min(max(height.rounded(.up), least), most) : fallback
    }

    /// The page's content is `content` tall in a box of `viewport`.
    mutating func asks(_ content: CGFloat, at viewport: CGFloat) -> CGFloat? {
        guard content.isFinite, content > 0, viewport > 0 else { return nil }
        let excess = content - viewport
        defer { lastExcess = excess }
        if excess > 0.5, let lastExcess, abs(lastExcess - excess) < 0.5, abs(viewport - box) < 1 { return nil }
        isCut = content > Self.most + 0.5
        let next = Self.bounded(content)
        guard abs(next - box) > 0.5 else { return nil }
        box = next
        return next
    }
}

/// The heights pages had, by width, so that one seen before stands at its height before it runs,
/// also after the app was closed: a hash of where the page is and a number, in the caches folder.
@MainActor
enum LivePageLayout {
    static let footerHeight: CGFloat = 40
    private static let fallbackWidth: CGFloat = 320
    private static let kept = 400
    private static let file = URL.cachesDirectory.appending(path: "live-page-heights.json")

    private struct Known: Codable {
        let key: String
        var height: CGFloat
    }

    /// The last one asked for at the end.
    private static var known: [Known] = (try? JSONDecoder().decode([Known].self, from: Data(contentsOf: file))) ?? []
    private static var saving: Task<Void, Never>?

    /// Pages that ran in circles: they wait for a tap, else each opening of the chat would start them again.
    private static let stuckKey = "livePages.stuck"

    static func stopsByItself(_ page: LivePageID) -> Bool {
        (UserDefaults.standard.stringArray(forKey: stuckKey) ?? []).contains(key(for: page, size: nil, width: 0))
    }

    static func stopsByItself(_ page: LivePageID, _ isStuck: Bool) {
        let name = key(for: page, size: nil, width: 0)
        let before = UserDefaults.standard.stringArray(forKey: stuckKey) ?? []
        guard isStuck || before.contains(name) else { return }
        UserDefaults.standard.set(Array((before.filter { $0 != name } + (isStuck ? [name] : [])).suffix(50)), forKey: stuckKey)
    }

    static func width(for size: MarkdownEmbedSize?, in available: CGFloat) -> CGFloat {
        let available = available.isFinite && available > 0 ? available : fallbackWidth
        return size.map { min(available, CGFloat($0.width)) } ?? available
    }

    /// The page's own box. A height written in the Markdown is the author's, and stays.
    static func boxHeight(for page: LivePageID, size: MarkdownEmbedSize?, width: CGFloat) -> CGFloat {
        if let height = size?.height { return LivePageHeight.bounded(CGFloat(height)) }
        let key = key(for: page, size: size, width: width)
        return known.last { $0.key == key }.map { LivePageHeight.bounded($0.height) } ?? LivePageHeight.fallback
    }

    static func rowHeight(for embed: MarkdownPageEmbed, width: CGFloat) -> CGFloat {
        boxHeight(for: LivePageID(embed), size: embed.size, width: width) + footerHeight
    }

    static func remember(_ height: CGFloat, for page: LivePageID, size: MarkdownEmbedSize?, width: CGFloat) {
        let key = key(for: page, size: size, width: width)
        if let last = known.last, last.key == key, last.height == height { return }
        known.removeAll { $0.key == key }
        known.append(Known(key: key, height: height))
        if known.count > kept { known.removeFirst(known.count - kept) }
        saving?.cancel()
        saving = Task { [known, file] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            await Task.detached(priority: .utility) {
                try? JSONEncoder().encode(known).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }.value
        }
    }

    private static func key(for id: LivePageID, size: MarkdownEmbedSize?, width available: CGFloat) -> String {
        let place = [id.server, id.workspace, id.session, id.path].map { $0 ?? "" }.joined(separator: "\n")
        let digest = SHA256.hash(data: Data(place.utf8)).prefix(9)
        return "\(Data(digest).base64EncodedString()) \(Int(width(for: size, in: available).rounded()))"
    }
}
