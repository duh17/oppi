import Foundation
import Testing
@testable import Oppi

@Suite("Vega-Lite spec and subset")
struct VegaLiteSpecTests {
    private func outsideReason(_ source: String) -> String? {
        do {
            _ = try VegaLiteSpec.parse(source)
            return nil
        } catch {
            if case .outside(let reason) = error { return reason }
            return "invalid: \(error.message)"
        }
    }

    @Test func subsetMatchesTheSharedProtocolTable() throws {
        struct Table: Decodable {
            let topLevelKeys, ignoredTopLevelKeys, marks, markProperties, channels, fieldKeys, types: [String]
            let compositeMarks, errorExtents, facetFieldKeys, binKeys, stackOffsets, regressionMethods: [String]
            let aggregates, timeUnits, scaleTypes, scaleKeys, axisKeys, legendKeys, transforms: [String]
            let windowOps, interpolations, expressionFunctions, expressionConstants: [String]
            let selectionTypes, selectionEncodings, selectionEvents, selectionBindings: [String]
            struct Limits: Decodable { let specBytes, inlineRows, csvBytes, jsonBytes, parsedRows, engineRows: Int }
            let limits: Limits
            let reasons: [String: String]
        }
        let table = try JSONDecoder().decode(Table.self, from: ProtocolFixtures.data("vega-lite-subset.json"))
        #expect(Set(table.topLevelKeys) == VegaLiteSubset.topLevelKeys)
        #expect(Set(table.ignoredTopLevelKeys) == VegaLiteSubset.ignoredTopLevelKeys)
        #expect(Set(table.marks) == VegaLiteSubset.marks)
        #expect(Set(table.markProperties) == VegaLiteSubset.markProperties)
        #expect(Set(table.channels) == VegaLiteSubset.channels)
        #expect(Set(table.fieldKeys) == VegaLiteSubset.fieldKeys)
        #expect(Set(table.compositeMarks) == VegaLiteSubset.compositeMarks)
        #expect(Set(table.errorExtents) == VegaLiteSubset.errorExtents)
        #expect(Set(table.facetFieldKeys) == VegaLiteSubset.facetFieldKeys)
        #expect(Set(table.binKeys) == VegaLiteSubset.binKeys)
        #expect(Set(table.stackOffsets) == VegaLiteSubset.stackOffsets)
        #expect(Set(table.regressionMethods) == VegaLiteSubset.regressionMethods)
        #expect(Set(table.types) == VegaLiteSubset.types)
        #expect(Set(table.aggregates) == VegaLiteSubset.aggregates)
        #expect(Set(table.timeUnits) == VegaLiteSubset.timeUnits)
        #expect(Set(table.scaleTypes) == VegaLiteSubset.scaleTypes)
        #expect(Set(table.scaleKeys) == VegaLiteSubset.scaleKeys)
        #expect(Set(table.axisKeys) == VegaLiteSubset.axisKeys)
        #expect(Set(table.legendKeys) == VegaLiteSubset.legendKeys)
        #expect(Set(table.transforms) == VegaLiteSubset.transforms)
        #expect(Set(table.windowOps) == VegaLiteSubset.windowOps)
        #expect(Set(table.interpolations) == VegaLiteSubset.interpolations)
        #expect(Set(table.expressionFunctions) == VegaLiteSubset.expressionFunctions)
        #expect(Set(table.expressionConstants) == VegaLiteSubset.expressionConstants)
        #expect(Set(table.selectionTypes) == VegaLiteSubset.selectionTypes)
        #expect(Set(table.selectionEncodings) == VegaLiteSubset.selectionEncodings)
        #expect(Set(table.selectionEvents) == VegaLiteSubset.selectionEvents)
        #expect(Set(table.selectionBindings) == VegaLiteSubset.selectionBindings)
        #expect(table.limits.specBytes == VegaLiteSpec.maxSourceBytes)
        #expect(table.limits.inlineRows == VegaLiteBudget.inlineRows)
        #expect(table.limits.csvBytes == VegaLiteBudget.csvBytes)
        #expect(table.limits.jsonBytes == VegaLiteBudget.jsonBytes)
        #expect(table.limits.parsedRows == VegaLiteBudget.parsedRows)
        #expect(table.limits.engineRows == VegaEngine.maxRows)
        // The fences and embedded files that draw as linked tables and maps:
        // the `linked` rows of the format table, which `oppi render` reads too.
        // Binary linked formats (FIT) omit `fences` and embed by file only.
        struct Formats: Decodable {
            struct Row: Decodable { let id: String; let linked: Bool?; let fences: [String]? }
            let formats: [Row]
        }
        let formats = try JSONDecoder().decode(Formats.self, from: ProtocolFixtures.data("formats.json"))
        let linkedIDs = formats.formats.filter { $0.linked == true }.map(\.id)
        #expect(Set(linkedIDs) == Set(MarkdownDataKind.allCases.map(\.rawValue)))
        let allFences = formats.formats.flatMap { $0.fences ?? [] }
        #expect(Set(allFences) == Set(FileKindTable.rows.flatMap(\.fences)))
        // The checker prints these templates too: an agent reads the card's reason from it.
        #expect(table.reasons == VegaLiteReason.templates)

        // The parser draws every listed mark and transform, and refuses what is not listed.
        for mark in table.marks {
            let encoding = table.compositeMarks.contains(mark) ? #", "encoding": {"y": {"field": "a", "type": "quantitative"}}"# : ""
            #expect(outsideReason(#"{"data": {"values": [{"a": 1}]}, "mark": "\#(mark)"\#(encoding)}"#) == nil, "\(mark)")
        }
        let transforms = [
            ("filter", #""datum.a > 0""#), ("calculate", #""datum.a", "as": "b""#),
            ("aggregate", #"[{"op": "sum", "field": "a", "as": "s"}]"#),
            ("joinaggregate", #"[{"op": "sum", "field": "a", "as": "s"}]"#),
            ("window", #"[{"op": "sum", "field": "a", "as": "s"}]"#),
            ("fold", #"["a"]"#), ("timeUnit", #""month", "field": "a", "as": "m""#),
            ("bin", #"true, "field": "a", "as": "b""#), ("regression", #""a", "on": "b""#), ("loess", #""a", "on": "b""#),
        ]
        #expect(Set(transforms.map(\.0)) == Set(table.transforms))
        for (transform, body) in transforms {
            #expect(outsideReason(#"{"data": {"values": []}, "transform": [{"\#(transform)": \#(body)}], "mark": "bar"}"#) == nil, "\(transform)")
        }
        for method in table.regressionMethods {
            #expect(outsideReason(#"{"data": {"values": []}, "transform": [{"regression": "a", "on": "b", "method": "\#(method)"}], "mark": "line"}"#) == nil, "\(method)")
        }
        for offset in table.stackOffsets {
            #expect(outsideReason(#"{"data": {"values": []}, "mark": "bar", "encoding": {"y": {"field": "a", "type": "quantitative", "stack": "\#(offset)"}}}"#) == nil, "\(offset)")
        }
        #expect(outsideReason(#"{"data": {"values": []}, "transform": [{"density": "a"}], "mark": "area"}"#)?.contains("density") == true)
    }

    @Test func blocksOutsideTheSubsetNameWhy() {
        #expect(outsideReason(#"{"vconcat": [{"hconcat": [{"mark": "bar"}]}]}"#) == "nests `hconcat` in a composed view")
        #expect(outsideReason(#"{"facet": {"field": "a"}, "spec": {"facet": {"field": "b"}, "spec": {"mark": "bar"}}}"#) == "nests `facet` in a composed view")
        #expect(outsideReason(#"{"facet": {"field": "a"}, "resolve": {"scale": {"color": "independent"}}, "spec": {"mark": "bar"}}"#) == "resolves `color` per panel")
        #expect(outsideReason(#"{"mark": "boxplot"}"#) == "uses the `boxplot` mark")
        #expect(outsideReason(#"{"mark": "bar", "encoding": {"color": {"field": "a", "bin": true}}}"#) == "bins the `color` channel")
        #expect(outsideReason(#"{"mark": "bar", "transform": [{"regression": "a", "on": "b", "params": true}]}"#) == "outputs regression parameters")
        #expect(outsideReason(#"{"mark": "arc", "encoding": {"radius": {"field": "m"}}}"#) == "uses the `radius` channel")
        #expect(outsideReason(#"{"data": {"values": [{"a": 1}]}, "mark": "bar", "encoding": {"x": {"field": "a", "type": "nominal"}, "xOffset": {"field": "a", "type": "quantitative"}}}"#)
            == "offsets `a` continuously; group by a nominal field")
        #expect(outsideReason(#"{"params": [{"name": "k", "bind": {"input": "range"}}], "mark": "bar"}"#) == "uses a variable param; only selections are drawn")
        #expect(outsideReason(#"{"data": {"url": "https://example.com/a.csv"}, "mark": "bar"}"#)?.contains("local file") == true)
        #expect(outsideReason(#"{"mark": "bar", "transform": [{"calculate": "random()", "as": "r"}]}"#) == "expression function random() is outside the subset")
        let inline = (0...VegaLiteBudget.inlineRows).map { #"{"a": \#($0)}"# }.joined(separator: ",")
        #expect(outsideReason(#"{"data": {"values": [\#(inline)]}, "mark": "bar"}"#)?.contains("inline rows") == true)
        #expect(outsideReason("{not json") == "invalid: the spec is not valid JSON")
    }

    @Test func parsesTitlesLayersAndSelections() throws {
        let spec = try VegaLiteSpec.parse("""
        {"title": {"text": "Mile splits", "subtitle": "Zones from Strava"}, "height": 170,
         "data": {"values": [{"lap": 1, "pace": 4.9}]},
         "encoding": {"x": {"field": "lap", "type": "ordinal"}},
         "layer": [
           {"params": [{"name": "lap", "select": {"type": "point", "fields": ["lap"]}}],
            "mark": {"type": "bar", "cornerRadiusEnd": 3},
            "encoding": {"y": {"field": "pace", "type": "quantitative"},
                         "opacity": {"condition": {"param": "lap", "empty": false, "value": 1}, "value": 0.3}}},
           {"mark": "text", "encoding": {"text": {"field": "pace"}}}
         ]}
        """)
        #expect(spec.title == "Mile splits")
        #expect(spec.subtitle == "Zones from Strava")
        #expect(spec.height == 170)
        let chart = try VegaLiteChart.prepare(spec, files: [:], deadline: VegaLiteDeadline())
        #expect(chart.layers.count == 2)
        // Layers inherit the parent's x.
        #expect(chart.layers.allSatisfy { $0.encoding[.x]?.field.field == "lap" })
        #expect(chart.layers[0].encoding[.opacity]?.conditions.first?.test == .param("lap", empty: false))
        // The param belongs to the layer that defines it.
        #expect(chart.layers[0].params.map(\.name) == ["lap"])
        #expect(chart.layers[1].params.isEmpty)
    }
}
