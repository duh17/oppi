import Foundation

/// A file of the session as a card shows it: what an option stands for, or what was picked.
struct ArtifactFile: Codable, Equatable, Sendable {
    /// How the app draws it. A kind it does not know is a file that opens. A sender's kind may cover
    /// files the app draws differently; the name tells those apart (`narrowed`).
    enum Kind: String, Codable, Sendable {
        case picture, drawing, clip, sound, page, document, table, diff, model, file

        init(from decoder: Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .file
        }

        fileprivate func narrowed(by name: String) -> Self {
            guard self == .picture || self == .document || self == .file else { return self }
            let format = FileKindTable.row(forExtension: (name as NSString).pathExtension.lowercased())
            return switch (self, format?.family) {
            case (.picture, _): format?.id == .svg ? .drawing : self
            case (_, .table): .table
            case (_, .model3d): .model
            case (.document, .html): .page
            case (.document, _) where FileKind.detect(from: name).syntaxLanguage == .diff: .diff
            default: self
            }
        }
    }

    let kind: Kind
    let name: String
    /// Bytes.
    let size: Int
    /// What a file read of the session's workspace takes, as a relative Markdown link does.
    let path: String

    init(kind: Kind, name: String, size: Int, path: String) {
        self.kind = kind.narrowed(by: name)
        self.name = name
        self.size = size
        self.path = path
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            kind: try values.decode(Kind.self, forKey: .kind), name: try values.decode(String.self, forKey: .name),
            size: try values.decode(Int.self, forKey: .size), path: try values.decode(String.self, forKey: .path)
        )
    }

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

    var kindTitle: String? {
        switch kind {
        case .picture: "Picture"
        case .drawing: "Drawing"
        case .clip: "Clip"
        case .sound: "Sound"
        case .page: "Web page"
        case .document: "Document"
        case .table: "Table"
        case .diff: "Changes"
        case .model: "3D model"
        case .file: nil
        }
    }

    var symbol: String {
        switch kind {
        case .picture, .drawing: "photo"
        case .clip: "play.rectangle"
        case .sound: "waveform"
        case .page: "globe"
        case .document, .table: "doc.text"
        case .diff: "plus.forwardslash.minus"
        case .model, .file: "doc"
        }
    }
}
