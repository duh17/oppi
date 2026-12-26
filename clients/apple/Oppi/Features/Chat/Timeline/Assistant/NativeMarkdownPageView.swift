import UIKit

/// `![[page.html]]` in a document: the page running in place. Its name opens it in the reader, as a link to it does, where
/// Find, sharing and Allow Internet are.
@MainActor
final class NativeMarkdownPageView: LivePageView {
    /// `load` nil, or an export: its name alone.
    func apply(
        embed: MarkdownPageEmbed, load: LivePageProvider?, isStreaming: Bool, renderingMode: ContentRenderingMode,
        themeID: ThemeID, preferredDisplayWidth: CGFloat?
    ) {
        let subject = renderingMode == .export ? nil : load.map { EmbeddedPageSubject(embed: embed, load: $0) }
        let reference = embed.reference
        apply(
            subject, name: embed.displayLabel, open: { AppRootEnvironment.near($0)?.opener.follow(.resourceReference(reference)) },
            isWriting: isStreaming, themeID: themeID, preferredDisplayWidth: preferredDisplayWidth
        )
    }
}
