import Foundation

/// Rewrites wiki links and GitHub-style Markdown file links onto the shared
/// `ResourceReference` pipeline, and classifies bang embeds after origin checks.
///
/// Supported wiki syntax: `[[target]]`, `[[target|label]]`, and `![[target]]` /
/// `![alt](path)` embeds of Oppi-backed image, audio, video, a 3D model, or a
/// data file drawn as a table (`csv`, `tsv`) or a map (`geojson`, `topojson`).
/// A `stream:<name>` target is a live stream of the document's server: the same
/// bang embeds it in place (`MarkdownStreamEmbed`), and a link opens its viewer.
///
/// The raw target stays unresolved. A workspace-relative file candidate travels
/// beside it so tap-time resolution can compare that candidate with exact Oppi
/// session matches. Only relative-path rules apply to the wiki file candidate:
/// `./` or `../` resolve against the source markdown file's directory — and so
/// does any relative path in a note that has no workspace root, a host file or
/// `~/...` — while every other wiki path reads from the workspace or worktree
/// root. An extensionless path keeps its own name (see
/// `WikiLinkFileCandidatePolicy`, which decides at tap time whether it is a
/// file, its `.md` note, or a folder).
///
/// Standard Markdown `[label](path)` destinations reuse the same unresolved
/// resource-reference URLs. Those paths do not gain `.md`; they are read as
/// written in a URL (`my%20file.md`), and `x.md:12` names a line. When a source
/// directory is known they join against it; otherwise they stay workspace-root
/// relative. `http`, `https`, `mailto`, `oppi`, `oppi-session-file`, and already
/// rewritten resource-reference destinations stay unchanged.
enum MarkdownWikiLinkRewriter {
    private struct ParsedWikiTarget {
        let path: String
        let lineAnchor: SourceLineAnchor?
        var headingAnchor: ReaderHeadingAnchor?
    }

    /// Whether `rawTarget` names a file a wiki link may open (the pre-pass asks).
    static func isPotentiallySupportedWikiTarget(_ rawTarget: String) -> Bool {
        classifyWikiTarget(rawTarget) != nil
    }

    private struct RewriteContext {
        let serverID: String?
        let workspaceID: String?
        let sessionID: String?
        let sourceDirectory: String?
        var linksHeadings = false
        /// Inside a table cell or a heading, which draw as text and cannot host
        /// a picture or a player: an embed there is a link that opens it.
        var embedsAsLinks = false
        /// Inside a link's own words, where a path is part of that link.
        var isInLink = false
        /// A person's message: its paths are links, and all else stays as typed.
        var onlyPaths = false
    }

    static func rewrite(
        blocks: [MarkdownBlock],
        serverID: String? = nil,
        workspaceID: String?,
        sessionID: String? = nil,
        sourceDirectory: String?,
        linksHeadings: Bool = false
    ) -> [MarkdownBlock] {
        let context = RewriteContext(
            serverID: serverID,
            workspaceID: workspaceID,
            sessionID: sessionID,
            sourceDirectory: sourceDirectory,
            linksHeadings: linksHeadings
        )
        return rewrite(blocks: blocks, context: context)
    }

    /// `blocks` with the paths in their code spans as links, and nothing else changed.
    static func linkingPaths(
        in blocks: [MarkdownBlock],
        serverID: String?,
        workspaceID: String?,
        sessionID: String?
    ) -> [MarkdownBlock] {
        rewrite(blocks: blocks, context: RewriteContext(
            serverID: serverID, workspaceID: workspaceID, sessionID: sessionID, sourceDirectory: nil, onlyPaths: true
        ))
    }

    private struct ClassifiedWikiTarget {
        let parsed: ParsedWikiTarget
        let kind: ResourceReferenceKind
        let path: String
    }

    private static func classifyWikiTarget(
        _ target: String,
        sourceDirectory: String? = nil
    ) -> ClassifiedWikiTarget? {
        let trimmedTarget = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isRFC3986NetworkPath(trimmedTarget) else { return nil }
        guard let parsed = parseWikiTarget(target) else { return nil }

        // A wiki path reads from the workspace or worktree root, as Obsidian reads a
        // vault-root link, and only `./` or `../` reads from the note's folder. A note
        // with no root (a host file, `~/...`) has nothing else to read from, so every
        // relative path in it reads from its own folder.
        let path = slashSeparated(parsed.path)
        let readsFromNote = path.hasPrefix("./") || path.hasPrefix("../") || isHostDirectory(sourceDirectory)
        return locatedTarget(
            parsed,
            path: path,
            sourceDirectory: sourceDirectory,
            joiningSourceDirectory: readsFromNote
        )
    }

    /// Accept absolute POSIX paths, bare `~` / `~/...`, and local `file://` URLs.
    /// Reject `~user`, non-local file URLs, query strings, and relative leftovers.
    static func resolvedHostPath(_ rawPath: String) -> String? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !contains("?", in: trimmed),
              !contains("\0", in: trimmed),
              !isRFC3986NetworkPath(trimmed) else {
            return nil
        }

        if trimmed.lowercased().hasPrefix("file://") {
            return expandLocalFileURL(trimmed)
        }
        if trimmed.lowercased().hasPrefix("file:") {
            return nil
        }

        if trimmed == "~" || trimmed.hasPrefix("~/") {
            return trimmed
        }

        if trimmed.hasPrefix("~") {
            return nil
        }

        guard trimmed.hasPrefix("/") else { return nil }
        return normalizeAbsoluteHostPath(trimmed)
    }

    /// Collapse `.` and `..` after source-directory join so `/tmp/./topic`
    /// and `/tmp/notes/../topic` stay host files at `/tmp/topic`.
    private static func normalizeAbsoluteHostPath(_ path: String) -> String? {
        var output: [String] = []
        for partSubsequence in path.split(separator: "/", omittingEmptySubsequences: true) {
            let part = String(partSubsequence).trimmingCharacters(in: .whitespacesAndNewlines)
            if part.isEmpty || part == "." { continue }
            if part == ".." {
                if !output.isEmpty { output.removeLast() }
                continue
            }
            output.append(part)
        }
        guard !output.isEmpty else { return nil }
        return "/" + output.joined(separator: "/")
    }

    private static func expandLocalFileURL(_ raw: String) -> String? {
        guard let url = URL(string: raw),
              url.scheme?.lowercased() == "file",
              url.isFileURL,
              (url.host ?? "").isEmpty,
              url.query == nil,
              url.fragment == nil else {
            return nil
        }

        let path = url.path
        guard path.hasPrefix("/"), !path.isEmpty else { return nil }
        return path
    }

    private static func rewrite(blocks: [MarkdownBlock], context: RewriteContext) -> [MarkdownBlock] {
        blocks.map { rewrite(block: $0, context: context) }
    }

    private static func rewrite(block: MarkdownBlock, context: RewriteContext) -> MarkdownBlock {
        var linking = context
        linking.embedsAsLinks = true
        switch block {
        case .heading(let level, let inlines):
            return .heading(level: level, inlines: rewrite(inlines: inlines, context: linking))
        case .paragraph(let inlines):
            return .paragraph(rewrite(inlines: inlines, context: context))
        case .blockQuote(let children):
            return .blockQuote(rewrite(blocks: children, context: context))
        case .unorderedList(let items):
            return .unorderedList(items.map { rewrite(blocks: $0, context: context) })
        case .orderedList(let start, let items):
            return .orderedList(start: start, items.map { rewrite(blocks: $0, context: context) })
        case .taskList(let items):
            return .taskList(items.map { item in
                MarkdownBlock.TaskItem(
                    checked: item.checked,
                    content: rewrite(blocks: item.content, context: context),
                    sourceLine: item.sourceLine,
                    isPartial: item.isPartial
                )
            })
        case .table(let headers, let rows, let alignments):
            return .table(
                headers: headers.map { rewrite(inlines: $0, context: linking) },
                rows: rows.map { row in row.map { rewrite(inlines: $0, context: linking) } },
                alignments: alignments
            )
        case .codeBlock, .thematicBreak, .htmlBlock, .math, .divFence:
            return block
        }
    }

    private static func rewrite(inlines: [MarkdownInline], context: RewriteContext) -> [MarkdownInline] {
        var result: [MarkdownInline] = []
        result.reserveCapacity(inlines.count)

        for inline in inlines {
            switch inline {
            case .text where context.onlyPaths, .link where context.onlyPaths, .image where context.onlyPaths:
                result.append(inline)
            case .text(let text):
                result.append(contentsOf: rewriteText(text, context: context))
            case .emphasis(let children):
                result.append(.emphasis(rewrite(inlines: children, context: context)))
            case .strong(let children):
                result.append(.strong(rewrite(inlines: children, context: context)))
            case .strikethrough(let children):
                result.append(.strikethrough(rewrite(inlines: children, context: context)))
            case .styled(let style, let children):
                result.append(.styled(style, rewrite(inlines: children, context: context)))
            case .link(let children, let destination):
                var inLink = context
                inLink.isInLink = true
                result.append(contentsOf: rewriteMarkdownLink(
                    children: rewrite(inlines: children, context: inLink),
                    destination: destination,
                    context: context
                ))
            case .image(let alt, let source, _):
                result.append(contentsOf: rewriteMarkdownImage(
                    alt: alt,
                    source: source,
                    context: context
                ))
            case .code(let code):
                result.append(pathLink(code, context: context) ?? inline)
            case .videoEmbed, .audioEmbed, .usdzEmbed, .dataEmbed, .streamEmbed, .pageEmbed, .softBreak, .hardBreak, .html,
                 .math:
                result.append(inline)
            }
        }

        return result
    }

    private struct SpanKey: Hashable {
        let code: String
        let serverID: String?
        let workspaceID: String?
        let sessionID: String?
        let sourceDirectory: String?
    }

    /// Where each code span leads, nil for one that is no path: a list being
    /// streamed is built again whole at each tick.
    private static let spans = LockedMemo<SpanKey, String?>(limit: 2_000)

    /// A code span that is a path (`WrittenPath`) as a link that looks like it,
    /// or nil. It reads its place as a wiki link does: from the root, and `./`
    /// or `../` from the document's folder. Where no server and workspace are
    /// known there is nothing to open, so it stays code.
    private static func pathLink(_ code: String, context: RewriteContext) -> MarkdownInline? {
        guard !context.isInLink, context.workspaceID?.isEmpty == false else { return nil }
        let key = SpanKey(
            code: code, serverID: context.serverID, workspaceID: context.workspaceID,
            sessionID: context.sessionID, sourceDirectory: context.sourceDirectory
        )
        return spans.value(for: key) { pathDestination(code, context: context) }
            .map { .link(children: [.code(code)], destination: $0) }
    }

    private static func pathDestination(_ code: String, context: RewriteContext) -> String? {
        pathReference(
            code, serverID: context.serverID, workspaceID: context.workspaceID,
            sessionID: context.sessionID, sourceDirectory: context.sourceDirectory
        ).flatMap(ResourceReferenceURL.make)?.absoluteString
    }

    /// What code span `code` names by its form, nil for one that is no path.
    static func pathReference(
        _ code: String, serverID: String?, workspaceID: String?, sessionID: String?, sourceDirectory: String?
    ) -> ResourceReference? {
        guard let written = WrittenPath(code) else { return nil }
        // A Windows path keeps its spelling for its own server to read.
        let place = contains("\\", in: written.path)
            ? nil
            : classifyWikiTarget(written.path, sourceDirectory: sourceDirectory)
        // Normalizing drops the slash that says it is a folder.
        let candidate = place.map { $0.path.hasSuffix("/") || !written.path.hasSuffix("/") ? $0.path : $0.path + "/" }
        return ResourceReference(
            target: written.path,
            sourceServerID: serverID,
            workspaceID: workspaceID,
            sourceSessionID: sessionID,
            fileCandidatePath: candidate ?? written.path,
            kind: place?.kind ?? .workspaceFile,
            lineAnchor: written.lineAnchor,
            isWrittenPath: true
        )
    }

    private static func rewriteText(_ text: String, context: RewriteContext) -> [MarkdownInline] {
        // Every text node of every block comes through here: a byte search, not
        // Foundation's `contains`, which cost more than parsing the document.
        guard UTF8Search.range(of: "[[", in: text) != nil else { return [.text(text)] }

        var result: [MarkdownInline] = []
        var cursor = text.startIndex

        while cursor < text.endIndex,
              let open = text.range(of: "[[", range: cursor ..< text.endIndex) {
            let bangIndex: String.Index? = {
                guard open.lowerBound > cursor else { return nil }
                let candidate = text.index(before: open.lowerBound)
                return text[candidate] == "!" ? candidate : nil
            }()
            let prefixEnd = bangIndex ?? open.lowerBound
            if prefixEnd > cursor {
                result.append(.text(String(text[cursor ..< prefixEnd])))
            }

            let contentStart = open.upperBound
            guard let close = text.range(of: "]]", range: contentStart ..< text.endIndex) else {
                result.append(.text(String(text[prefixEnd ..< text.endIndex])))
                return result
            }

            let rawContent = String(text[contentStart ..< close.lowerBound])
            if bangIndex != nil {
                result.append(contentsOf: rewriteWikiBang(
                    rawContent: rawContent,
                    literal: String(text[open.lowerBound ..< close.upperBound]),
                    context: context
                ))
            } else if let rewritten = inline(forWikiLinkContent: rawContent, context: context) {
                result.append(rewritten)
            } else if context.linksHeadings, let heading = headingLink(forWikiLinkContent: rawContent) {
                result.append(heading)
            } else {
                result.append(.text(String(text[open.lowerBound ..< close.upperBound])))
            }
            cursor = close.upperBound
        }

        if cursor < text.endIndex {
            result.append(.text(String(text[cursor ..< text.endIndex])))
        }

        return result.isEmpty ? [.text(text)] : result
    }

    /// `[[#Heading]]` or `[[#Heading|label]]`: a link to a heading of this
    /// document, in a reader that scrolls to headings.
    private static func headingLink(forWikiLinkContent rawContent: String) -> MarkdownInline? {
        let (target, label) = wikiLinkParts(rawContent)
        guard target.hasPrefix("#"), let anchor = wikiHeadingAnchor(target) else { return nil }
        let shown = label == target ? String(target.dropFirst()).trimmingCharacters(in: .whitespaces) : label
        return .link(children: [.text(shown)], destination: anchor.linkDestination)
    }

    private static func inline(
        forWikiLinkContent rawContent: String,
        context: RewriteContext
    ) -> MarkdownInline? {
        let (target, label) = wikiLinkParts(rawContent)
        if let name = MarkdownStreamEmbed.name(fromTarget: target) {
            return .link(children: [.text(label)], destination: MarkdownStreamEmbed.link(name))
        }
        guard let reference = resourceReference(
            forWikiLinkContent: rawContent,
            context: context
        ) else { return nil }
        guard let url = ResourceReferenceURL.make(reference) else {
            return .text(reference.visibleLabel ?? reference.target)
        }
        return .link(
            children: [.text(reference.visibleLabel ?? reference.target)],
            destination: url.absoluteString
        )
    }

    private enum BangEmbedDialect {
        case wiki
        case markdown
    }

    /// Shared bang-embed decision: dialect parse → origin/scheme → allowed
    /// ResourceReference or remote-image → FileKind category.
    private enum BangEmbedOutcome {
        case image(source: String)
        case video(MarkdownVideoEmbed)
        case audio(MarkdownAudioEmbed)
        case usdz(MarkdownUSDZEmbed)
        case data(MarkdownDataEmbed)
        /// A live stream; its label and size come from the dialect's own text.
        case stream(name: String)
        /// A running page; its size comes from the dialect's own text.
        case page(ResourceReference)
        case fileLink(MarkdownInline)
        case remoteImage(source: String)
        case failClosed
    }

    private static func rewriteWikiBang(
        rawContent: String,
        literal: String,
        context: RewriteContext
    ) -> [MarkdownInline] {
        let parsed = wikiLinkParts(rawContent)
        // Text after the first pipe that ends in `|300` or `|300x200` sizes
        // the embed; the rest is its label.
        let sized: (label: String, size: MarkdownEmbedSize?) = rawContent.contains("|")
            ? MarkdownEmbedSize.split(label: parsed.label)
            : (parsed.label, nil)
        let label = sized.label.isEmpty ? parsed.target : sized.label
        switch bangEmbedOutcome(
            rawTarget: parsed.target,
            visibleLabel: label,
            dialect: .wiki,
            context: context
        ) {
        case .image(let source):
            return [.image(alt: label, source: source, size: sized.size)]
        case .video(let embed):
            return [.videoEmbed(embed)]
        case .audio(let embed):
            return [.audioEmbed(embed)]
        case .usdz(let embed):
            return [.usdzEmbed(embed)]
        case .data(let embed):
            return [.dataEmbed(embed)]
        case .stream(let name):
            return [.streamEmbed(MarkdownStreamEmbed(
                name: name,
                label: sized.label.isEmpty || sized.label == parsed.target ? nil : sized.label,
                size: sized.size,
                serverID: context.serverID
            ))]
        case .page(let reference):
            return [.pageEmbed(MarkdownPageEmbed(reference: reference, size: sized.size))]
        case .fileLink(let inline):
            return [inline]
        case .remoteImage, .failClosed:
            if let rewritten = inline(forWikiLinkContent: rawContent, context: context) {
                return [.text("!"), rewritten]
            }
            return [.text("!"), .text(literal)]
        }
    }

    private static func rewriteMarkdownImage(
        alt: String,
        source: String?,
        context: RewriteContext
    ) -> [MarkdownInline] {
        // Obsidian sizes an image from its alt text: `![250](url)`, `![Chart|250x100](url)`.
        let (alt, size) = MarkdownEmbedSize.split(label: alt)
        guard let source, !source.isEmpty else {
            return [.image(alt: alt, source: source, size: size)]
        }
        let trimmedAlt = alt.trimmingCharacters(in: .whitespacesAndNewlines)
        let visibleLabel = trimmedAlt.isEmpty ? source : trimmedAlt
        switch bangEmbedOutcome(
            rawTarget: source,
            visibleLabel: visibleLabel,
            dialect: .markdown,
            context: context
        ) {
        case .image(let resolvedSource):
            return [.image(alt: alt, source: resolvedSource, size: size)]
        case .video(let embed):
            return [.videoEmbed(embed)]
        case .audio(let embed):
            return [.audioEmbed(embed)]
        case .usdz(let embed):
            return [.usdzEmbed(embed)]
        case .data(let embed):
            return [.dataEmbed(embed)]
        case .stream(let name):
            return [.streamEmbed(MarkdownStreamEmbed(
                name: name,
                label: trimmedAlt.isEmpty ? nil : trimmedAlt,
                size: size,
                serverID: context.serverID
            ))]
        case .page(let reference):
            return [.pageEmbed(MarkdownPageEmbed(reference: reference, size: size))]
        case .fileLink(let inline):
            return [inline]
        case .remoteImage(let remoteSource):
            return [.image(alt: alt, source: remoteSource, size: size)]
        case .failClosed:
            return [.image(alt: alt, source: nil, size: size)]
        }
    }

    private static func bangEmbedOutcome(
        rawTarget: String,
        visibleLabel: String,
        dialect: BangEmbedDialect,
        context: RewriteContext
    ) -> BangEmbedOutcome {
        let trimmed = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failClosed }

        if let scheme = rfc3986Scheme(of: trimmed), scheme != "file" {
            if scheme == "https" || scheme == "http" {
                return remoteImageOrFailClosedAV(trimmed)
            }
            if scheme == MarkdownStreamEmbed.scheme, let name = MarkdownStreamEmbed.name(fromTarget: trimmed) {
                // Text cannot host a live picture: there it is a link to the viewer.
                return context.embedsAsLinks
                    ? .fileLink(.link(children: [.text(visibleLabel)], destination: MarkdownStreamEmbed.link(name)))
                    : .stream(name: name)
            }
            if LiveDocumentSourcePath.isSource(trimmed) {
                // A plugin's source on the document's server: a track, a table or a map
                // by its extension. The loader checks the path's grammar before it asks,
                // and a path outside it draws its card, so the embed is made either way.
                guard !context.embedsAsLinks else { return .fileLink(.text(visibleLabel)) }
                let file = trimmed.split(separator: "?", maxSplits: 1).first.map(String.init) ?? trimmed
                let reference = ResourceReference(
                    target: trimmed,
                    sourceServerID: context.serverID,
                    workspaceID: context.workspaceID,
                    sourceSessionID: context.sessionID,
                    fileCandidatePath: trimmed,
                    visibleLabel: visibleLabel
                )
                if file.hasSuffix(".\(LiveDocumentSourcePath.Format.audio.rawValue)") {
                    return .audio(MarkdownAudioEmbed(reference: reference))
                }
                return .data(MarkdownDataEmbed(reference: reference, kind: sourceDataKind(file)))
            }
            return .failClosed
        }

        // RFC 3986 network-path (`//host/path`) is not a POSIX file.
        if isRFC3986NetworkPath(trimmed) {
            return .failClosed
        }

        let classified: ClassifiedWikiTarget?
        switch dialect {
        case .wiki:
            classified = classifyWikiTarget(trimmed, sourceDirectory: context.sourceDirectory)
        case .markdown:
            classified = classifyMarkdownLinkTarget(trimmed, sourceDirectory: context.sourceDirectory)
        }
        guard let classified else { return .failClosed }

        if classified.parsed.lineAnchor != nil || context.embedsAsLinks {
            return .fileLink(fileLinkInline(
                rawTarget: trimmed,
                classified: classified,
                visibleLabel: visibleLabel,
                context: context
            ))
        }

        // Origin is an allowed workspace or owner-host file. The format's family
        // decides the embed only after that origin check.
        let format = ContentFormat(path: classified.path)
        func reference() -> ResourceReference {
            embedReference(rawTarget: trimmed, classified: classified, visibleLabel: visibleLabel, context: context)
        }
        switch format.family {
        case .table, .geo:
            if let kind = format.row.flatMap(MarkdownDataKind.init(row:)) {
                return .data(MarkdownDataEmbed(
                    reference: reference(),
                    kind: kind,
                    // A wiki path reads from the workspace root; the note's folder is the
                    // other place the writer may mean, tried by the loader after a miss.
                    noteFolderPath: dialect == .wiki
                        ? workspaceNoteFolderReading(classified.parsed.path, sourceDirectory: context.sourceDirectory)
                        : nil
                ))
            }
        case .image:
            return .image(source: classified.path)
        case .video:
            return .video(MarkdownVideoEmbed(reference: reference()))
        case .audio:
            return .audio(MarkdownAudioEmbed(reference: reference()))
        case .model3d:
            return .usdz(MarkdownUSDZEmbed(reference: reference()))
        case .text:
            // Markdown `![]()` is image syntax. Extensionless workspace/host
            // targets stay images so byte inspection can still choose GIF/WebP/
            // SVG. Wiki `![[]]` keeps the `.md` suffix and file-link behavior.
            if dialect == .markdown, format.kind == .plain {
                return .image(source: classified.path)
            }
        case .html:
            return .page(reference())
        case .document, .diagram, .binary:
            break
        }
        return .fileLink(fileLinkInline(
            rawTarget: trimmed,
            classified: classified,
            visibleLabel: visibleLabel,
            context: context
        ))
    }

    /// What a `datasource:` file draws as. A data-source path is a plugin's
    /// route, not a file format: its loader answers `.geojson` with a map and
    /// reads every other path as a table, or refuses it in words, matching
    /// the suffix case-sensitively as the loader does.
    private static func sourceDataKind(_ file: String) -> MarkdownDataKind {
        file.hasSuffix(".geojson") ? .geojson : .csv
    }

    /// A remote image loads on tap; remote media and data files are never
    /// fetched from the internet.
    private static func remoteImageOrFailClosedAV(_ source: String) -> BangEmbedOutcome {
        let typePath = URL(string: source)?.path ?? source
        switch ContentFormat(path: typePath).family {
        case .table, .geo, .video, .audio, .model3d:
            return .failClosed
        case .image, .document, .diagram, .html, .text, .binary:
            return .remoteImage(source: source)
        }
    }

    private static func wikiLinkParts(_ rawContent: String) -> (target: String, label: String) {
        let normalizedContent = rawContent.replacingOccurrences(of: #"\|"#, with: "|")
        let pieces = normalizedContent.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        let target = pieces.first.map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        let rawLabel = pieces.count == 2 ? String(pieces[1]) : target
        let label = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        return (target, label.isEmpty ? target : label)
    }

    private static func fileLinkInline(
        rawTarget: String,
        classified: ClassifiedWikiTarget,
        visibleLabel: String,
        context: RewriteContext
    ) -> MarkdownInline {
        let reference = resourceReference(
            rawTarget: rawTarget,
            classified: classified,
            visibleLabel: visibleLabel,
            context: context,
            includeWorkspaceCandidateWithoutScope: false
        )
        guard let url = ResourceReferenceURL.make(reference) else {
            return .text(visibleLabel)
        }
        return .link(
            children: [.text(visibleLabel)],
            destination: url.absoluteString
        )
    }

    private static func embedReference(
        rawTarget: String,
        classified: ClassifiedWikiTarget,
        visibleLabel: String,
        context: RewriteContext
    ) -> ResourceReference {
        // Classification, not workspace scope, decides embed eligibility so
        // image/PDF export without chat context still gets a static AV card.
        resourceReference(
            rawTarget: rawTarget,
            classified: classified,
            visibleLabel: visibleLabel,
            context: context,
            includeWorkspaceCandidateWithoutScope: true
        )
    }

    private static func resourceReference(
        rawTarget: String,
        classified: ClassifiedWikiTarget,
        visibleLabel: String,
        context: RewriteContext,
        includeWorkspaceCandidateWithoutScope: Bool
    ) -> ResourceReference {
        let workspaceID = context.workspaceID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasWorkspaceScope = workspaceID?.isEmpty == false
        let fileCandidatePath: String?
        switch classified.kind {
        case .hostFile:
            fileCandidatePath = classified.path
        case .workspaceFile:
            fileCandidatePath = (hasWorkspaceScope || includeWorkspaceCandidateWithoutScope)
                ? classified.path
                : nil
        }
        return ResourceReference(
            target: rawTarget,
            sourceServerID: context.serverID,
            workspaceID: hasWorkspaceScope ? workspaceID : nil,
            sourceSessionID: context.sessionID,
            fileCandidatePath: fileCandidatePath,
            kind: classified.kind,
            lineAnchor: classified.parsed.lineAnchor,
            headingAnchor: classified.parsed.headingAnchor,
            visibleLabel: visibleLabel
        )
    }

    private static func resourceReference(
        forWikiLinkContent rawContent: String,
        context: RewriteContext
    ) -> ResourceReference? {
        let normalizedContent = rawContent.replacingOccurrences(of: #"\|"#, with: "|")
        let pieces = normalizedContent.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        guard let rawTarget = pieces.first else { return nil }

        let target = String(rawTarget).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let classified = classifyWikiTarget(target, sourceDirectory: context.sourceDirectory) else {
            return nil
        }

        let rawLabel = pieces.count == 2 ? String(pieces[1]) : target
        let label = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let display = label.isEmpty ? target : label
        let workspaceID = context.workspaceID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasWorkspaceScope = workspaceID?.isEmpty == false
        let fileCandidatePath: String?
        switch classified.kind {
        case .hostFile:
            fileCandidatePath = classified.path
        case .workspaceFile:
            fileCandidatePath = hasWorkspaceScope ? classified.path : nil
        }
        return ResourceReference(
            target: target,
            sourceServerID: context.serverID,
            workspaceID: hasWorkspaceScope ? workspaceID : nil,
            sourceSessionID: context.sessionID,
            fileCandidatePath: fileCandidatePath,
            kind: classified.kind,
            lineAnchor: classified.parsed.lineAnchor,
            headingAnchor: classified.parsed.headingAnchor,
            visibleLabel: display
        )
    }

    private static let passThroughMarkdownLinkSchemes: Set<String> = [
        "http",
        "https",
        "mailto",
        "oppi",
        "oppi-session-file",
        ReaderHeadingAnchor.linkScheme,
        ResourceReferenceURL.scheme,
    ]

    /// GitHub-style file links share the wiki-link tap pipeline. Unknown and
    /// unsafe schemes fail closed by dropping the destination instead of
    /// leaving a tappable URL.
    private static func rewriteMarkdownLink(
        children: [MarkdownInline],
        destination: String?,
        context: RewriteContext
    ) -> [MarkdownInline] {
        let passthrough: [MarkdownInline] = [.link(children: children, destination: destination)]
        guard let rawDestination = destination?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawDestination.isEmpty else {
            return passthrough
        }

        if let scheme = rfc3986Scheme(of: rawDestination) {
            if passThroughMarkdownLinkSchemes.contains(scheme) || AgentInternalURL.schemes.contains(scheme) {
                return passthrough
            }
            if scheme == MarkdownStreamEmbed.scheme {
                return MarkdownStreamEmbed.name(fromTarget: rawDestination).map {
                    [.link(children: children, destination: MarkdownStreamEmbed.link($0))]
                } ?? children
            }
            if scheme != "file" {
                return children
            }
        } else if rawDestination.hasPrefix("#") {
            return context.linksHeadings ? ReaderHeadingAnchor.markdownLink(children, rawDestination) ?? passthrough : passthrough
        }

        guard let classified = classifyMarkdownLinkTarget(
            rawDestination,
            sourceDirectory: context.sourceDirectory
        ) else {
            guard rfc3986Scheme(of: rawDestination) == nil else { return children }
            // It leads out of the workspace, or is no path at all: the tap says which.
            guard let reference = linkReference(
                rawDestination, sourceDirectory: nil,
                serverID: context.serverID, workspaceID: context.workspaceID, sessionID: context.sessionID
            ), context.serverID != nil, let url = ResourceReferenceURL.make(reference) else { return passthrough }
            return [.link(children: children, destination: url.absoluteString)]
        }

        let workspaceID = context.workspaceID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasWorkspaceScope = workspaceID?.isEmpty == false
        let fileCandidatePath: String?
        switch classified.kind {
        case .hostFile:
            fileCandidatePath = classified.path
        case .workspaceFile:
            fileCandidatePath = hasWorkspaceScope ? classified.path : nil
        }

        let label = plainText(from: children).trimmingCharacters(in: .whitespacesAndNewlines)
        let display = label.isEmpty ? rawDestination : label
        guard let url = ResourceReferenceURL.make(ResourceReference(
            target: rawDestination,
            sourceServerID: context.serverID,
            workspaceID: hasWorkspaceScope ? workspaceID : nil,
            sourceSessionID: context.sessionID,
            fileCandidatePath: fileCandidatePath,
            kind: classified.kind,
            lineAnchor: classified.parsed.lineAnchor,
            headingAnchor: classified.parsed.headingAnchor,
            visibleLabel: display
        )) else {
            return children
        }

        return [.link(children: children, destination: url.absoluteString)]
    }

    /// Where a file path written in a document points, resolved like a Markdown
    /// file link: relative to the document's folder when known, else the
    /// workspace root; `/`, `~/`, and `file://` paths are host files. Nil for
    /// URLs and paths that escape the workspace. Chart `data.url`s read data
    /// through this.
    static func resolveFileReference(
        _ destination: String,
        sourceDirectory: String?
    ) -> (kind: ResourceReferenceKind, path: String)? {
        if let scheme = rfc3986Scheme(of: destination.trimmingCharacters(in: .whitespaces)), scheme != "file" {
            return nil
        }
        return classifyMarkdownLinkTarget(destination, sourceDirectory: sourceDirectory).map { ($0.kind, $0.path) }
    }

    /// What the Markdown link `[label](destination)` of a document in `sourceDirectory` names, with no path where it
    /// names none there. Nil for an anchor and for a URL.
    static func linkReference(
        _ destination: String,
        sourceDirectory: String?,
        serverID: String?,
        workspaceID: String?,
        sessionID: String?
    ) -> ResourceReference? {
        guard !destination.isEmpty, !destination.hasPrefix("#"), !isRFC3986NetworkPath(destination),
              rfc3986Scheme(of: destination) == nil else { return nil }
        let place = sourceDirectory.flatMap { classifyMarkdownLinkTarget(destination, sourceDirectory: $0) }
        return ResourceReference(
            target: destination,
            sourceServerID: serverID,
            workspaceID: workspaceID,
            sourceSessionID: sessionID,
            fileCandidatePath: place?.path,
            kind: place?.kind ?? .workspaceFile,
            lineAnchor: place?.parsed.lineAnchor,
            headingAnchor: place?.parsed.headingAnchor
        )
    }

    /// Markdown file links always join against the source directory when it is
    /// known.
    private static func classifyMarkdownLinkTarget(
        _ destination: String,
        sourceDirectory: String?
    ) -> ClassifiedWikiTarget? {
        let trimmedDestination = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isRFC3986NetworkPath(trimmedDestination) else { return nil }
        guard !contains("?", in: destination),
              let parsed = parseMarkdownLinkTarget(destination) else {
            return nil
        }
        return locatedTarget(
            parsed,
            path: parsed.path,
            sourceDirectory: sourceDirectory,
            joiningSourceDirectory: true
        )
    }

    /// Where one parsed target points, from a document in `sourceDirectory`: a host
    /// file when the joined path names one (`/`, `~/`, `file://`, a host folder), else
    /// a workspace path normalized inside the root. Every file a document links or
    /// shows — a chart's `data.url` included — is classified here, so a note and the
    /// tables, maps, pictures and players it embeds read from the same place.
    private static func locatedTarget(
        _ parsed: ParsedWikiTarget,
        path rawPath: String,
        sourceDirectory: String?,
        joiningSourceDirectory: Bool
    ) -> ClassifiedWikiTarget? {
        var path = slashSeparated(rawPath)
        let trimmedSource = sourceDirectory?.trimmingCharacters(in: .whitespacesAndNewlines)
        let namesAHostLocation = path.hasPrefix("/")
            || path.hasPrefix("~")
            || path.lowercased().hasPrefix("file:")
        if joiningSourceDirectory,
           !namesAHostLocation,
           let trimmedSource,
           !trimmedSource.isEmpty {
            // Join before host/workspace classification so /tmp/index.md
            // containing [[./topic]] stays a host file, not tmp/topic.md.
            path = trimmedSource + "/" + path
        }

        if let hostPath = resolvedHostPath(path) {
            return ClassifiedWikiTarget(parsed: parsed, kind: .hostFile, path: hostPath)
        }

        guard !path.hasPrefix("/"), !path.hasPrefix("~") else { return nil }
        guard !contains("?", in: path), !contains(":", in: path) else { return nil }

        guard let normalized = normalizeWorkspacePath(path) else { return nil }
        return ClassifiedWikiTarget(parsed: parsed, kind: .workspaceFile, path: normalized)
    }

    /// Whether a document's folder is a place on the server's host rather than inside
    /// a workspace. Such a note has no root to read a relative path from.
    private static func isHostDirectory(_ sourceDirectory: String?) -> Bool {
        guard let sourceDirectory else { return false }
        return resolvedHostPath(sourceDirectory) != nil
    }

    private static func parseMarkdownLinkTarget(_ rawTarget: String) -> ParsedWikiTarget? {
        let target = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return nil }

        guard let hash = target.firstIndex(of: "#") else {
            let (path, lines) = WrittenPath.splittingLine(target)
            return ParsedWikiTarget(path: decoded(path), lineAnchor: lines)
        }

        let path = decoded(String(target[..<hash]).trimmingCharacters(in: .whitespacesAndNewlines))
        guard !path.isEmpty else { return nil }

        let fragment = String(target[hash...])
        if let lineAnchor = SourceLineAnchor.parse(fragment) {
            return ParsedWikiTarget(path: path, lineAnchor: lineAnchor)
        }
        return ParsedWikiTarget(path: path, lineAnchor: nil, headingAnchor: ReaderHeadingAnchor(fragment: String(fragment.dropFirst())))
    }

    /// A link's path is written as a URL's: `my%20file.md` is `my file.md`. A `file:` address is decoded as one.
    private static func decoded(_ path: String) -> String {
        guard contains("%", in: path), !path.lowercased().hasPrefix("file:") else { return path }
        return path.removingPercentEncoding ?? path
    }

    /// RFC 3986 network-path reference. Not a POSIX file and must not become
    /// an owner-host read.
    private static func isRFC3986NetworkPath(_ destination: String) -> Bool {
        destination.hasPrefix("//")
    }

    private static func rfc3986Scheme(of destination: String) -> String? {
        guard let colon = destination.firstIndex(of: ":") else { return nil }
        let scheme = destination[..<colon]
        guard let first = scheme.first, first.isASCII, first.isLetter else { return nil }
        let isSchemeCharacter = { (character: Character) -> Bool in
            character.isASCII && (
                character.isLetter
                    || character.isNumber
                    || character == "+"
                    || character == "-"
                    || character == "."
            )
        }
        guard scheme.allSatisfy(isSchemeCharacter) else { return nil }
        // `notes.md:12` is a file and its line, `example.com:8080` is none.
        if ContentFormat(path: String(scheme)).kind != .plain, scheme.contains("."), WrittenPath.splittingLine(destination).path == scheme { return nil }
        return scheme.lowercased()
    }

    private static func parseWikiTarget(_ rawTarget: String) -> ParsedWikiTarget? {
        let target = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return nil }

        guard let hash = target.firstIndex(of: "#") else {
            return ParsedWikiTarget(path: target, lineAnchor: nil)
        }

        let path = String(target[..<hash]).trimmingCharacters(in: .whitespacesAndNewlines)
        let fragment = String(target[hash...])
        guard !path.isEmpty else { return nil }
        if let lineAnchor = SourceLineAnchor.parse(fragment) {
            return ParsedWikiTarget(path: path, lineAnchor: lineAnchor)
        }
        // `#L12` written wrong (`#L0`, `#L12-L11`, `#l12`) stays text rather than naming a heading.
        let afterHash = fragment.utf8.dropFirst()
        if let mark = afterHash.first, mark == UInt8(ascii: "L") || mark == UInt8(ascii: "l"),
           let digit = afterHash.dropFirst().first, (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(digit) {
            return nil
        }
        guard let heading = wikiHeadingAnchor(fragment) else { return nil }
        return ParsedWikiTarget(path: path, lineAnchor: nil, headingAnchor: heading)
    }

    /// A wiki link's `#Heading`, which names the heading by its text, as
    /// Obsidian writes it: matched by slug, so case and punctuation need not
    /// be exact. Nil for an empty one.
    private static func wikiHeadingAnchor(_ fragment: String) -> ReaderHeadingAnchor? {
        let text = fragment.dropFirst().trimmingCharacters(in: .whitespaces)
        let slug = ReaderOutline.slug(text)
        return slug.isEmpty ? nil : .slug(slug)
    }

    /// Whether `text` holds the ASCII character `ascii`, by bytes: Foundation's
    /// `contains` costs more than the rest of classifying a target, and every
    /// link in a document is classified.
    private static func contains(_ ascii: Unicode.Scalar, in text: String) -> Bool {
        text.utf8.contains(UInt8(ascii: ascii))
    }

    /// `path` with Windows separators as `/`.
    private static func slashSeparated(_ path: String) -> String {
        contains("\\", in: path) ? path.replacingOccurrences(of: "\\", with: "/") : path
    }

    /// The note's folder reading of a bare wiki path written in a workspace note:
    /// `data/x.csv` in `notes/sub/` is also `notes/sub/data/x.csv`. Nil when the path
    /// names its own place (`./`, `../`, `/`, `~`, `file:`), when the note has no
    /// workspace folder, or when joining it leaves the workspace.
    static func workspaceNoteFolderReading(_ path: String, sourceDirectory: String?) -> String? {
        guard let sourceDirectory, !isHostDirectory(sourceDirectory) else { return nil }
        let normalizedPath = slashSeparated(path)
        guard !normalizedPath.hasPrefix("./"),
              !normalizedPath.hasPrefix("../"),
              !normalizedPath.hasPrefix("/"),
              !normalizedPath.hasPrefix("~"),
              !normalizedPath.lowercased().hasPrefix("file:") else { return nil }
        let source = slashSeparated(sourceDirectory).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty,
              let joined = normalizeWorkspacePath(source + "/" + normalizedPath),
              joined != normalizeWorkspacePath(normalizedPath) else { return nil }
        return joined
    }

    private static func normalizeWorkspacePath(_ path: String) -> String? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        var output: [String] = []
        output.reserveCapacity(parts.count)

        for partSubsequence in parts {
            let part = String(partSubsequence).trimmingCharacters(in: .whitespacesAndNewlines)
            if part.isEmpty || part == "." {
                continue
            }
            if part == ".." {
                guard !output.isEmpty else { return nil }
                output.removeLast()
            } else {
                output.append(part)
            }
        }

        guard !output.isEmpty else { return nil }
        return output.joined(separator: "/")
    }
}
