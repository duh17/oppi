import Foundation
import os
import Testing
import UIKit
@testable import Oppi

/// A relative link in an opened document names the file beside that document, wherever it was opened from: a link of
/// the document as the reader draws it, and the request its tap makes.
@Suite("Links of an opened document")
@MainActor
struct DocumentLinkTests {
    /// Documents by the way they are opened.
    enum Opened: String, CaseIterable, Sendable {
        /// Skills of an Oppi server and the host File Browser: a host file, really elsewhere when its folder is a link.
        case hostFile
        /// Skills of a Pi Roam's project: an item whose page says where the document is.
        case roamSkill
        /// A file a chat names outside its folders.
        case chatFile
        case workspaceFile

        var folder: String {
            switch self {
            case .hostFile: "/Users/ann/shared/skills/prune"
            case .roamSkill, .chatFile: "/Users/ann/.config/pi/skills/prune"
            case .workspaceFile: "skills/prune"
            }
        }

        @MainActor var access: FileViewerFileAccess {
            let source: FileBrowserContentSource = switch self {
            case .hostFile: .hostFile
            case .roamSkill: .item(id: "skill.p1.k", rev: "1", path: folder + "/SKILL.md")
            case .chatFile: .sessionFile(sessionId: "chat")
            case .workspaceFile: .workspaceFile
            }
            return FileViewerFileAccess(
                source: source, serverId: "server-a", workspaceId: self == .hostFile ? "" : "w1", worktreeId: nil,
                sessionId: self == .chatFile ? "chat" : nil, workspaceRuntime: .host,
                hostMount: self == .workspaceFile ? "/Users/ann/orchard" : nil
            )
        }

        var sourcePath: String { self == .roamSkill ? "prune.md" : folder + "/SKILL.md" }
    }

    @Test(arguments: Opened.allCases)
    func aLinkNamesTheFileBesideItsDocument(opened: Opened) throws {
        let up = (opened.folder as NSString).deletingLastPathComponent
        for (link, path, line, heading) in [
            ("references/read-only.md", opened.folder + "/references/read-only.md", nil, nil),
            ("./references/read-only.md", opened.folder + "/references/read-only.md", nil, nil),
            ("../graft/SKILL.md", up + "/graft/SKILL.md", nil, nil),
            ("references/read-only.md#the-steps", opened.folder + "/references/read-only.md", nil, "the-steps"),
            ("references/read-only.md:12", opened.folder + "/references/read-only.md", 12, nil),
            ("read-only.md:12", opened.folder + "/read-only.md", 12, nil),
            ("read-only.md#L12", opened.folder + "/read-only.md", 12, nil),
            ("references/my%20file.md", opened.folder + "/references/my file.md", nil, nil),
            ("<references/my file.md>", opened.folder + "/references/my file.md", nil, nil),
            ("references/", opened.folder + "/references", nil, nil),
        ] as [(String, String, Int?, String?)] {
            let reference = try #require(try tap(link, in: opened), "\(link) opens nothing")
            #expect(reference.fileCandidatePath == path, "\(link)")
            #expect(reference.kind == (path.hasPrefix("/") ? .hostFile : .workspaceFile))
            #expect(reference.lineAnchor?.range.lowerBound == line, "\(link)")
            #expect(reference.headingAnchor == heading.flatMap { ReaderHeadingAnchor(fragment: $0) }, "\(link)")
            #expect(reference.sourceServerID == "server-a")
        }
    }

    /// Where the document is a link itself, what lies beside the link counts too.
    @Test func aDocumentThatIsALinkIsTriedFromBothFolders() throws {
        let reference = try #require(try tap("references/a.md", in: .hostFile, openedAt: "/Users/ann/.pi/skills/prune/SKILL.md"))
        #expect(reference.candidatePaths == [
            "/Users/ann/shared/skills/prune/references/a.md", "/Users/ann/.pi/skills/prune/references/a.md",
        ])
        #expect(try tap("/etc/hosts.txt", in: .hostFile, openedAt: "/Users/ann/x/SKILL.md")?.candidatePaths == ["/etc/hosts.txt"])
    }

    /// A link that leads out of the workspace is the computer's file; one nobody can place says so at the tap.
    @Test func aLinkOutOfTheWorkspaceIsTheHostsFile() throws {
        let reference = try #require(try tap("../../../pears/my%20plan.md:3", in: .workspaceFile))
        #expect(reference.kind == .hostFile)
        #expect(reference.fileCandidatePath == "/Users/ann/pears/my plan.md")
        #expect(reference.lineAnchor?.range == 3 ... 3)
        #expect(reference.shownTarget == "../../../pears/my plan.md:3")

        var unknown = Opened.workspaceFile.access
        unknown.hostMount = nil
        let lost = try #require(try tap("../../../pears/plan.md", in: .workspaceFile, access: unknown))
        #expect(lost.fileCandidatePath == nil)
    }

    /// Addresses stay addresses.
    @Test func whatIsNoFileStaysWhatItIs() {
        for (link, isDropped) in [("tel:12", true), ("com.example:open", true), ("example.com:8080", true), ("mailto:ann@example.com", false)] {
            let blocks = MarkdownWikiLinkRewriter.rewrite(
                blocks: parseCommonMark("[x](\(link))"), serverID: "server-a", workspaceID: "w1", sourceDirectory: "docs"
            )
            #expect(blocks == [.paragraph(isDropped ? [.text("x")] : [.link(children: [.text("x")], destination: link)])])
        }
    }

    /// An item that names no place on the computer has nothing beside it.
    @Test func anItemWithoutAPathNamesNoFile() throws {
        let access = FileViewerFileAccess(
            source: .item(id: "i-1", rev: "1"), serverId: "server-a", workspaceId: "w1", worktreeId: nil,
            sessionId: nil, workspaceRuntime: nil
        )
        #expect(try tap("references/a.md", in: .roamSkill, access: access)?.fileCandidatePath == nil)
    }

    /// A picture reads by the same path as a link. A server without computer-wide files is asked for the project's.
    @Test(arguments: [true, false])
    func aPictureReadsBesideItsDocument(servesHostFiles: Bool) async throws {
        let api = Self.makeAPI()
        let queries = OSAllocatedUnfairLock(initialState: [String]())
        let routes = TestURLProtocol.routeScope { request in
            if request.url?.path == "/server/info" {
                return try mockJSONResponse(json: Self.info(hostFiles: servesHostFiles), for: request)
            }
            queries.withLock { $0.append(request.url?.query(percentEncoded: false) ?? "") }
            return try mockJSONResponse(json: "png", for: request)
        }
        defer { routes.end() }
        _ = try await api.serverInfo()
        guard case .markdown(_, let path, let reader, _, _) = Opened.roamSkill.access.fullScreenContent(
            text: "# Prune", sourcePath: "prune.md", api: api, audioPlayer: nil
        ) else { return #expect(Bool(false), "no Markdown reader") }
        let config = AssistantMarkdownContentView.Configuration.make(
            content: "", isStreaming: false, themeID: .dark, resourceAccess: reader, sourceFilePath: path
        )
        let blocks = MarkdownWikiLinkRewriter.rewrite(
            blocks: parseCommonMark("![Cut](art/a%20cut.png)"), serverID: "server-a", workspaceID: "w1",
            sourceDirectory: config.sourceDirectory
        )
        let picture = Opened.roamSkill.folder + "/art/a cut.png"
        #expect(blocks == [.paragraph([.image(alt: "Cut", source: picture, size: nil)])])
        _ = try await reader.fetchHostFile?(picture, nil)
        #expect(queries.withLock { $0 } == [
            servesHostFiles ? "origin=host&path=\(picture)" : "origin=workspace&workspaceId=w1&path=\(picture)",
        ])
    }

    /// `![[page.html]]` in a skill's document on a Pi Roam runs the page beside it, asked for as the project's.
    @Test func aPageInASkillsDocumentRunsFromBesideIt() async throws {
        let api = Self.makeAPI()
        let queries = OSAllocatedUnfairLock(initialState: [String]())
        let routes = TestURLProtocol.routeScope { request in
            if request.url?.path == "/server/info" {
                return try mockJSONResponse(json: Self.info(hostFiles: false), for: request)
            }
            queries.withLock { $0.append(request.url?.query(percentEncoded: false) ?? "") }
            let page = "<!doctype html><body style='margin:0'><div id='d'></div><script>d.style.height = '211px'</script>"
            return try mockJSONResponse(json: page, for: request)
        }
        defer { routes.end() }
        _ = try await api.serverInfo()
        guard case .markdown(_, let path, let reader, _, _) = Opened.roamSkill.access.fullScreenContent(
            text: "# Prune", sourcePath: "prune.md", api: api, audioPlayer: nil
        ) else { return #expect(Bool(false), "no Markdown reader") }
        let config = AssistantMarkdownContentView.Configuration.make(
            content: "", isStreaming: false, themeID: .dark, resourceAccess: reader, sourceFilePath: path
        )
        let embed = try #require(FlatSegment.build(
            from: parseCommonMark("![[page.html]]"), themeID: .dark, serverID: "server-a", workspaceID: "w1",
            sourceDirectory: config.sourceDirectory
        ).compactMap { if case .page(let embed) = $0 { embed } else { nil } }.first)
        let load = try #require(reader.loadMarkdownPage)
        let content = try await load(embed)
        #expect(queries.withLock { $0 } == ["origin=workspace&workspaceId=w1&path=\(Opened.roamSkill.folder)/page.html"])

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        let box = UIView(frame: CGRect(x: 10, y: 100, width: 370, height: 360))
        window.addSubview(box)
        let host = LivePageHost(content: content, title: "Page")
        defer {
            host.end()
            window.isHidden = true
        }
        var height: CGFloat = 0
        host.onEvent = { if case .height(let content, _) = $0 { height = content } }
        host.show(in: box, at: .document)
        host.start()
        for _ in 0 ..< 200 where height != 211 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(height == 211, "the page's script did not run")
    }

    private static func makeAPI() -> APIClient {
        let configuration = URLSessionConfiguration.ephemeral
        TestURLProtocol.install(in: configuration)
        return APIClient(baseURL: testUnwrap(URL(string: "https://server.example.com")), token: "t", configuration: configuration)
    }

    private nonisolated static func info(hostFiles: Bool) -> String {
        #"{"name":"t","version":"1","uptime":1,"os":"darwin","arch":"arm64","hostname":"t","nodeVersion":"1","piVersion":"1","configVersion":1,"#
            + #""capabilities":{"sessionStream":{"version":1},"appEventStream":{"version":1},"surfaces":{"version":1,"agents":false,"extensions":false,"pairingApprovals":true,"git":false,"serverSettings":false,"files":true,"hostFiles":\#(hostFiles)}},"#
            + #""stats":{"workspaceCount":0,"activeSessionCount":0,"totalSessionCount":0,"skillCount":0,"modelCount":0}}"#
    }

    /// The request a tap on `[x](link)` makes in the reader of the document `opened`.
    private func tap(
        _ link: String, in opened: Opened, openedAt: String? = nil, access: FileViewerFileAccess? = nil
    ) throws -> ResourceReference? {
        guard case .markdown(_, let path, let reader, _, _) = (access ?? opened.access).fullScreenContent(
            text: "# Prune", sourcePath: opened.sourcePath, pagePath: openedAt, api: Self.makeAPI(), audioPlayer: nil
        ) else { throw CocoaError(.coderInvalidValue) }
        let config = AssistantMarkdownContentView.Configuration.make(
            content: "", isStreaming: false, themeID: .dark, resourceAccess: reader, sourceFilePath: path
        )
        let identity = reader.identity
        let blocks = MarkdownWikiLinkRewriter.rewrite(
            blocks: parseCommonMark("[x](\(link))"), serverID: identity.serverID, workspaceID: identity.workspaceID,
            sessionID: identity.sessionID, sourceDirectory: config.sourceDirectory
        )
        guard case .paragraph(let inlines)? = blocks.first, case .link(_, let destination?)? = inlines.first,
              let url = URL(string: destination) else { return nil }
        let request = MarkdownLinkInteractionSupport.classify(
            url, serverID: identity.serverID, workspaceID: identity.workspaceID, sessionID: identity.sessionID,
            routesFileReferencesThroughSession: identity.routesFileReferencesThroughSession,
            workspaceRuntime: identity.workspaceRuntime, hostFolder: identity.hostFolder(ofFilePath: path)
        )
        switch request {
        case .resourceReference(let reference)?, .sessionFile(let reference)?: return reference
        default: return nil
        }
    }
}
