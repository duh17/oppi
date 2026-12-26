import UIKit

/// Gives the paths in a message's code spans their looks (`PathLook`) as it is laid out, and asks for those nobody
/// answered yet. The segments themselves are built and cached as plain code, so that no answer ends a cache.
@MainActor
struct PathLooks {
    private let text: String
    /// What the icons of the first layout are kept by: a chat's row and the reader of the same text are laid out apart.
    private let page: String
    private let names: NamedPaths
    /// An export's picture, which nobody taps: nothing is asked.
    private let isStill: Bool

    init(in text: String, isReader: Bool = false, isStill: Bool = false, names: NamedPaths? = nil) {
        self.text = text
        page = isReader ? Self.readerPage(text) : text
        self.isStill = isStill
        self.names = names ?? .shared
    }

    private static func readerPage(_ text: String) -> String { "\0" + text }

    /// A reader of `text` is opened, which lays it out anew.
    static func readerOpens(_ text: String, names: NamedPaths? = nil) {
        (names ?? .shared).forgetLayout(of: readerPage(text))
    }

    private final class Pass {
        let folders: NearFolders
        var looks: [(reference: ResourceReference, look: PathLook)] = []
        init(_ text: String) { folders = NearFolders(in: text) }
    }

    func applied(to segments: [FlatSegment]) -> [FlatSegment] {
        applied(to: segments, each: applied)
    }

    func applied(to pieces: [FlatSegment.MarkdownInlineRenderPiece]) -> [FlatSegment.MarkdownInlineRenderPiece] {
        applied(to: pieces) { piece, pass in
            switch piece {
            case .attributed(let text):
                return .attributed(drawn(NSMutableAttributedString(attributedString: text), pass))
            case .table(let headers, let rows, let alignments):
                return .table(headers: headers.map { cell($0, pass) }, rows: rows.map { $0.map { cell($0, pass) } }, alignments: alignments)
            }
        }
    }

    private func applied<Part>(to parts: [Part], each: (Part, Pass) -> Part) -> [Part] {
        guard text.utf8.contains(UInt8(ascii: "`")) else { return parts }
        let pass = Pass(text)
        let applied = parts.map { each($0, pass) }
        if !isStill, !pass.looks.isEmpty {
            names.laidOut(page, as: pass.looks)
            names.ask(pass.looks.map(\.reference))
        }
        return applied
    }

    private func applied(to segment: FlatSegment, _ pass: Pass) -> FlatSegment {
        switch segment {
        case .text(let text):
            guard text.runs.contains(where: { ($0.uiKit.attachment as? FileIconAttachment)?.path != nil }) else { return segment }
            return .text(AttributedString(drawn(NSMutableAttributedString(text), pass)))
        case .table(let headers, let rows, let alignments):
            return .table(headers: headers.map { cell($0, pass) }, rows: rows.map { $0.map { cell($0, pass) } }, alignments: alignments)
        case .layout(let layout):
            return .layout(FlatSegment.Layout(columns: layout.columns, cells: layout.cells.map {
                FlatSegment.Layout.Cell(segments: $0.segments.map { applied(to: $0, pass) }, sourceLineRanges: $0.sourceLineRanges)
            }))
        default:
            return segment
        }
    }

    private func drawn(_ text: NSMutableAttributedString, _ pass: Pass) -> NSAttributedString {
        text.setPathLooks { look($0, code: $1, pass) }
        return text
    }

    /// A table measures its columns from its cells, so each path's look goes in its link.
    private func cell(_ inlines: [MarkdownInline], _ pass: Pass) -> [MarkdownInline] {
        inlines.map { inline in
            switch inline {
            case .link(let children, let destination?):
                guard case .code(let code)? = children.first, let url = URL(string: destination),
                      let reference = ResourceReferenceURL.parse(url), reference.isWrittenPath else { return inline }
                let (look, asked) = look(reference, code: code, pass)
                return .link(children: children, destination: ResourceReferenceURL.destination(asked, look: look))
            case .emphasis(let children): return .emphasis(cell(children, pass))
            case .strong(let children): return .strong(cell(children, pass))
            case .strikethrough(let children): return .strikethrough(cell(children, pass))
            case .styled(let style, let children): return .styled(style, cell(children, pass))
            default: return inline
            }
        }
    }

    private func look(_ written: ResourceReference, code: String, _ pass: Pass) -> (PathLook, ResourceReference) {
        let reference = written.near(pass.folders.folders(near: code))
        let look = isStill ? names.look(reference) : names.look(reference, on: page)
        pass.looks.append((reference, look))
        return (look, reference)
    }
}

/// A path in a code span within a drawn text: its icon's attachment, a gap, and the words. The same characters stand in
/// every look; without an icon the first two take no room.
struct PathRun: @unchecked Sendable {
    /// Its link (`ResourceReferenceURL`), whether it is one now or not.
    let link: URL
    let look: PathLook
    /// How long the words are, in UTF-16.
    let length: Int
    /// The line's font, for an icon and the gap after it.
    let gapFont: UIFont
    let linkColor: UIColor
    let codeColor: UIColor

    static let noRoom: CGFloat = 0.01

    var font: UIFont { look.hasIcon ? gapFont : gapFont.withSize(Self.noRoom) }

    func drawn(as look: PathLook, link: URL) -> Self {
        Self(link: link, look: look, length: length, gapFont: gapFont, linkColor: linkColor, codeColor: codeColor)
    }

    func scaled(by scale: CGFloat) -> Self {
        Self(
            link: link, look: look, length: length, gapFont: gapFont.withSize(gapFont.pointSize * scale),
            linkColor: linkColor, codeColor: codeColor
        )
    }
}

extension NSAttributedString {
    /// Each path run, by the index of its icon.
    fileprivate func pathRuns() -> [(index: Int, icon: FileIconAttachment, run: PathRun)] {
        var found: [(Int, FileIconAttachment, PathRun)] = []
        enumerateAttribute(.attachment, in: NSRange(location: 0, length: length)) { value, range, _ in
            if let icon = value as? FileIconAttachment, let run = icon.path { found.append((range.location, icon, run)) }
        }
        return found
    }

    /// The paths drawn as code that `look` has found since.
    fileprivate func pathsToLink(
        by look: (ResourceReference) -> PathLook
    ) -> [(index: Int, icon: FileIconAttachment, run: PathRun)] {
        pathRuns().filter { $0.run.look == .plain && ResourceReferenceURL.parse($0.run.link).map(look)?.opens == true }
    }

    func hasPathsToLink(by look: (ResourceReference) -> PathLook) -> Bool {
        !pathsToLink(by: look).isEmpty
    }

    /// The same text with those links, itself where there are none.
    func linkingPaths(by look: (ResourceReference) -> PathLook) -> NSAttributedString {
        guard hasPathsToLink(by: look) else { return self }
        let text = NSMutableAttributedString(attributedString: self)
        text.linkPaths(by: look)
        return text
    }
}

extension NSMutableAttributedString {
    /// Makes links of the paths found since they were drawn: a colour and a link, no character and no width.
    func linkPaths(by look: (ResourceReference) -> PathLook) {
        for (index, icon, run) in pathsToLink(by: look) { set(icon, run.drawn(as: .link, link: run.link), at: index) }
    }

    /// Gives each path the look and the reference `look` says for it and its words.
    fileprivate func setPathLooks(_ look: (ResourceReference, String) -> (PathLook, ResourceReference)) {
        for (index, icon, run) in pathRuns() {
            guard let written = ResourceReferenceURL.parse(run.link) else { continue }
            let (now, reference) = look(written, (string as NSString).substring(with: NSRange(location: index + 2, length: run.length)))
            set(icon, run.drawn(as: now, link: ResourceReferenceURL.make(reference) ?? run.link), at: index)
        }
    }

    private func set(_ icon: FileIconAttachment, _ run: PathRun, at index: Int) {
        addAttribute(.attachment, value: icon.showing(run), range: NSRange(location: index, length: 1))
        addAttribute(.font, value: run.font, range: NSRange(location: index, length: 2))
        let words = NSRange(location: index + 2, length: run.length)
        addAttribute(.foregroundColor, value: run.look.opens ? run.linkColor : run.codeColor, range: words)
        if run.look.opens { addAttribute(.link, value: run.link, range: words) } else { removeAttribute(.link, range: words) }
    }
}

extension ResourceReference {
    /// This path as one named near `folders`; one written in full names one place only.
    func near(_ folders: [String]) -> Self {
        Self(
            target: target, sourceServerID: sourceServerID, workspaceID: workspaceID, sourceSessionID: sourceSessionID,
            fileCandidatePath: fileCandidatePath, kind: kind, lineAnchor: lineAnchor, headingAnchor: headingAnchor,
            visibleLabel: visibleLabel, isWrittenPath: isWrittenPath, nearFolders: kind == .workspaceFile ? folders : []
        )
    }
}
