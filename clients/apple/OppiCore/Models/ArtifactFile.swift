import Foundation

/// A file of the session as a card shows it: what an option stands for, or what was picked.
struct ArtifactFile: Codable, Equatable, Sendable {
    /// How the app draws it. A kind it does not know is a file that opens.
    enum Kind: String, Codable, Sendable {
        case picture, drawing, clip, sound, page, document, diff, file

        init(from decoder: Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .file
        }
    }

    let kind: Kind
    let name: String
    /// Bytes.
    let size: Int
    /// What a file read of the session's workspace takes, as a relative Markdown link does.
    let path: String

    /// Whether the card draws it as an image: a picture, or a clip's still.
    var isImage: Bool { kind == .picture || kind == .clip }
    /// A path of the whole computer, not of the session's workspace.
    var isHostFile: Bool { path.hasPrefix("/") || path.hasPrefix("~") }
}

extension ArtifactFile {
    /// "Document · spring-plan.md · 14 KB"
    var about: String {
        [kindTitle, name, bytes].compactMap(\.self).joined(separator: " \u{00B7} ")
    }

    /// "Document · 14 KB"
    var typeAndSize: String { [kindTitle, bytes].compactMap(\.self).joined(separator: " \u{00B7} ") }

    private var bytes: String { ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file) }

    private var kindTitle: String? {
        switch kind {
        case .picture: "Picture"
        case .drawing: "Drawing"
        case .clip: "Clip"
        case .sound: "Sound"
        case .page: "Web page"
        case .document: "Document"
        case .diff: "Changes"
        case .file: nil
        }
    }

    var symbol: String {
        switch kind {
        case .picture, .drawing: "photo"
        case .clip: "play.rectangle"
        case .sound: "waveform"
        case .page: "globe"
        case .document: "doc.text"
        case .diff: "plus.forwardslash.minus"
        case .file: "doc"
        }
    }
}
