import UIKit

/// A plugin page's `markdown` row: the chat's own Markdown renderer (`AssistantMarkdownContentView`)
/// drawn bare on the page, so its charts, tables and layout rows are the blocks a note shows, and
/// they link with each other by column name. Relative data and embeds read host files in the
/// row's `folder`, through the server's host-file route.
///
/// The page rewrites the row in place: a changed document applies over the drawn one (a chart
/// whose spec changed keeps its picture until the new one is ready), and a new `rev` asks the
/// row's charts and tables for their files again, each redrawing only when its file changed.
///
/// The row may be a live document: front matter `controls` draw as a bar above it
/// (`LiveDocumentControlBar`), and its `datasource:` blocks read the page's server with the bar's
/// values. The cell is the document's host (`LiveDocumentModel`): a row the server marks
/// `loadsLiveData` reads as it opens, any other waits for "Load live data". The controls start
/// at their defaults each time the page opens.
@MainActor
final class PluginScreenMarkdownCell: UICollectionViewListCell, LiveDocumentHost {
    private let controlBar = LiveDocumentControlBar()
    private let markdownView = AssistantMarkdownContentView()
    /// The folder and `rev` last drawn: a new `rev` in the same folder reads the files again.
    private var drawn: (folder: String?, rev: String?)?
    /// The row's live data, kept while its Markdown stays the same text.
    private var live: (markdown: String, model: LiveDocumentModel)?
    /// Draws the row again after its live data changed.
    private var redraw: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        markdownView.backgroundColor = .clear
        controlBar.isHidden = true
        let stack = UIStackView(arrangedSubviews: [controlBar, markdownView])
        stack.axis = .vertical
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        // The document stands on the page like a note, not inside a row's card; the handler keeps
        // the list kit from painting one.
        configurationUpdateHandler = { cell, _ in cell.backgroundConfiguration = .clear() }
        NSLayoutConstraint.activate([
            // Below the section's rounded corner, which clips a first heading's opening glyph.
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Draws `row`'s document, reading its files through `access`. `identifier` names the
    /// document view, which holds the row's charts and tables.
    func configure(_ row: PluginScreenRow, identifier: String, access: MarkdownResourceAccess, themeID: ThemeID) {
        markdownView.accessibilityIdentifier = identifier
        if contentView.bounds.width > 0 { markdownView.hostLayoutWidth = contentView.bounds.width }
        let markdown = row.markdown ?? ""
        let sourceFilePath = row.folder.map { ($0 as NSString).appendingPathComponent("page.md") }
        if live?.markdown != markdown {
            let model = LiveDocumentModel(
                frontMatter: LiveDocumentFrontMatter(markdown),
                refreshes: true,
                loadsOnOpen: row.loadsLiveData == true,
                key: LiveDocumentModel.key(identity: access.identity, sourceFilePath: identifier, document: markdown)
            )
            model.onChange = { [weak self] in self?.redraw?() }
            model.onChoicesChange = { [weak self] in self?.redraw?() }
            live = (markdown, model)
        }
        guard let model = live?.model else { return }
        let draw = { [weak self] in
            guard let self else { return }
            let reading = access.reading(model.reads)
            self.controlBar.isHidden = !LiveDocumentControlBar.isNeeded(for: model)
            if !self.controlBar.isHidden { self.controlBar.apply(model: model, palette: themeID.palette) }
            self.markdownView.apply(configuration: .make(
                content: model.frontMatter?.body ?? markdown,
                isStreaming: false,
                themeID: themeID,
                resourceAccess: reading,
                // A document in the folder: `./x.csv` and `![[x.csv]]` read beside it.
                sourceFilePath: sourceFilePath,
                renderingMode: .staticReader,
                holdsDrawnCharts: true
            ))
            model.loadChoices(access: reading)
        }
        redraw = { [weak self] in
            draw()
            self?.invalidateIntrinsicContentSize()
        }
        draw()
        let previous = drawn
        drawn = (row.folder, row.rev)
        if let previous, previous.folder == row.folder, previous.rev != row.rev {
            markdownView.revalidateFiles()
        }
    }

    /// "Load live data" in one of the row's blocks.
    func loadLiveData() {
        live?.model.loadLiveData()
    }

    /// The page was pulled: the row's sources and files are asked again.
    func revalidateFiles() {
        markdownView.revalidateFiles()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        drawn = nil
        live = nil
        redraw = nil
        controlBar.isHidden = true
        markdownView.clearContent()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if contentView.bounds.width > 0 { markdownView.hostLayoutWidth = contentView.bounds.width }
    }

    /// Measured at the width the row will have: the document's height follows its width.
    override func systemLayoutSizeFitting(
        _ targetSize: CGSize,
        withHorizontalFittingPriority horizontalFittingPriority: UILayoutPriority,
        verticalFittingPriority: UILayoutPriority
    ) -> CGSize {
        // The document spans the content view, which spans the cell (it has no accessories).
        markdownView.measure(atWidth: targetSize.width) {
            super.systemLayoutSizeFitting(
                targetSize,
                withHorizontalFittingPriority: horizontalFittingPriority,
                verticalFittingPriority: verticalFittingPriority
            )
        }
    }
}
