import Foundation

/// One control of a live document: a named choice the person makes in the
/// document's bar, whose value every `datasource:` read of the document sends as
/// the default for the parameter of the same name (a block's own `?range=7d`
/// wins). The three kinds are the whole vocabulary; nothing here knows a
/// control by its name.
struct LiveDocumentControl: Equatable, Sendable {
    enum Kind: String, Sendable {
        /// How far back: durations, or `all`.
        case range
        /// A bucket width: durations, with `auto` always offered.
        case period
        /// One of a list, written in the document or read from a source.
        case pick
    }

    /// One choice. `value` nil sends nothing: a picker's `all`.
    struct Choice: Equatable, Sendable {
        let value: String?
        let title: String
    }

    /// A picker's options as a source's rows: `value` names the column sent,
    /// `title` the column shown (the value's own when absent).
    struct OptionsSource: Equatable, Sendable {
        let path: LiveDocumentSourcePath
        /// The path as the document writes it.
        let written: String
        let value: String?
        let title: String?
    }

    /// The parameter it feeds.
    let name: String
    let kind: Kind
    /// The choices the document writes; for a picker `from` a source, only its `all`.
    let choices: [Choice]
    let optionsSource: OptionsSource?
    /// What the document opens at; nil sends nothing.
    let defaultValue: String?

    /// The control's label: its name as words.
    var title: String {
        let words = name.replacingOccurrences(of: "_", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    /// `rows` of the options source as choices after the written ones, at most
    /// `LiveDocumentGrammar.pickOptions`, each value once.
    func choices(adding rows: VegaLiteTable) -> [Choice] {
        guard let optionsSource else { return choices }
        let valueColumn = optionsSource.value.flatMap(rows.column) ?? (optionsSource.value == nil && !rows.fields.isEmpty ? 0 : nil)
        guard let valueColumn else { return choices }
        let titleColumn = optionsSource.title.flatMap(rows.column) ?? valueColumn
        var seen = Set(choices.compactMap(\.value))
        var all = choices
        for row in rows.rows.prefix(LiveDocumentGrammar.pickOptions) {
            let value = valueColumn < row.count ? row[valueColumn].string : ""
            guard !value.isEmpty, seen.insert(value).inserted else { continue }
            let title = titleColumn < row.count ? row[titleColumn].string : ""
            all.append(Choice(value: value, title: title.isEmpty ? value : title))
        }
        return all
    }
}

/// A Markdown document's YAML front matter, when it declares `controls`:
///
/// ```yaml
/// ---
/// controls:
///   range:  {type: range, default: 24h, options: [1h, 24h, 7d, 30d]}
///   period: {type: period, default: auto, options: [1m, 5m, 1h]}
///   model:  {type: pick, from: "datasource:usage/models.csv", value: id, title: name, all: All models}
/// ---
/// ```
///
/// A document without that key is not a live document and is left exactly as
/// it reads today (nil); so is one whose front matter is not YAML. Other
/// front-matter keys are ignored. A control that breaks a rule is left out and
/// named in `problems`. The YAML is read by `LiveDocumentYAML`, which says
/// what part of YAML `controls` may be written in.
struct LiveDocumentFrontMatter: Equatable, Sendable {
    let controls: [LiveDocumentControl]
    /// What was left out and why, for the bar to say.
    let problems: [String]
    /// The document with the front matter's lines emptied: the same line
    /// numbers for links, comments and edits, and nothing of it drawn.
    let body: String

    init?(_ document: String) {
        guard let block = Self.block(of: document),
              let reading = LiveDocumentYAML.controls(in: block.yaml) else { return nil }
        var parsed: [LiveDocumentControl] = []
        var problems: [String] = []
        switch reading {
        case .inline:
            problems.append(LiveDocumentGrammar.controlsInlineProblem)
        case .outside:
            problems.append(LiveDocumentGrammar.controlsOutsideProblem)
        case .entries(let entries):
            // Every name seen, kept or not: the second of a name is the one left out.
            var names = Set<String>()
            for entry in entries {
                do throws(Problem) {
                    guard LiveDocumentGrammar.matches(entry.name, LiveDocumentGrammar.paramPattern) else {
                        throw Problem("a control's name is a lowercase parameter name")
                    }
                    guard names.insert(entry.name).inserted else { throw Problem(LiveDocumentGrammar.writtenTwiceProblem) }
                    guard parsed.count < LiveDocumentGrammar.maxControls else {
                        throw Problem("a document has at most \(LiveDocumentGrammar.maxControls) controls")
                    }
                    parsed.append(try Self.control(entry))
                } catch {
                    problems.append("control \"\(entry.name)\": \(error.reason)")
                }
            }
        }
        self.controls = parsed
        self.problems = problems
        body = String(repeating: "\n", count: block.lineCount) + document[block.end...]
    }

    private struct Problem: Error {
        let reason: String
        init(_ reason: String) { self.reason = reason }
    }

    /// The YAML between a first line of `---` and the next line of `---` or
    /// `...`, with how many lines the block takes and where the body starts.
    private static func block(of document: String) -> (yaml: String, lineCount: Int, end: String.Index)? {
        // Lines end at a line feed's byte: as characters, a carriage return and
        // line feed are one, and a document written with them would be one line.
        let bytes = document.utf8
        var lines = 0
        var index = bytes.startIndex
        var yamlStart: String.Index?
        while index < bytes.endIndex {
            let lineEnd = bytes[index...].firstIndex(of: UInt8(ascii: "\n")) ?? bytes.endIndex
            let line = document[index ..< lineEnd].trimmingCharacters(in: CharacterSet(charactersIn: " \t\r"))
            let next = lineEnd < bytes.endIndex ? bytes.index(after: lineEnd) : lineEnd
            lines += 1
            if let yamlStart {
                if line == "---" || line == "..." {
                    return (String(document[yamlStart ..< index]), lines, next)
                }
            } else {
                guard line == "---" else { return nil }
                yamlStart = next
            }
            index = next
        }
        return nil
    }

    private static func control(_ entry: LiveDocumentYAML.Entry) throws(Problem) -> LiveDocumentControl {
        let name = entry.name
        guard let fields = entry.fields else { throw Problem("write {type: range|period|pick, …}") }
        var keys = Set<String>()
        if let repeated = fields.first(where: { !keys.insert($0.key).inserted }) {
            throw Problem(LiveDocumentGrammar.keyWrittenTwiceProblem(repeated.key))
        }
        func text(_ key: String) -> String? {
            guard case .text(let value)? = fields.first(where: { $0.key == key })?.value else { return nil }
            return value
        }
        func list(_ key: String) -> [String]? {
            guard case .list(let values)? = fields.first(where: { $0.key == key })?.value else { return nil }
            return values
        }
        guard let kind = text("type").flatMap(LiveDocumentControl.Kind.init) else {
            throw Problem("its type is range, period or pick")
        }
        var choices: [LiveDocumentControl.Choice] = []
        var optionsSource: LiveDocumentControl.OptionsSource?
        let options = list("options") ?? []
        switch kind {
        case .range, .period:
            for option in options {
                let special = kind == .range ? LiveDocumentGrammar.allRange : LiveDocumentGrammar.autoPeriod
                guard option == special || LiveDocumentGrammar.isDuration(option) else {
                    throw Problem("option \"\(option)\" is not a duration (1h, 24h, 7d, 3mo)")
                }
            }
            var offered = options
            if kind == .period, !offered.contains(LiveDocumentGrammar.autoPeriod) {
                offered.insert(LiveDocumentGrammar.autoPeriod, at: 0)
            }
            guard !offered.isEmpty else { throw Problem("it has no options") }
            choices = offered.map { LiveDocumentControl.Choice(value: $0, title: $0) }
        case .pick:
            if let all = text("all") { choices.append(LiveDocumentControl.Choice(value: nil, title: all)) }
            if let from = text("from") {
                let path: LiveDocumentSourcePath
                do throws(LiveDocumentSourcePath.Problem) {
                    path = try LiveDocumentSourcePath(from)
                } catch {
                    throw Problem("from \(error.reason.replacingOccurrences(of: "`", with: ""))")
                }
                guard path.format == .csv else { throw Problem("from must be a table (.csv)") }
                optionsSource = LiveDocumentControl.OptionsSource(
                    path: path, written: from, value: text("value"), title: text("title")
                )
            } else {
                guard !options.isEmpty else { throw Problem("a pick needs options or from") }
                choices += options.map { LiveDocumentControl.Choice(value: $0, title: $0) }
            }
        }
        // The default as written when it is offered (a source's options are not
        // known yet, so any is taken); else the first choice.
        let written = text("default")
        let offersWritten = written.map { value in optionsSource != nil || choices.contains { $0.value == value } } ?? false
        if let written, !offersWritten { throw Problem("its default \"\(written)\" is not one of its options") }
        let defaultValue = written ?? choices.first?.value
        return LiveDocumentControl(
            name: name, kind: kind, choices: choices, optionsSource: optionsSource, defaultValue: defaultValue
        )
    }
}
