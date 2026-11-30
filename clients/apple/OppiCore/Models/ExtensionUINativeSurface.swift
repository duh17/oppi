import Foundation

struct ExtensionUINativeSurface: Sendable, Equatable, Identifiable, Decodable {
    let version: Int
    let id: String
    let source: String
    let presentation: ExtensionUINativePresentation
    let blocks: [ExtensionUINativeBlock]
    let fallback: ExtensionUINativeFallback?

    var hasVisibleContent: Bool {
        hasRenderableContent
    }

    var nativeDisplayBlocks: [ExtensionUINativeBlock] {
        blocks.compactMap(\.nativeDisplayBlock)
    }

    var fallbackDisplayLines: [String] {
        if let lines = fallback?.lines {
            let normalizedLines = lines
                .map { $0.trimmingCharacters(in: .newlines) }
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            if !normalizedLines.isEmpty {
                return normalizedLines
            }
        }

        let fallbackText = fallback?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !fallbackText.isEmpty {
            return fallbackText.components(separatedBy: .newlines)
        }

        guard !blocks.isEmpty, nativeDisplayBlocks.isEmpty else {
            return []
        }

        let blockTypes = Array(Set(blocks.flatMap(\.nonDisplayableFallbackIdentities))).sorted()
        let suffix = blockTypes.isEmpty ? "" : ": \(blockTypes.joined(separator: ", "))"
        return ["Unsupported extension surface\(suffix)"]
    }

    var hasRenderableContent: Bool {
        !nativeDisplayBlocks.isEmpty || !fallbackDisplayLines.isEmpty
    }
}

struct ExtensionUINativePresentation: Sendable, Equatable, Decodable {
    let style: String
    let title: String?
    let subtitle: String?
    /// The pane hints a classic widget may give (`ExtensionPanelHints`).
    var icon: String? = nil
    var size: String? = nil

    var panelHints: ExtensionPanelHints? {
        icon == nil && size == nil ? nil : ExtensionPanelHints(icon: icon, size: size)
    }
}

/// A widget's pane hints (`icon` and `size` on its presentation). The app reads them for the
/// pane's glyph and first width only.
struct ExtensionPanelHints: Sendable, Equatable {
    /// An SF Symbol name from the server's allow-list.
    let icon: String?
    /// `narrow`, `regular` or `wide`; anything else reads as `regular`.
    let size: String?
}

struct ExtensionUINativeFallback: Sendable, Equatable, Decodable {
    let text: String?
    let lines: [String]?
}

struct ExtensionUIAccessibility: Sendable, Equatable, Codable {
    let label: String?
    let value: String?
    let hint: String?
}

struct ExtensionUITextSpan: Sendable, Equatable, Codable {
    let text: String
    let role: String?
    let traits: [String]?
    let link: String?
}

struct ExtensionUIActivityRow: Sendable, Equatable, Decodable, Identifiable {
    let id: String
    let title: String
    let subtitle: String?
    let detail: String?
    let state: String?
    let progress: Double?
    let link: String?
    let children: [ExtensionUIActivityRow]?
    /// Disclosure content: tapping the row shows or hides it. Clients build it only while shown.
    var blocks: [ExtensionUINativeBlock]? = nil
    /// Epoch milliseconds the row's current state began. The client shows the time since then,
    /// ticking it itself, so a running row needs no republish to stay current.
    var since: Double? = nil
}

struct ExtensionUIBlockBase: Sendable, Equatable {
    let id: String?
    let accessibility: ExtensionUIAccessibility?
}

enum ExtensionUITableCell: Sendable, Equatable, Decodable {
    case string(String)
    case number(Double)
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
            return
        }
        if let number = try? container.decode(Double.self) {
            self = .number(number)
            return
        }
        if let boolean = try? container.decode(Bool.self) {
            self = .string(boolean ? "true" : "false")
            return
        }
        self = .string((try? container.decode(String.self)) ?? "")
    }

    var displayText: String {
        switch self {
        case .null:
            return ""
        case .string(let value):
            return value
        case .number(let value):
            if value.rounded() == value,
               value >= Double(Int.min),
               value <= Double(Int.max) {
                return String(Int(value))
            }
            return String(value)
        }
    }
}

struct ExtensionUIChartSeries: Sendable, Equatable, Decodable {
    let name: String?
    let values: [Double]
}

enum ExtensionUINativeBlock: Sendable, Equatable, Decodable, Identifiable {
    case text(base: ExtensionUIBlockBase, spans: [ExtensionUITextSpan])
    case markdown(base: ExtensionUIBlockBase, markdown: String)
    case section(base: ExtensionUIBlockBase, title: String?, subtitle: String?, blocks: [ExtensionUINativeBlock])
    case activityList(base: ExtensionUIBlockBase, rows: [ExtensionUIActivityRow])
    case progress(base: ExtensionUIBlockBase, label: String?, value: Double?, indeterminate: Bool?)
    /// `text` is raw terminal output (SGR, CR, cursor motion). `lines` is always
    /// usable: when the block carries only `text`, it holds the plain-text projection.
    case terminal(base: ExtensionUIBlockBase, lines: [[ExtensionUITextSpan]], text: String?)
    case code(base: ExtensionUIBlockBase, language: String?, text: String)
    case divider(base: ExtensionUIBlockBase)
    case spacer(base: ExtensionUIBlockBase, size: String?)
    case table(base: ExtensionUIBlockBase, columns: [String], rows: [[ExtensionUITableCell]], truncated: Bool?)
    case chart(
        base: ExtensionUIBlockBase,
        kind: String,
        title: String?,
        labels: [String],
        series: [ExtensionUIChartSeries],
        truncated: Bool?
    )
    case unsupported(base: ExtensionUIBlockBase, type: String?)

    var id: String {
        switch self {
        case .text(let base, _),
             .markdown(let base, _),
             .section(let base, _, _, _),
             .activityList(let base, _),
             .progress(let base, _, _, _),
             .terminal(let base, _, _),
             .code(let base, _, _),
             .divider(let base),
             .spacer(let base, _),
             .table(let base, _, _, _),
             .chart(let base, _, _, _, _, _),
             .unsupported(let base, _):
            return base.id ?? fallbackIdentity
        }
    }

    var fallbackIdentity: String {
        switch self {
        case .text: return "text"
        case .markdown: return "markdown"
        case .section: return "section"
        case .activityList: return "activityList"
        case .progress: return "progress"
        case .terminal: return "terminal"
        case .code: return "code"
        case .divider: return "divider"
        case .spacer: return "spacer"
        case .table: return "table"
        case .chart: return "chart"
        case .unsupported(_, let type): return type ?? "unsupported"
        }
    }

    var accessibility: ExtensionUIAccessibility? {
        switch self {
        case .text(let base, _),
             .markdown(let base, _),
             .section(let base, _, _, _),
             .activityList(let base, _),
             .progress(let base, _, _, _),
             .terminal(let base, _, _),
             .code(let base, _, _),
             .divider(let base),
             .spacer(let base, _),
             .table(let base, _, _, _),
             .chart(let base, _, _, _, _, _),
             .unsupported(let base, _):
            return base.accessibility
        }
    }

    var nativeDisplayBlock: ExtensionUINativeBlock? {
        switch self {
        case .section(let base, let title, let subtitle, let blocks):
            let displayableChildren = blocks.compactMap(\.nativeDisplayBlock)
            let hasHeader = !(title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                || !(subtitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            guard hasHeader || !displayableChildren.isEmpty else { return nil }
            return .section(
                base: base,
                title: title,
                subtitle: subtitle,
                blocks: displayableChildren
            )
        case .unsupported:
            return nil
        default:
            return self
        }
    }

    var isNativeDisplayable: Bool {
        nativeDisplayBlock != nil
    }

    var nonDisplayableFallbackIdentities: [String] {
        switch self {
        case .section(_, let title, let subtitle, let blocks):
            if nativeDisplayBlock != nil {
                return []
            }
            let childIdentities = blocks.flatMap(\.nonDisplayableFallbackIdentities)
            if !childIdentities.isEmpty {
                return childIdentities
            }
            let hasHeader = !(title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                || !(subtitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            return hasHeader ? [] : [fallbackIdentity]
        case .unsupported:
            return [fallbackIdentity]
        default:
            return []
        }
    }

    private enum CodingKeys: String, CodingKey {
        case type, id, accessibility
        case spans, markdown, title, subtitle, blocks
        case rows, label, value, indeterminate, lines
        case language, text, size
        case columns, truncated, kind, labels, series
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decodeIfPresent(String.self, forKey: .type)
        let base = ExtensionUIBlockBase(
            id: try c.decodeIfPresent(String.self, forKey: .id),
            accessibility: try c.decodeIfPresent(ExtensionUIAccessibility.self, forKey: .accessibility)
        )

        switch type {
        case "text":
            self = .text(base: base, spans: (try? c.decode([ExtensionUITextSpan].self, forKey: .spans)) ?? [])
        case "markdown":
            self = .markdown(base: base, markdown: (try? c.decode(String.self, forKey: .markdown)) ?? "")
        case "section":
            self = .section(
                base: base,
                title: try c.decodeIfPresent(String.self, forKey: .title),
                subtitle: try c.decodeIfPresent(String.self, forKey: .subtitle),
                blocks: (try? c.decode([ExtensionUINativeBlock].self, forKey: .blocks)) ?? []
            )
        case "activityList":
            self = .activityList(base: base, rows: (try? c.decode([ExtensionUIActivityRow].self, forKey: .rows)) ?? [])
        case "progress":
            self = .progress(
                base: base,
                label: try c.decodeIfPresent(String.self, forKey: .label),
                value: try c.decodeIfPresent(Double.self, forKey: .value),
                indeterminate: try c.decodeIfPresent(Bool.self, forKey: .indeterminate)
            )
        case "terminal":
            let text = try? c.decode(String.self, forKey: .text)
            let lines = (try? c.decode([[ExtensionUITextSpan]].self, forKey: .lines))
                ?? text.map(Self.plainTerminalLines) ?? []
            self = .terminal(base: base, lines: lines, text: text)
        case "code":
            self = .code(
                base: base,
                language: try c.decodeIfPresent(String.self, forKey: .language),
                text: (try? c.decode(String.self, forKey: .text)) ?? ""
            )
        case "divider":
            self = .divider(base: base)
        case "spacer":
            self = .spacer(base: base, size: try c.decodeIfPresent(String.self, forKey: .size))
        case "table":
            self = .table(
                base: base,
                columns: (try? c.decode([String].self, forKey: .columns)) ?? [],
                rows: (try? c.decode([[ExtensionUITableCell]].self, forKey: .rows)) ?? [],
                truncated: try c.decodeIfPresent(Bool.self, forKey: .truncated)
            )
        case "chart":
            self = .chart(
                base: base,
                kind: (try? c.decode(String.self, forKey: .kind)) ?? "",
                title: try c.decodeIfPresent(String.self, forKey: .title),
                labels: (try? c.decode([String].self, forKey: .labels)) ?? [],
                series: (try? c.decode([ExtensionUIChartSeries].self, forKey: .series)) ?? [],
                truncated: try c.decodeIfPresent(Bool.self, forKey: .truncated)
            )
        default:
            self = .unsupported(base: base, type: type)
        }
    }

    /// Plain lines for previews and clients without a VT engine: SGR stripped,
    /// and a carriage return keeps only what was drawn after it.
    private static func plainTerminalLines(_ text: String) -> [[ExtensionUITextSpan]] {
        var lines = ANSIParser.strip(text).components(separatedBy: "\n")
        if lines.last?.isEmpty == true { lines.removeLast() }
        return lines.map { line in
            let visible = line.split(separator: "\r", omittingEmptySubsequences: true).last.map(String.init) ?? ""
            return [ExtensionUITextSpan(text: visible, role: nil, traits: nil, link: nil)]
        }
    }
}
