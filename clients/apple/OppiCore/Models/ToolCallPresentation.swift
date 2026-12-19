import Foundation

/// A producer identity fact, never a raw-name parser. Malformed/unknown fields
/// do not reject a tool event; an empty title uses the unchanged raw-name path.
struct ToolDisplay: Codable, Equatable, Sendable {
    var title: String
    var group: String?
    var verbatim: Bool
    /// The SF Symbol the producer names for what the tool is (`ToolIcon` draws it).
    var icon: String?

    init(title: String, group: String? = nil, verbatim: Bool = false, icon: String? = nil) {
        self.title = title
        self.group = group
        self.verbatim = verbatim
        self.icon = icon
    }
    private enum CodingKeys: String, CodingKey { case title, group, verbatim, icon }
    init(from decoder: Decoder) throws {
        let c = try? decoder.container(keyedBy: CodingKeys.self)
        title = (try? c?.decode(String.self, forKey: .title)) ?? ""
        group = try? c?.decodeIfPresent(String.self, forKey: .group)
        verbatim = (try? c?.decode(Bool.self, forKey: .verbatim)) ?? false
        icon = (try? c?.decodeIfPresent(String.self, forKey: .icon)).flatMap { $0.isEmpty ? nil : $0 }
    }
    func label(fallback: String) -> String {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return fallback }
        let text = verbatim ? title : Self.humanized(title)
        guard let group, !group.isEmpty else { return text }
        return group + " · " + text
    }
    private static func humanized(_ name: String) -> String {
        let words = name
            .replacingOccurrences(of: "([A-Z]+)([A-Z][a-z])", with: "$1 $2", options: .regularExpression)
            .replacingOccurrences(of: "([a-z0-9])([A-Z])", with: "$1 $2", options: .regularExpression)
            .replacingOccurrences(of: "[_-]+", with: " ", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        return words.prefix(1).uppercased() + words.dropFirst()
    }
}

struct ToolInputPresentation: Codable, Equatable, Sendable {
    struct Field: Codable, Equatable, Sendable {
        var role: String
        var language: String? = nil
        private enum CodingKeys: String, CodingKey { case role, language }
        init(role: String, language: String? = nil) { self.role = role; self.language = language }
        init(from decoder: Decoder) throws {
            let c = try? decoder.container(keyedBy: CodingKeys.self)
            role = (try? c?.decode(String.self, forKey: .role)) ?? ""
            language = try? c?.decode(String.self, forKey: .language)
        }
    }
    var fields: [String: Field]

    init(fields: [String: Field]) { self.fields = fields }
    private enum CodingKeys: String, CodingKey { case fields }
    init(from decoder: Decoder) throws {
        let c = try? decoder.container(keyedBy: CodingKeys.self)
        fields = (try? c?.decode([String: Field].self, forKey: .fields)) ?? [:]
    }
}

/// Unknown semantics degrade to the generic document, never a name fallback.
struct ToolOutputPresentation: Codable, Equatable, Sendable {
    var kind: String
    var provenance: String? = nil
    var isInteractive: Bool { kind == "interactive" }
    var settingEffect: String? = nil
    /// Producer-declared pattern for a status preamble at the start of the
    /// output. The row already shows status and duration, so readers may hide it.
    var statusHeader: String? = nil
    init(kind: String, provenance: String? = nil, settingEffect: String? = nil, statusHeader: String? = nil) {
        self.kind = kind; self.provenance = provenance; self.settingEffect = settingEffect
        self.statusHeader = statusHeader
    }
    private enum CodingKeys: String, CodingKey { case kind, provenance, settingEffect, statusHeader }
    init(from decoder: Decoder) throws {
        let c = try? decoder.container(keyedBy: CodingKeys.self)
        kind = (try? c?.decode(String.self, forKey: .kind)) ?? ""
        provenance = try? c?.decode(String.self, forKey: .provenance)
        settingEffect = try? c?.decode(String.self, forKey: .settingEffect)
        statusHeader = try? c?.decode(String.self, forKey: .statusHeader)
    }

    /// Output without the declared status preamble. Only a match anchored at
    /// the start counts, and only the first 512 characters are searched.
    func hidingStatusHeader(in output: String) -> String {
        guard let statusHeader, !statusHeader.isEmpty,
              let regex = try? NSRegularExpression(pattern: "^(?:" + statusHeader + ")") else { return output }
        let head = String(output.prefix(512))
        guard let match = regex.firstMatch(in: head, range: NSRange(head.startIndex..., in: head)),
              match.range.length > 0,
              let range = Range(match.range, in: head) else { return output }
        return String(output.dropFirst(head[..<range.upperBound].count))
    }
}

struct ToolOutputAvailability: Codable, Equatable, Sendable {
    var complete: Bool
    var totalBytes: Int? = nil
    var source: String? = nil
    var hasSidecar: Bool { source == "sidecar" }
    init(complete: Bool, totalBytes: Int? = nil, source: String? = nil) {
        self.complete = complete
        self.totalBytes = totalBytes
        self.source = source
    }
    private enum CodingKeys: String, CodingKey { case complete, totalBytes, source }
    init(from decoder: Decoder) throws {
        let c = try? decoder.container(keyedBy: CodingKeys.self)
        complete = (try? c?.decode(Bool.self, forKey: .complete)) ?? false
        totalBytes = try? c?.decode(Int.self, forKey: .totalBytes)
        if let bytes = totalBytes, bytes < 0 { totalBytes = nil }
        source = try? c?.decode(String.self, forKey: .source)
    }
}

/// Status is a string deliberately: a future Pi status must not reject a trace.
struct NestedToolCallRecord: Codable, Equatable, Sendable {
    var id: String
    var name: String
    var display: ToolDisplay? = nil
    var arguments: [String: JSONValue]? = nil
    var argumentsBytes: Int? = nil
    var status: String
    var durationMs: Double? = nil
    var error: String? = nil
    /// The call's own result details, sanitized by the server (a spawned child's
    /// `{ conversationId, sessionId }`, say).
    var details: JSONValue? = nil
    /// Epoch milliseconds the call started; only live running calls carry it.
    var startedAt: Double? = nil
}

struct NestedToolCalls: Codable, Equatable, Sendable {
    var calls: [NestedToolCallRecord]
    var complete: Bool

    /// Document and cell both paint this many recorded calls.
    static let displayLimit = 256
    /// Shown when the producer marked the list incomplete.
    static let incompleteNote = "Some calls not recorded."

    /// "3 calls · 1 failed · 1 running": one line for the collapsed row and the Calls section.
    /// Statuses are open strings; Pi's error, running, cancelled and unfinished are counted,
    /// anything else only as a call.
    var summary: String {
        var parts = ["\(calls.count) \(calls.count == 1 ? "call" : "calls")"]
        for (status, word) in [("error", "failed"), ("running", "running"), ("cancelled", "cancelled"), ("unfinished", "unfinished")] {
            let count = calls.count(where: { $0.status == status })
            if count > 0 { parts.append("\(count) \(word)") }
        }
        return parts.joined(separator: " · ")
    }
}

extension NestedToolCallRecord {
    /// The producer's display, else the name's own structure: what follows the last `__` is the
    /// title and what precedes it the group, as a producer display reads (`subagent__spawn` is
    /// "subagent · Spawn"); a plain name is humanized (`web_search` is "Web search").
    var displayName: String {
        if let display, !display.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return display.label(fallback: name)
        }
        if let separator = name.range(of: "__", options: .backwards),
           separator.lowerBound > name.startIndex, separator.upperBound < name.endIndex {
            return ToolDisplay(title: String(name[separator.upperBound...]), group: String(name[..<separator.lowerBound]))
                .label(fallback: name)
        }
        return ToolDisplay(title: name).label(fallback: name)
    }

    /// What the call acts on, read from its arguments alone: the first common subject field
    /// (`name`, `path`, `query`, `url`, `command`, `title` and their plurals), else a lone
    /// argument's value, else the count of the one list of records ("2 questions").
    var subject: String? {
        guard let arguments else { return nil }
        let present = arguments.filter { $0.value != .null && $0.value != .string("") && $0.value != .array([]) }
        for key in Self.subjectKeys {
            if let value = present[key], let text = Self.subjectText(value) { return text }
        }
        if present.count == 1, let only = present.first {
            return Self.subjectText(only.value) ?? Self.recordCount(key: only.key, value: only.value)
        }
        let lists = present.sorted { $0.key < $1.key }.compactMap { Self.recordCount(key: $0.key, value: $0.value) }
        return lists.count == 1 ? lists[0] : nil
    }

    private static let subjectKeys = ["name", "names", "path", "paths", "query", "url", "urls", "command", "title"]

    /// A scalar's first line, or a list of scalars joined; nil for records.
    private static func subjectText(_ value: JSONValue) -> String? {
        switch value {
        case .string(let text):
            let line = text.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
            return line.map { clip($0, 160) }
        case .number, .bool:
            return OrderedJSON.from(value).scalar
        case .array(let items):
            let texts = items.compactMap { item -> String? in
                if case .array = item { return nil }
                return subjectText(item)
            }
            guard texts.count == items.count, !texts.isEmpty else { return nil }
            return clip(texts.joined(separator: ", "), 160)
        case .null, .object:
            return nil
        }
    }

    /// "2 questions" for a list of records under `questions`; one record drops a plural `s`.
    private static func recordCount(key: String, value: JSONValue) -> String? {
        guard case .array(let items) = value, !items.isEmpty,
              items.allSatisfy({ if case .object = $0 { true } else { false } }) else { return nil }
        let noun = items.count == 1 && key.count > 1 && key.hasSuffix("s") ? String(key.dropLast()) : key
        return "\(items.count) \(noun)"
    }

    /// "84 ms", "1.5 s", then the tool row's own "4m 12s" from a minute on.
    var durationText: String? {
        durationMs.map { milliseconds in
            if milliseconds < 1000 { return "\(Int(milliseconds)) ms" }
            if milliseconds < 60_000 {
                return String(format: "%.1f s", locale: Locale(identifier: "en_US_POSIX"), milliseconds / 1000)
            }
            return ToolCallFormatting.formatElapsed(Int(milliseconds / 1000))
        }
    }

    /// `durationText`, else how long a running call has run by `now`, as the row's elapsed time
    /// reads ("12s"). Computed when the row is drawn; nothing ticks it.
    func durationText(now: Date) -> String? {
        if let durationText { return durationText }
        guard status == "running", let startedAt else { return nil }
        return ToolCallFormatting.formatElapsed(max(0, Int(now.timeIntervalSince1970 - startedAt / 1000)))
    }

    /// Failure line shared by the markdown document and the notebook cell.
    /// A non-empty error (whitespace-only included) is shown so Mac document
    /// bytes stay identical to the previous `!error.isEmpty` rule. Newlines
    /// become spaces; length is capped at 240.
    var errorLine: String? {
        guard status == "error", let error, !error.isEmpty else { return nil }
        return Self.clip(error.replacingOccurrences(of: "\n", with: " "), 240)
    }

    private static func clip(_ text: String, _ cap: Int) -> String {
        text.count > cap ? String(text.prefix(cap - 1)) + "…" : text
    }
}
