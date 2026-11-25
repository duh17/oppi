import Foundation
import Testing
import UIKit
@testable import Oppi

/// The reader's bar over what a file offers: the Reader Bar layout places the
/// buttons, and a turned-off one moves into the … menu, where it does what its
/// button did, above the document's own actions and Customize Bar….
@Suite("Reader bar")
@MainActor
struct ReaderBarTests {
    private func item(_ id: String, onTap: @escaping () -> Void = {}) -> UIBarButtonItem {
        let item = UIBarButtonItem(title: id, primaryAction: UIAction { _ in onTap() })
        item.accessibilityIdentifier = id
        return item
    }

    private func identifiers(_ items: [UIBarButtonItem]) -> [String?] { items.map(\.accessibilityIdentifier) }

    private func flattened(_ elements: [UIMenuElement]) -> [UIMenuElement] {
        elements.flatMap { ($0 as? UIMenu).map { flattened($0.children) } ?? [$0] }
    }

    @Test func aShortBarWhoseMenuWouldHoldOnlyEditDrawsEditItself() throws {
        let bar = ReaderBar(defaults: try makeSettingsDefaults())
        bar.update(
            offers: [.share: [item("share")], .copy: [item("copy")], .edit: [item("edit")], .find: [item("find")]],
            documentActions: []
        )
        // `rightBarButtonItems` order: the trailing-most first, so Edit, which
        // leads the bar, comes last, and the bar's own Edit sits where the …
        // would have been, at the trailing edge.
        #expect(identifiers(bar.trailingItems) == ["fileViewer.menu.customize", "share", "copy", "find", "edit"])
        #expect(bar.overflow == nil, "a menu holding only Edit would be a pill as wide as the bar")
        #expect(bar.overflowElements().isEmpty, "and the entry is not offered twice")
    }

    @Test func aTurnedOffButtonGivesTheMenuRowsSoEditIsARowUnderThem() throws {
        let defaults = try makeSettingsDefaults()
        AppPreferences.ReaderBar.preference.save(
            ReaderBarLayout.defaultValue.setting(.copy, shown: false),
            in: defaults
        )
        let bar = ReaderBar(defaults: defaults)
        bar.update(offers: [.share: [item("share")], .copy: [item("copy")], .edit: [item("edit")]], documentActions: [])
        #expect(identifiers(bar.trailingItems) == ["share", "edit"])
        #expect(bar.overflow != nil, "the … holds the turned-off Copy")
        let menu = flattened(bar.overflowElements())
        #expect(menu.map { ($0 as? UIAction)?.accessibilityIdentifier } == [
            "fileViewer.menu.copy", "fileViewer.menu.customize",
        ])
    }

    @Test func aFullBarKeepsTheMenuForTheButtonsItCrowdsOut() throws {
        let bar = ReaderBar(defaults: try makeSettingsDefaults())
        bar.update(
            offers: [
                .edit: [item("edit")], .find: [item("find")], .outline: [item("outline")],
                .copy: [item("copy")], .share: [item("share")], .viewingOptions: [item("viewingOptions")],
            ],
            documentActions: []
        )
        #expect(bar.overflow != nil, "five buttons and more crowd out on a narrow bar, and the … is where they go")
        #expect(!identifiers(bar.trailingItems).contains("fileViewer.menu.customize"), "the bar keeps the …'s slot")
        let menu = flattened(bar.overflowElements())
        #expect(menu.map { ($0 as? UIAction)?.accessibilityIdentifier } == ["fileViewer.menu.customize"])
    }

    @Test func aTurnedOffButtonRunsFromTheMenuAboveTheDocumentsActionsAndCustomize() throws {        let defaults = try makeSettingsDefaults()
        AppPreferences.ReaderBar.preference.save(
            ReaderBarLayout.defaultValue.setting(.copy, shown: false).setting(.outline, shown: false),
            in: defaults
        )
        let bar = ReaderBar(defaults: defaults)
        var copied = 0
        let editWithSession = UIAction(title: "Edit with Session") { _ in }
        bar.update(
            offers: [.edit: [item("edit")], .copy: [item("copy") { copied += 1 }], .share: [item("share")]],
            documentActions: [editWithSession]
        )
        #expect(identifiers(bar.trailingItems) == ["share", "edit"])

        // Outline is off too, but this file offers none, so the menu has no Outline.
        let menu = flattened(bar.overflowElements())
        #expect(menu.map { ($0 as? UIAction)?.accessibilityIdentifier ?? ($0 as? UIAction)?.title } == [
            "fileViewer.menu.copy", "Edit with Session", "fileViewer.menu.customize",
        ])
        let copy = try #require(menu.first as? UIAction)
        copy.performWithSender(nil, target: nil)
        #expect(copied == 1, "the menu item does what the turned-off button did")
    }
}

/// Which actions a reader can offer, one table over the content
/// (`ReaderBarAction.available`): plain text and command output have no Outline
/// and no Source or Preview, a Markdown file keeps both, and the Customize
/// sheet lists only what the bar that opened it can offer.
@Suite("Reader bar availability")
@MainActor
struct ReaderBarAvailabilityTests {
    private func available(
        _ content: FullScreenCodeContent,
        hasOutline: Bool = false,
        supportsFind: Bool = false
    ) -> Set<ReaderBarAction> {
        ReaderBarAction.available(in: content, hasOutline: hasOutline, supportsFind: supportsFind)
    }

    /// The four lines of a command's output: Copy, Share, and Viewing Options.
    @Test func plainTextOffersNoOutlineAndNoSource() {
        #expect(available(.plainText(content: "hd60__metal-1 rc=0\n", filePath: nil)) == [.copy, .share, .viewingOptions])
    }

    /// A Markdown file: its headings give it an Outline, Find searches it, and
    /// Source shows the text it was written in.
    @Test func aMarkdownFileKeepsOutlineFindAndSource() {
        let file = FullScreenCodeContent.markdown(content: "# Plan\n", filePath: "plan.md")
        #expect(available(file, hasOutline: true, supportsFind: true) == [
            .find, .outline, .copy, .share, .sourceToggle, .viewingOptions,
        ])
        // The same file with no headings, as a tool's Markdown output has (its
        // body is the text alone): Source stays, Outline and Find go.
        #expect(available(file) == [.copy, .share, .sourceToggle, .viewingOptions])
    }

    @Test func codeHasNoSourceToggleUntilItIsTooLargeToHighlight() {
        #expect(available(.code(content: "let x = 1\n", language: "swift", filePath: "a.swift", startLine: 1)) == [
            .copy, .share, .viewingOptions,
        ])
        // Past `highlightedCodeByteLimit` the reader opens on the plain text and
        // offers to highlight it anyway.
        let huge = String(repeating: "let x = 1\n", count: FullScreenCodeContent.highlightedCodeByteLimit / 10 + 1)
        #expect(available(.code(content: huge, language: "swift", filePath: "a.swift", startLine: 1)) == [
            .copy, .share, .sourceToggle, .viewingOptions,
        ])
    }

    /// A patch has no rendered side to switch to; a diff of an HTML file does.
    @Test func onlyAnHTMLDiffOffersASourceToggle() throws {
        let lines = [DiffLine(kind: .added, text: "<h1>Page</h1>")]
        let patch = ToolDiffDocument(lines: lines, filePath: "main.swift", copyText: "@@")
        #expect(available(.diff(patch)) == [.copy, .share, .viewingOptions])
        let html = ToolDiffDocument(lines: lines, filePath: "page.html", copyText: "@@")
        #expect(available(.diff(html)) == [.copy, .share, .sourceToggle, .viewingOptions])
    }

    /// Showing Source changes what the bar offers to what that view can do, and
    /// keeps the toggle that goes back. A diagram's Source is code, so it gains
    /// Viewing Options there; the diagram itself has none.
    @Test func theSourceViewKeepsItsWayBack() {
        let file = FullScreenCodeContent.markdown(content: "# Plan\n", filePath: "plan.md")
        let source = file.bodyContent(showingSource: true, completeRaw: nil)
        #expect(ReaderBarAction.available(showing: source, of: file, hasOutline: false, supportsFind: false) == [
            .copy, .share, .sourceToggle, .viewingOptions,
        ])

        let diagram = FullScreenCodeContent.mermaid(content: "graph TD", filePath: "figure.mmd")
        #expect(ReaderBarAction.available(showing: diagram, of: diagram, hasOutline: false, supportsFind: false) == [
            .copy, .share, .sourceToggle,
        ], "a rendered diagram has no Viewing Options")
        let asCode = diagram.bodyContent(showingSource: true, completeRaw: nil)
        #expect(ReaderBarAction.available(showing: asCode, of: diagram, hasOutline: false, supportsFind: false) == [
            .copy, .share, .sourceToggle, .viewingOptions,
        ], "its Source is code, which does")
    }

    /// Command output keeps Find, which searches the whole terminal read.
    @Test func commandOutputKeepsFind() {
        #expect(available(.terminal(content: "$ make\n", command: "make", trace: nil, sidecarSource: nil)) == [
            .find, .copy, .share, .viewingOptions,
        ])
    }

    /// A map and a rendered diagram ignore reader preferences, so they have no
    /// Viewing Options; both still show their Source.
    @Test func aMapAndADiagramHaveNoViewingOptions() {
        #expect(available(.document(.geoJSON(text: "{}", filePath: "map.geojson"))) == [.copy, .share, .sourceToggle])
        #expect(available(.document(.delimitedTable(text: "a,b", filePath: "t.csv"))) == [
            .copy, .share, .sourceToggle, .viewingOptions,
        ])
        #expect(available(.mermaid(content: "graph TD", filePath: nil)) == [.copy, .share, .sourceToggle])
    }

    /// A book's Share is its archive, which only the viewer that read it holds.
    @Test func aBookOffersCopyAndViewingOptionsOnly() {
        #expect(available(.thinking(content: "Hmm", trace: nil)) == [.copy, .share, .viewingOptions])
        #expect(available(.plainText(content: "ready\n", filePath: "build.log")) == [.copy, .share, .viewingOptions])
    }

    /// The table is the bar's answer, so it has to agree with the reader's own
    /// per-kind answers (`sourceToggleTitle`, `readerFamily`,
    /// `shareableContent`): one of them changing alone would hide a button that
    /// works or show one that does nothing.
    @Test func theTableAgreesWithTheReadersAnswers() throws {
        let diffs = [
            ToolDiffDocument(lines: [], filePath: "main.swift", copyText: "@@"),
            ToolDiffDocument(lines: [], filePath: "page.html", copyText: "@@"),
        ]
        var samples: [FullScreenCodeContent] = [
            .plainText(content: "ready\n", filePath: nil),
            .code(content: "let x = 1\n", language: "swift", filePath: "a.swift", startLine: 1),
            .markdown(content: "# Plan\n", filePath: "plan.md"),
            .html(content: "<p>Hi</p>", filePath: "page.html"),
            .latex(content: "\\section{A}", filePath: "paper.tex"),
            .orgMode(content: "* Plan\n", filePath: "plan.org"),
            .mermaid(content: "graph TD", filePath: nil),
            .graphviz(content: "digraph {}", filePath: nil),
            .terminal(content: "$ make\n", command: "make", trace: nil, sidecarSource: nil),
            .thinking(content: "Hmm", trace: nil),
            .document(.delimitedTable(text: "a,b", filePath: "t.csv")),
            .document(.geoJSON(text: "{}", filePath: "map.geojson")),
        ]
        samples += diffs.map { .diff($0) }
        for content in samples {
            let actions = available(content, hasOutline: true, supportsFind: true)
            let kind = content.kindName
            #expect(
                actions.contains(.sourceToggle) == (content.sourceToggleTitle(showingSource: false) != nil),
                "\(kind): Source or Preview"
            )
            #expect(
                actions.contains(.viewingOptions) == (content.readerFamily != nil),
                "\(kind): Viewing Options"
            )
            #expect(
                actions.contains(.share) == (content.shareableContent(showingSource: false, completeRaw: nil) != nil),
                "\(kind): Share"
            )
            #expect(actions.contains(.copy), "\(kind): Copy")
        }
    }

    /// The sheet a bar opens lists what that bar can offer, turned on or off,
    /// and leaves out the rest. The saved layout keeps every row's place and
    /// switch either way.
    @Test func customizeListsWhatTheBarOffersAndKeepsTheRestOfTheLayout() throws {
        let defaults = try makeSettingsDefaults()
        let bar = ReaderBar(defaults: defaults)
        bar.update(
            offers: [.copy: [button("copy")], .share: [button("share")], .viewingOptions: [button("options")]],
            documentActions: []
        )
        #expect(bar.listed == [.copy, .share, .viewingOptions])
        let surface = BarSurface<ReaderBarAction>.readerBar(defaults: defaults, listed: bar.listed)
        #expect(surface.title == "Edit", "the sheet is titled with the item that opened it")
        #expect(!surface.isListed(.outline), "plain text has no Outline to turn on")
        #expect(!surface.isListed(.sourceToggle), "nor a Source or Preview")
        #expect(!surface.isListed(.find), "nor Find")
        #expect(surface.isListed(.copy))

        // Outline is not listed here and stays exactly as the person left it.
        AppPreferences.ReaderBar.preference.save(
            AppPreferences.ReaderBar.layout(in: defaults).setting(.outline, shown: false),
            in: defaults
        )
        surface.save(surface.layout().setting(.copy, shown: false))
        let saved = AppPreferences.ReaderBar.layout(in: defaults)
        #expect(!saved.isShown(.copy), "the switch wrote its own row")
        #expect(!saved.isShown(.outline), "a row this bar never listed keeps its stored switch")
        #expect(saved.order == ReaderBarAction.allCases, "and its place")
    }

    private func button(_ id: String) -> UIBarButtonItem {
        let item = UIBarButtonItem(title: id, primaryAction: UIAction { _ in })
        item.accessibilityIdentifier = id
        return item
    }
}
