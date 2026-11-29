import Foundation
import Testing
@testable import Oppi

/// A `datasource:` path is checked against the grammar before anything is built from it, and is the
/// one scheme a chart or an embed may read that is not a file.
@Suite("Live document paths")
struct LiveDocumentTests {
    // MARK: Paths

    @Test func aSourcePathNamesItsSourceFormatAndOwnParameters() throws {
        let path = try LiveDocumentSourcePath("datasource:metrics/series.csv?range=7d&host=a+b%2Fc")
        #expect(path.name == "metrics/series")
        #expect(path.source == "metrics")
        #expect(path.file == "series.csv")
        #expect(path.format == .csv)
        #expect(path.displayName == "metrics/series.csv")
        #expect(path.params == [.init(name: "range", value: "7d"), .init(name: "host", value: "a b/c")])
        #expect(try LiveDocumentSourcePath("datasource:example/places.geojson").format == .geojson)
    }

    /// The grammar check runs before any URL is built: sent as written, dot segments would be
    /// resolved by the URL into another owner route, read with the device's credentials.
    @Test(arguments: [
        "datasource:../../host/contents/etc/hosts.csv",
        "datasource:../../files/current.csv?path=/etc/hosts",
        "datasource:metrics/../../server/info.csv",
        "datasource:metrics/series.x/../../y.csv",
        "datasource:metrics%2Fseries/x.csv",
        "datasource:%2E%2E/series.csv",
        "datasource:Metrics/series.csv",
        "datasource:metrics/series\n.csv",
        "datasource:metrics/series",
        "datasource:metrics/series.json",
        "datasource:/metrics/series.csv",
        "datasource:metrics/series.csv?Range=7d",
        "datasource:metrics/series.csv?default.range=7d",
        "datasource:metrics/series.csv#live",
        "datasource:metrics/series.csv?range=6h#live",
        "metrics/series.csv",
        // The prefix before the rename reads nothing: there is no alias.
        "source:metrics/series.csv",
    ])
    func aPathOutsideTheGrammarIsNeverARequest(_ written: String) {
        #expect(throws: LiveDocumentSourcePath.Problem.self) { try LiveDocumentSourcePath(written) }
    }

    @Test func aReadSendsItsOwnParametersThenTheDefaultsItDoesNotSetItself() throws {
        let path = try LiveDocumentSourcePath("datasource:metrics/series.csv?range=7d&shift=7d")
        let query = path.query(defaults: ["range": "24h", "period": "auto", "tz": "Europe/Helsinki", "Bad Name": "x"])
        #expect(query.map { "\($0.name)=\($0.value ?? "")" } == [
            "range=7d", "shift=7d", "default.period=auto", "default.tz=Europe/Helsinki",
        ])
        // One read has one name, whatever order its defaults were given in.
        #expect(path.cacheKey(defaults: ["b": "2", "a": "1"]) == path.cacheKey(defaults: ["a": "1", "b": "2"]))
        #expect(path.cacheKey(defaults: ["a": "1"]) != path.cacheKey(defaults: ["a": "2"]))
    }

    @Test func aSpecsSourcePathsAreFoundAsWritten() {
        let spec = #"{"layer": [{"data": {"url": "datasource:a/b.csv?x=1"}}, {"data": { "url" : "datasource:c/d.geojson" }}, {"data": {"url": "./file.csv"}}], "title": "datasource:not/data.csv"}"#
        #expect(LiveDocumentSourcePath.written(inSpec: spec) == ["datasource:a/b.csv?x=1", "datasource:c/d.geojson"])
        #expect(LiveDocumentSourcePath.written(inSpec: #"{"data": {"url": "./file.csv"}}"#).isEmpty)
    }

    @Test func aSnapshotAsksAgainOnlyForABlockMarkedLive() {
        let snapshot = LiveDocumentReads.loaded(defaults: ["range": "6h"], refreshes: false)
        #expect(!snapshot.refreshes)
        #expect(snapshot.asking(live: false) == snapshot)
        #expect(snapshot.asking(live: true) == .loaded(defaults: ["range": "6h"], refreshes: true))
        // The mark never loads a document the person has not loaded.
        #expect(LiveDocumentReads.notLoaded.asking(live: true) == .notLoaded)
    }

    // MARK: A spec's marks

    private func marked(_ usermeta: String, title: String = #""CPU""#) -> String {
        #"{"title": \#(title), "usermeta": \#(usermeta), "data": {"url": "datasource:metrics/series.csv"}, "mark": "line", "encoding": {"x": {"field": "t", "type": "temporal"}, "y": {"field": "v", "type": "quantitative"}}}"#
    }

    @Test func usermetaMarksAChartLiveAndNamesItsHeadline() throws {
        let spec = try VegaLiteSpec.parse(marked(#"{"live": true, "headline": {"url": "datasource:metrics/now.csv", "key": "CPU"}, "note": "mine"}"#))
        #expect(spec.isLive)
        #expect(spec.headline == .init(url: "datasource:metrics/now.csv", key: "CPU"))
        #expect(VegaLiteSpec.isMarkedLive(marked(#"{"live": true}"#)))

        // Anything but `true`, a headline without both names, and a spec without the key: unmarked.
        let loose = try VegaLiteSpec.parse(marked(#"{"live": "yes", "headline": {"url": "datasource:metrics/now.csv"}}"#))
        #expect(!loose.isLive && loose.headline == nil)
        #expect(!VegaLiteSpec.isMarkedLive(marked(#"{"live": "yes"}"#)))
        #expect(!VegaLiteSpec.isMarkedLive(#"{"title": "usermeta live true", "mark": "line"}"#))
    }

    @Test func aHeadlineLeadsTheChartWithItsRowsValueOverTheChartsOwnTitle() throws {
        var spec = try VegaLiteSpec.parse(marked(#"{"headline": {"url": "./now.csv", "key": "CPU"}}"#))
        spec.applyHeadline(.init(key: "CPU", value: "13%", detail: "32 cores · load 7.75", tone: .neutral))
        #expect(spec.title == "13%")
        #expect(spec.subtitle == "CPU · 32 cores · load 7.75")
        #expect(spec.titleFontSize == VegaLiteSpec.headlineFontSize)

        // No such row yet: a dash holds the value's place, and the spec's own size wins.
        var sized = try VegaLiteSpec.parse(marked(
            #"{"headline": {"url": "./now.csv", "key": "CPU"}}"#, title: #"{"text": "CPU", "subtitle": "host", "fontSize": 30}"#
        ))
        sized.applyHeadline(nil)
        #expect(sized.title == "—")
        #expect(sized.subtitle == "CPU · host")
        #expect(sized.titleFontSize == 30)
    }

    // MARK: Specs and embeds

    @Test func aChartMayReadASourceAndNoOtherScheme() throws {
        let spec = { (url: String) in
            #"{"data": {"url": "\#(url)"}, "mark": "line", "encoding": {"x": {"field": "t", "type": "temporal"}, "y": {"field": "v", "type": "quantitative"}}}"#
        }
        let parsed = try VegaLiteSpec.parse(spec("datasource:metrics/series.csv?range=7d"))
        let requests = VegaLiteChart.dataRequests(parsed)
        #expect(requests.map(\.url) == ["datasource:metrics/series.csv?range=7d"])
        // The format is the path's, whatever follows it.
        #expect(requests.map(\.type) == ["csv"])
        // A source path outside the grammar is broken for every renderer, never a spec for the engine.
        do throws(VegaLiteSpec.Issue) {
            _ = try VegaLiteSpec.parse(spec("datasource:../../host/contents.csv"))
            Issue.record("a source path outside the grammar does not parse")
        } catch {
            guard case .invalid = error else {
                Issue.record("expected invalid, got \(error)")
                return
            }
        }
        // Any other scheme is still data off the device.
        do throws(VegaLiteSpec.Issue) {
            _ = try VegaLiteSpec.parse(spec("https://example.com/x.csv"))
            Issue.record("data off the device does not parse")
        } catch {
            guard case .outside = error else {
                Issue.record("expected outside, got \(error)")
                return
            }
        }
    }

    private func segments(_ markdown: String) -> [FlatSegment] {
        FlatSegment.build(from: parseCommonMark(markdown), themeID: .dark, serverID: "s1", workspaceID: "w1")
    }

    @Test func aSourceEmbedDrawsAsATableOrAMapByItsExtension() throws {
        let built = segments("![](datasource:usage/models.csv?top=10)\n\n![Route](datasource:kypu/route.geojson)\n\n![[datasource:metrics/now.csv]]\n")
        guard built.count == 3,
              case .dataTable(.file(let table)) = built[0],
              case .geoJSONMap(.file(let map)) = built[1],
              case .dataTable(.file(let wiki)) = built[2] else {
            Issue.record("expected a table, a map and a table, got \(built)")
            return
        }
        #expect(table.filePath == "datasource:usage/models.csv?top=10")
        #expect(table.sourcePath?.name == "usage/models")
        #expect(table.fileName == "usage/models.csv")
        #expect(table.noteFolderPath == nil)
        #expect(map.kind == .geojson)
        #expect(map.displayLabel == "Route")
        #expect(wiki.sourcePath?.name == "metrics/now")
        // A path outside the grammar is still the block, which then shows why it reads nothing.
        guard case .dataTable(.file(let bad))? = segments("![](datasource:../../host/contents.csv)\n").first else {
            Issue.record("a bad source path still makes its block")
            return
        }
        #expect(bad.sourcePath == nil)
    }
}
