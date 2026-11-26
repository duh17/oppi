import CoreGraphics
import Foundation
import Testing
@testable import Oppi

/// The native renderer against the official engine. Each case of
/// `Fixtures/vega-lite-parity.json` holds a spec and every data mark the
/// bundled Vega and Vega-Lite drew for it (`scripts/vega-lite/parity-goldens.ts`
/// writes it; run it again when a case or the engine changes). Here the spec
/// is laid out natively on the same rows: every mark's fields must match the
/// engine's (bin boundaries and counts, fitted and smoothed points, error
/// extents, stacked shares, facet panels), and for cases that ask, each bar's,
/// tick's and point's box within its plot must too.
@Suite("Vega-Lite parity with the bundled engine")
struct VegaLiteParityTests {
    struct Golden: Decodable, Sendable {
        let data: [String: String]
        let cases: [Case]
    }

    struct Case: Decodable, Sendable {
        let name: String
        /// The spec as written: Vega-Lite names derived fields in its key order.
        let source: String
        let fields: [String]
        let geometry: Bool
        let marks: [Mark]
    }

    struct Mark: Decodable, Sendable {
        let type: String
        let panel: String
        let datum: [String: Scalar]
        let box: [Double]?
    }

    enum Scalar: Decodable, Sendable, Equatable {
        case number(Double)
        case string(String)
        case null

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if container.decodeNil() {
                self = .null
            } else if let number = try? container.decode(Double.self) {
                self = .number(number)
            } else {
                self = .string(try container.decode(String.self))
            }
        }

        init(_ value: VegaLiteValue) {
            switch value {
            case .number(let n): self = n.isFinite ? .number(n) : .null
            case .string(let text): self = .string(text)
            default: self = .null
            }
        }

        /// A sort key that ignores the last digits two computations may differ in.
        var key: String {
            switch self {
            case .number(let n): String(format: "%.6g", n)
            case .string(let text): text
            case .null: "null"
            }
        }

        func matches(_ other: Self) -> Bool {
            guard case .number(let a) = self, case .number(let b) = other else { return self == other }
            return abs(a - b) <= 1e-9 * max(1, abs(a), abs(b))
        }
    }

    private static let golden: Golden? = {
        guard let url = try? TestFixtures.url("vega-lite-parity.json"), let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Golden.self, from: data)
    }()

    static let caseNames: [String] = golden?.cases.map(\.name) ?? ["the golden file did not load"]

    /// The golden rows, typed as the generator types them for the engine:
    /// a number-like cell is a number, anything else text.
    private static func table(_ csv: String) -> VegaLiteTable {
        var lines = csv.split(separator: "\n").map { $0.split(separator: ",", omittingEmptySubsequences: false).map(String.init) }
        let fields = lines.removeFirst()
        return VegaLiteTable(fields: fields, rows: lines.map { cells in
            cells.map { cell in Double(cell).map { .number($0) } ?? .string(cell) }
        })
    }

    /// The case's spec, its named data read from `table` instead.
    private static func chart(_ item: Case, golden: Golden) throws -> VegaLiteChart {
        var spec = try VegaLiteSpec.parse(item.source)
        spec.root.data = .table(table(try #require(golden.data["workouts"])))
        return try VegaLiteChart.prepare(spec, files: [:], deadline: VegaLiteDeadline(seconds: 10))
    }

    /// A native mark: its golden type, panel, fields, and box normalized to its plot.
    private struct Drawn {
        let type: String
        let panel: String
        let datum: [String: Scalar]
        let box: [Double]?
        var key: String { ([type, panel] + datum.keys.sorted().map { "\($0)=\(datum[$0]?.key ?? "")" }).joined(separator: "|") }
    }

    private static func drawn(_ chart: VegaLiteChart, fields: [String]) -> [Drawn] {
        let layout = VegaLiteRenderer().layout(.native(chart), configuration: RenderConfiguration(
            fontSize: 14, maxWidth: 360, theme: .fallback, displayMode: .document
        ))
        let interaction = layout.interaction
        var marks: [Drawn] = []
        for (index, layer) in chart.layers.enumerated() {
            let type = switch layer.mark.type {
            case .bar, .rect, .tick: "rect"
            case .point, .circle, .square: "symbol"
            case .line: "line"
            case .area: "area"
            case .rule: "rule"
            default: "other"
            }
            let panel = chart.panels.isEmpty ? "" : (chart.panels[layer.panel].title ?? "#\(layer.panel)")
            var targets: [Int: VegaLiteHitIndex.Target] = [:]
            for target in interaction.indexes[index]?.targets ?? [] { targets[target.row] = target }
            let plot = interaction.plot(layer: index)
            func normalized(_ point: CGPoint) -> [Double] {
                [Double((point.x - plot.minX) / plot.width), Double((point.y - plot.minY) / plot.height)]
            }
            for (r, row) in layer.table.rows.enumerated() {
                var datum: [String: Scalar] = [:]
                for field in fields where layer.table.column(field) != nil { datum[field] = Scalar(layer.table.value(row, field)) }
                guard !datum.isEmpty else { continue }
                var box: [Double]?
                if let target = targets[r] {
                    if let rect = target.rect {
                        box = normalized(CGPoint(x: rect.minX, y: rect.minY)) + normalized(CGPoint(x: rect.maxX, y: rect.maxY))
                    } else {
                        box = normalized(target.point)
                    }
                }
                marks.append(Drawn(type: type, panel: panel, datum: datum, box: box))
            }
        }
        return marks
    }

    @Test("native marks match the engine's", arguments: caseNames)
    func nativeMatchesEngine(_ name: String) throws {
        let golden = try #require(Self.golden, "Fixtures/vega-lite-parity.json is in the test bundle")
        let item = try #require(golden.cases.first { $0.name == name })
        let chart = try Self.chart(item, golden: golden)
        let native = Self.drawn(chart, fields: item.fields).sorted { $0.key < $1.key }
        let engine = item.marks.map { Drawn(type: $0.type, panel: $0.panel, datum: $0.datum, box: $0.box) }.sorted { $0.key < $1.key }
        #expect(native.count == engine.count, "\(name): \(native.count) native marks, \(engine.count) from the engine")
        var boxes = 0
        for (mine, theirs) in zip(native, engine) {
            #expect(mine.type == theirs.type && mine.panel == theirs.panel, "\(name): \(mine.key) against \(theirs.key)")
            #expect(Set(mine.datum.keys) == Set(theirs.datum.keys), "\(name): fields \(mine.key) against \(theirs.key)")
            for (field, value) in theirs.datum {
                #expect(mine.datum[field]?.matches(value) == true, "\(name): \(field) is \(String(describing: mine.datum[field])), the engine's \(value)")
            }
            guard item.geometry, let ours = mine.box, let reference = theirs.box, ours.count == reference.count else { continue }
            boxes += 1
            // Within 2% of the plot: padding and 1 pt bin spacing differ in points, not in place.
            let off = zip(ours, reference).map { abs($0 - $1) }.max() ?? 0
            #expect(off < 0.02, "\(name): \(mine.key) at \(ours), the engine's \(reference)")
        }
        if item.geometry { #expect(boxes * 2 >= engine.count, "\(name): compared \(boxes) of \(engine.count) boxes") }
    }
}
