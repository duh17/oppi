import UIKit

/// A panel as a tab of the chat's bars: its key, its name and its picture.
extension ChatPanel {
    /// The stable key a tab is known by across bar passes and redraws.
    var tabKey: String {
        switch self {
        case .files: return "files"
        case .git: return "git"
        case .outline: return "outline"
        case .context: return "context"
        case .share: return "share"
        case .panel(let id, _): return "panel.\(id)"
        case .thing(let id): return "thing.\(id)"
        case .reader(let target):
            return "file.\(Self.stableHash(of: target.id.uuidString))"
        case .timeline(let target):
            return "file.\(Self.stableHash(of: target.id.uuidString))"
        case .linkedFile, .read:
            return "file.\(Self.stableHash(of: String(reflecting: self)))"
        }
    }

    /// FNV-1a 64-bit hash, stable across launches (Swift's `hashValue` is not).
    private static func stableHash(of value: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(hash, radix: 16)
    }

    /// Whether the tab takes its name from the title of the panel screen shown beside the chat.
    var readsTitleFromScreen: Bool {
        switch self {
        case .reader, .read, .panel: return true
        case .files, .git, .outline, .context, .share, .timeline, .linkedFile, .thing: return false
        }
    }

    /// What the tab and its menu row say.
    @MainActor
    func tabTitle(in chat: ChatViewController) -> String {
        switch self {
        case .files: return String(localized: "Files")
        case .git: return String(localized: "Changes")
        case .outline: return String(localized: "Outline")
        case .context: return String(localized: "Session Info")
        case .share: return String(localized: "Share")
        case .panel(let id, _):
            if let pill = chat.chatViews.pills.first(where: { $0.id == id }) {
                return pill.title
            }
            if let listing = chat.chatViewListing(id) {
                return listing.title
            }
            return chat.model.tabTitles[self] ?? String(localized: "Panel")
        case .thing(let id):
            if let thing = chat.madeThings.things.first(where: { $0.target?.id == id }) {
                return thing.title
            }
            return ServerPlaceWords.thing
        case .reader:
            return chat.model.tabTitles[self] ?? String(localized: "File")
        case .read(let url):
            // What its page says too until it has read it.
            return chat.model.tabTitles[self] ?? url
        case .linkedFile(let target):
            return target.fileName
        case .timeline(let target):
            switch target.destination {
            case .workspaceFile(let pill):
                return pill.path.lastPathComponentForDisplay
            case .commitDetail(let sha):
                let short = String(sha.prefix(7))
                return short.isEmpty ? String(localized: "Commit") : short
            }
        }
    }

    /// The tab's picture: the built-in action's image, a view's or thing's symbol, a reader's row's, else a document.
    @MainActor
    func tabImage(in chat: ChatViewController) -> UIImage? {
        switch self {
        case .files, .git, .outline, .context: return builtInTabImage(traits: chat.traitCollection)
        case .panel(let id, _):
            let symbol = chat.chatViews.pills.first(where: { $0.id == id })?.symbol
                ?? chat.chatViewListing(id)?.icon
            return Self.symbolImage(symbol)
        case .thing(let id):
            let symbol = chat.madeThings.things.first(where: { $0.target?.id == id })?.symbol
            return Self.symbolImage(symbol)
        case .reader(let target):
            return chat.root?.chatReaderPayloadStore.payload(for: target.id)?.tabImage ?? .icon(.fileDocument)
        case .read:
            return .chatIcon(.toolShell)
        case .share, .timeline, .linkedFile:
            return UIImage.icon(.fileDocument)
        }
    }

    /// The app's own views' pictures, no larger than a bar's text grows.
    @MainActor func builtInTabImage(traits: UITraitCollection) -> UIImage? {
        // By points: a configuration made of the font grows with the app's text again.
        let size = UIImage.SymbolConfiguration(pointSize: UIFont.barScaled(.body, .regular, traits: traits).pointSize)
        switch self {
        case .files: return ChatTopBarAction.files.image(textStyle: nil)?.applyingSymbolConfiguration(size)
        case .git: return GitLogoImage.image(configuration: size)
        case .outline: return ChatTopBarAction.outline.image(textStyle: nil)?.applyingSymbolConfiguration(size)
        case .context: return ChatTopBarAction.context.image(textStyle: nil)?.applyingSymbolConfiguration(size)
        default: return nil
        }
    }

    /// A server symbol through the icon registry, with the plugin's puzzle piece when this iOS has no such symbol.
    static func symbolImage(_ name: String?) -> UIImage {
        if let name, !name.isEmpty, let image = UIImage.icon(.symbol(name)) {
            return image
        }
        return UIImage.icon(.entityPlugin)
    }
}

private extension WorkspaceLinkedFileNavTarget {
    /// The file's own name, for its tab.
    var fileName: String {
        switch kind {
        case .workspaceFile(_, let fileName), .sessionFile(_, let fileName, _), .hostFile(_, let fileName):
            return fileName
        }
    }
}
