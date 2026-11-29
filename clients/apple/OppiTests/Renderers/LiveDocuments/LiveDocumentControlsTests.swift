import Foundation
import Testing
@testable import Oppi

/// A document's `controls` front matter as the bar reads it: what each control offers, what the
/// document opens at, and what is left out and named.
@Suite("Live document controls")
struct LiveDocumentControlsTests {
    private static let document = """
        ---
        title: Usage
        controls:
          range:  {type: range, default: 7d, options: [24h, 7d, all]}
          period: {type: period, options: [1h, 1d]}
          model:  {type: pick, from: "datasource:usage/models.csv?top=5", value: id, title: name, all: All models}
          top:    {type: pick, options: [5, 10], default: 10}
        ---

        # Usage
        """

    @Test func frontMatterControlsOpenAtTheirDefaults() throws {
        let frontMatter = try #require(LiveDocumentFrontMatter(Self.document))
        #expect(frontMatter.problems.isEmpty)
        #expect(frontMatter.controls.map(\.name) == ["range", "period", "model", "top"])
        #expect(frontMatter.controls.map(\.kind) == [.range, .period, .pick, .pick])
        #expect(frontMatter.controls.map(\.title) == ["Range", "Period", "Model", "Top"])
        #expect(frontMatter.controls[0].choices.map(\.value) == ["24h", "7d", "all"])
        // A period always offers auto, and a control without a default opens at its first choice.
        #expect(frontMatter.controls[1].choices.map(\.value) == ["auto", "1h", "1d"])
        // `all` sends nothing; the source's rows come later.
        #expect(frontMatter.controls[2].choices == [.init(value: nil, title: "All models")])
        #expect(frontMatter.controls[2].optionsSource?.path.name == "usage/models")
        #expect(frontMatter.controls[2].optionsSource?.value == "id")
        #expect(frontMatter.controls.map(\.defaultValue) == ["7d", "auto", nil, "10"])
        // The front matter's lines are emptied, so every line of the document keeps its number.
        #expect(frontMatter.body.components(separatedBy: "\n").count == Self.document.components(separatedBy: "\n").count)
        #expect(frontMatter.body.trimmingCharacters(in: .whitespacesAndNewlines) == "# Usage")
        // Windows line endings read the same, and every line keeps its number there too.
        let crlf = Self.document.replacingOccurrences(of: "\n", with: "\r\n")
        let fromCRLF = try #require(LiveDocumentFrontMatter(crlf))
        #expect(fromCRLF.controls == frontMatter.controls)
        // Counted by the line feed's byte: as characters, a carriage return and line feed are one.
        let lineFeeds = { (text: String) in text.utf8.filter { $0 == UInt8(ascii: "\n") }.count }
        #expect(lineFeeds(fromCRLF.body) == lineFeeds(crlf))
    }

    @Test func aDocumentWithoutControlsIsLeftAsItReads() {
        #expect(LiveDocumentFrontMatter("---\ntitle: Note\n---\n# Note\n") == nil)
        #expect(LiveDocumentFrontMatter("# Note\n\n---\ncontrols:\n  range: {type: range, options: [1h]}\n---\n") == nil)
        #expect(LiveDocumentFrontMatter("---\ncontrols:\n  range: {type: range, options: [1h]}\n") == nil)
        #expect(LiveDocumentFrontMatter("---\ncontrols: [not, a, map\n---\n") == nil)
    }

    /// Tree-sitter returns a tree for any text, so a block with an error in it is refused whole:
    /// the document then draws as it is written, front matter and all.
    @Test(arguments: [
        "controls:\n  range: {type: range, options: [1h, 24h\n",
        "controls:\n  range: {type: range, options: [1h]}\nnotes: \"never closed\n",
        "controls:\n  range: {type: range, options: [1h]}\n\tbad: indent\n",
        "controls:\n  range: {type: range, options: [1h]} trailing\n",
    ])
    func frontMatterThatIsNotYAMLIsNotALiveDocument(_ yaml: String) {
        #expect(LiveDocumentFrontMatter("---\n\(yaml)---\n# Note\n") == nil)
    }

    @Test func aControlMayBeWrittenAsIndentedLinesWithQuotedText() throws {
        let document = """
            ---
            controls:
              range:
                type: range
                default: 24h
                options:
                  - 1h
                  - 24h
              model:
                type: "pick"
                from: 'datasource:usage/models.csv?top=5'
                all: "All: models, #1 \\u00e9"
              top: {type: pick, options: [5, 1.0, "it's", 'it''s'], default: 1.0}
            ---
            body
            """
        let frontMatter = try #require(LiveDocumentFrontMatter(document))
        #expect(frontMatter.problems.isEmpty)
        #expect(frontMatter.controls.map(\.name) == ["range", "model", "top"])
        #expect(frontMatter.controls[0].choices.map(\.value) == ["1h", "24h"])
        #expect(frontMatter.controls[0].defaultValue == "24h")
        #expect(frontMatter.controls[1].optionsSource?.written == "datasource:usage/models.csv?top=5")
        #expect(frontMatter.controls[1].choices == [.init(value: nil, title: "All: models, #1 é")])
        // A value is its text as written: `1.0` is not the number one.
        #expect(frontMatter.controls[2].choices.map(\.value) == ["5", "1.0", "it's", "it's"])
        #expect(frontMatter.controls[2].defaultValue == "1.0")
        // Every line keeps its number.
        #expect(frontMatter.body == String(repeating: "\n", count: document.components(separatedBy: "\n").count - 1) + "body")
    }

    @Test func aNameWrittenTwiceKeepsTheFirstAndNamesTheSecond() throws {
        let frontMatter = try #require(LiveDocumentFrontMatter(
            "---\ncontrols:\n  range: {type: range, options: [1h]}\n  range: {type: range, options: [7d]}\n---\n"
        ))
        #expect(frontMatter.controls.map(\.name) == ["range"])
        #expect(frontMatter.controls[0].choices.map(\.value) == ["1h"])
        #expect(frontMatter.problems == ["control \"range\": it is written twice"])
    }

    /// Anchors and aliases are not followed, and nothing nests: a `controls` block written in
    /// more of YAML than is read shows one problem and no control, however deep it goes.
    @Test func controlsOutsideTheYAMLThatIsReadAreRefusedWhole() throws {
        let alias = try #require(LiveDocumentFrontMatter(
            "---\ncontrols:\n  range: &r {type: range, options: [1h]}\n  other: *r\n---\n"
        ))
        #expect(alias.controls.isEmpty)
        #expect(alias.problems == [LiveDocumentGrammar.controlsOutsideProblem])
        let deep = String(repeating: "[", count: 1500) + String(repeating: "]", count: 1500)
        let nested = try #require(LiveDocumentFrontMatter("---\ncontrols:\n  pick: {type: pick, options: \(deep)}\n---\n"))
        #expect(nested.problems == [LiveDocumentGrammar.controlsOutsideProblem])
        // The same nesting in another key is never walked.
        let elsewhere = try #require(LiveDocumentFrontMatter(
            "---\nnotes: \(deep)\ncontrols:\n  range: {type: range, options: [1h]}\n---\n"
        ))
        #expect(elsewhere.controls.map(\.name) == ["range"])
        // Past the size the app parses, a block is not read at all.
        let long = "---\ncontrols:\n  range: {type: range, options: [1h]}\nnotes: \"" + String(repeating: "x", count: 4096) + "\"\n---\n"
        #expect(LiveDocumentFrontMatter(long) == nil)
    }

    @Test func aControlThatBreaksARuleIsLeftOutAndNamed() throws {
        var lines = [
            "---", "controls:",
            "  Range: {type: range, options: [1h]}",
            "  kind: {type: slider}",
            "  range: {type: range, options: [1h, soon]}",
            "  period: {type: period, default: 10m, options: [1m, 5m]}",
            "  pick: {type: pick}",
            "  from: {type: pick, from: \"datasource:../x.csv\"}",
        ]
        lines += (0 ..< 7).map { "  c\($0): {type: pick, options: [a]}" }
        lines += ["---", "text"]
        let frontMatter = try #require(LiveDocumentFrontMatter(lines.joined(separator: "\n")))
        #expect(frontMatter.controls.map(\.name) == ["c0", "c1", "c2", "c3", "c4", "c5"])
        #expect(frontMatter.problems == [
            "control \"Range\": a control's name is a lowercase parameter name",
            "control \"kind\": its type is range, period or pick",
            "control \"range\": option \"soon\" is not a duration (1h, 24h, 7d, 3mo)",
            "control \"period\": its default \"10m\" is not one of its options",
            "control \"pick\": a pick needs options or from",
            "control \"from\": from datasource:../x.csv names no data source; write datasource:<source>/<dataset>.csv",
            "control \"c6\": a document has at most 6 controls",
        ])
    }

    @Test func aPickersSourceRowsAreItsChoicesOnceEach() throws {
        let control = try #require(LiveDocumentFrontMatter(Self.document)).controls[2]
        let rows = VegaLiteTable(
            fields: ["name", "id"],
            rows: [
                [.string("Opus"), .string("opus")], [.string(""), .string("haiku")],
                [.string("Opus again"), .string("opus")], [.string("Nothing"), .string("")],
            ]
        )
        #expect(control.choices(adding: rows) == [
            .init(value: nil, title: "All models"),
            .init(value: "opus", title: "Opus"),
            // A row without a title shows its value.
            .init(value: "haiku", title: "haiku"),
        ])
        // A source without the column the control names offers nothing more.
        #expect(control.choices(adding: VegaLiteTable(fields: ["slug"], rows: [[.string("x")]])) == control.choices)
    }
}
