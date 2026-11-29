import Foundation
import Testing
@testable import Oppi

/// `::: {.stats}` draws its tables' rows as headline stats.
@Suite("Live document stats")
struct LiveDocumentStatsTests {
    private func segments(_ markdown: String) -> [FlatSegment] {
        FlatSegment.build(from: parseCommonMark(markdown), themeID: .dark, serverID: "s1", workspaceID: "w1")
    }

    @Test func aStatsDivDrawsItsTablesAsStats() throws {
        let built = segments("""
            ::: {.stats}
            ![](datasource:metrics/now.csv)

            ```csv
            key,value
            CPU,14%
            ```
            :::

            ![](datasource:metrics/now.csv)

            ```csv
            key,value
            CPU,14%
            ```
            """)
        guard built.count == 4,
              case .dataTable(let embedded) = built[0],
              case .dataTable(.statsFence(.csv, let code)) = built[1],
              case .dataTable(let outside) = built[2],
              case .codeBlock = built[3] else {
            Issue.record("expected two stats blocks, a table and a code block, got \(built)")
            return
        }
        #expect(embedded.drawsStats)
        #expect(code.contains("CPU,14%"))
        // Outside the div the same embed is a table, and a csv fence no chart links stays code.
        #expect(!outside.drawsStats)
        // The bare class spells the same div.
        guard case .dataTable(let bare)? = segments("::: stats\n![](./now.csv)\n:::\n").first else {
            Issue.record("`::: stats` is a stats div")
            return
        }
        #expect(bare.drawsStats)
    }

    @Test func aLiveDivMarksItsEmbeddedTablesAndMapsLive() {
        let built = segments("""
            ::: {.live}
            ![](datasource:metrics/now.csv)

            ![](datasource:example/places.geojson)
            :::

            ::: {.stats .live}
            ![](datasource:metrics/now.csv)
            :::

            ![](datasource:metrics/now.csv)
            """)
        guard built.count == 4,
              case .dataTable(.file(let table)) = built[0],
              case .geoJSONMap(.file(let map)) = built[1],
              case .dataTable(.file(let stats)) = built[2],
              case .dataTable(.file(let outside)) = built[3] else {
            Issue.record("expected a table, a map, stats and a table, got \(built)")
            return
        }
        #expect(table.isLive && table.style == .table)
        #expect(map.isLive)
        #expect(stats.isLive && stats.style == .stats)
        #expect(!outside.isLive)
    }

    @Test func statsReadTheirColumnsByNameElseTheFirstTwo() {
        let named = VegaLiteTable(
            fields: ["tone", "detail", "value", "key"],
            rows: [
                [.string("warning"), .string("of 512 GB"), .string("490 GB"), .string("Memory")],
                [.string("loud"), .string(""), .string("3%"), .string("CPU")],
            ]
        )
        #expect(LiveDocumentStats(table: named).stats == [
            .init(key: "Memory", value: "490 GB", detail: "of 512 GB", tone: .warning),
            .init(key: "CPU", value: "3%", detail: "", tone: .neutral),
        ])
        let plain = VegaLiteTable(fields: ["name", "count"], rows: [[.string("Sessions"), .string("4")]])
        #expect(LiveDocumentStats(table: plain).stats == [.init(key: "Sessions", value: "4", detail: "", tone: .neutral)])
    }
}
