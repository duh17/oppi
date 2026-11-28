import UIKit

/// A plugin page's `markdown` row: the chat's own Markdown renderer (`AssistantMarkdownContentView`)
/// drawn bare on the page, so its charts, tables and layout rows are the blocks a note shows, and
/// they link with each other by column name. Relative data and embeds read host files in the
/// row's `folder`, through the server's host-file route.
///
/// The page rewrites the row in place: a changed document applies over the drawn one (a chart
/// whose spec changed keeps its picture until the new one is ready), and a new `rev` asks the
/// row's charts and tables for their files again, each redrawing only when its file changed.
@MainActor
final class PluginScreenMarkdownCell: UICollectionViewListCell {
    private let markdownView = AssistantMarkdownContentView()
    /// The folder and `rev` last drawn: a new `rev` in the same folder reads the files again.
    private var drawn: (folder: String?, rev: String?)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        markdownView.translatesAutoresizingMaskIntoConstraints = false
        markdownView.backgroundColor = .clear
        contentView.addSubview(markdownView)
        // The document stands on the page like a note, not inside a row's card; the handler keeps
        // the list kit from painting one.
        configurationUpdateHandler = { cell, _ in cell.backgroundConfiguration = .clear() }
        NSLayoutConstraint.activate([
            // Below the section's rounded corner, which clips a first heading's opening glyph.
            markdownView.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 12),
            markdownView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            markdownView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            markdownView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Draws `row`'s document, reading its files through `access`. `identifier` names the
    /// document view, which holds the row's charts and tables.
    func configure(_ row: PluginScreenRow, identifier: String, access: MarkdownResourceAccess, themeID: ThemeID) {
        markdownView.accessibilityIdentifier = identifier
        if contentView.bounds.width > 0 { markdownView.hostLayoutWidth = contentView.bounds.width }
        markdownView.apply(configuration: .make(
            content: row.markdown ?? "",
            isStreaming: false,
            themeID: themeID,
            resourceAccess: access,
            // A document in the folder: `./x.csv` and `![[x.csv]]` read beside it.
            sourceFilePath: row.folder.map { ($0 as NSString).appendingPathComponent("page.md") },
            renderingMode: .staticReader,
            holdsDrawnCharts: true
        ))
        let previous = drawn
        drawn = (row.folder, row.rev)
        if let previous, previous.folder == row.folder, previous.rev != row.rev {
            markdownView.revalidateFiles()
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        drawn = nil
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
