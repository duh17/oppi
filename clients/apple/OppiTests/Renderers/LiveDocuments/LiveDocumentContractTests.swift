import Foundation
import Testing
@testable import Oppi

/// The app holds the same grammar as `protocol/live-documents.json`, which the server builds and
/// `oppi render` (`server/src/view-check/`) reads: a path the checker passes is a path the app reads.
@Suite("Live document contract")
struct LiveDocumentContractTests {
    private struct Contract: Decodable {
        struct Path: Decodable {
            let scheme: String
            let namePattern: String
            let paramPattern: String
            let defaultPrefix: String
        }

        struct Document: Decodable {
            struct Controls: Decodable {
                let key: String
                let max: Int
                let namePattern: String
                let durationPattern: String
                let types: [String: [String: [String]]]
                let pickOptions: Int
            }

            struct Stats: Decodable {
                let `class`: String
                let columns: [String]
                let tones: [String]
            }

            struct Live: Decodable {
                let usermetaKey: String
                let key: String
                let `class`: String
            }

            struct Headline: Decodable {
                let key: String
                let keys: [String]
            }

            struct FrontMatter: Decodable {
                struct Reads: Decodable, Equatable {
                    struct Control: Decodable, Equatable {
                        let name: String
                        let type: String
                        let `default`: String?
                        let options: [String]
                        var from: String?
                        var all: String?
                    }

                    let controls: [Control]
                    let problems: [String]
                }

                struct Case: Decodable {
                    let name: String
                    let yaml: String
                    let reads: Reads?
                }

                let maxBytes: Int
                let problems: [String: String]
                let cases: [Case]
            }

            let live: Live
            let headline: Headline
            let frontMatter: FrontMatter
            let refreshFloorSeconds: Int
            let deviceDefaults: [String]
            let controls: Controls
            let stats: Stats
        }

        let path: Path
        let formats: [String: [String: String]]
        let document: Document
    }

    @Test func theAppHoldsTheContractsGrammar() throws {
        let contract = try JSONDecoder().decode(Contract.self, from: ProtocolFixtures.data("live-documents.json"))
        #expect(LiveDocumentGrammar.scheme == contract.path.scheme)
        #expect(LiveDocumentGrammar.namePattern == contract.path.namePattern)
        #expect(LiveDocumentGrammar.paramPattern == contract.path.paramPattern)
        #expect(LiveDocumentGrammar.defaultPrefix == contract.path.defaultPrefix)
        #expect(Set(contract.formats.values.compactMap { $0["extension"] }) == ["csv", "geojson", "audio"])
        for format in contract.formats.values.compactMap({ $0["extension"] }) {
            #expect(LiveDocumentSourcePath.Format(rawValue: format) != nil, "\(format)")
        }

        let document = contract.document
        #expect(LiveDocumentGrammar.usermetaKey == document.live.usermetaKey)
        #expect(LiveDocumentGrammar.liveKey == document.live.key)
        #expect(LiveDocumentGrammar.liveClass == document.live.class)
        #expect(LiveDocumentGrammar.headlineKey == document.headline.key)
        #expect(document.headline.keys == ["url", "key"])
        #expect(LiveDocumentGrammar.refreshFloor == .seconds(document.refreshFloorSeconds))
        #expect(LiveDocumentGrammar.deviceDefaults == document.deviceDefaults)
        #expect(LiveDocumentGrammar.controlsKey == document.controls.key)
        #expect(LiveDocumentGrammar.maxControls == document.controls.max)
        #expect(LiveDocumentGrammar.paramPattern == document.controls.namePattern)
        #expect(LiveDocumentGrammar.durationPattern == document.controls.durationPattern)
        #expect(LiveDocumentGrammar.pickOptions == document.controls.pickOptions)
        #expect(Set(document.controls.types.keys) == ["range", "period", "pick"])
        for kind in document.controls.types.keys { #expect(LiveDocumentControl.Kind(rawValue: kind) != nil) }
        #expect(document.controls.types["range"]?["alsoOffers"] == [LiveDocumentGrammar.allRange])
        #expect(document.controls.types["period"]?["alwaysOffers"] == [LiveDocumentGrammar.autoPeriod])
        #expect(LiveDocumentGrammar.statsClass == document.stats.class)
        #expect(LiveDocumentGrammar.statColumns == document.stats.columns)
        #expect(LiveDocumentStats.Tone.allCases.map(\.rawValue) == document.stats.tones)
        #expect(LiveDocumentGrammar.frontMatterBytes == document.frontMatter.maxBytes)
        #expect(document.frontMatter.problems == [
            "outside": LiveDocumentGrammar.controlsOutsideProblem,
            "inline": LiveDocumentGrammar.controlsInlineProblem,
            "twice": LiveDocumentGrammar.writtenTwiceProblem,
            "keyTwice": LiveDocumentGrammar.keyWrittenTwiceProblem("{key}"),
        ])
    }

    /// The checker reads front matter from the text and the app from tree-sitter's tree. Both
    /// are run over these documents, so one the checker passes is one the app reads the same.
    @Test func theAppReadsEveryFrontMatterCaseAsTheContractSays() throws {
        typealias Reads = Contract.Document.FrontMatter.Reads
        let contract = try JSONDecoder().decode(Contract.self, from: ProtocolFixtures.data("live-documents.json"))
        let cases = contract.document.frontMatter.cases
        #expect(cases.count >= 40)
        for item in cases {
            let read = LiveDocumentFrontMatter("---\n\(item.yaml)---\nbody\n").map { frontMatter in
                Reads(
                    controls: frontMatter.controls.map { control in
                        Reads.Control(
                            name: control.name,
                            type: control.kind.rawValue,
                            default: control.defaultValue,
                            options: control.optionsSource == nil ? control.choices.compactMap(\.value) : [],
                            from: control.optionsSource?.written,
                            all: control.choices.first { $0.value == nil }?.title
                        )
                    },
                    problems: frontMatter.problems
                )
            }
            #expect(read == item.reads, "\(item.name)")
        }
    }
}
