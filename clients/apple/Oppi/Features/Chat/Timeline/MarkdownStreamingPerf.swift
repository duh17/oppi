import Foundation
import os

/// Lightweight perf instrumentation for the streaming markdown incremental parse path.
///
/// Records:
/// - CommonMark parse duration (tail-only vs full)
/// - FlatSegment build duration
/// - Whether the tail-only path was taken (cache hit on prefix)
///
/// Integrates with Instruments via `OSSignposter` and logs slow paths via
/// `ClientLog.info`.  Deliberately separate from `ChatTimelinePerf` to
/// avoid coupling the markdown rendering subsystem to the timeline collection.
@MainActor
enum MarkdownStreamingPerf {

    // MARK: - Signposter

    private static let signposter = OSSignposter(
        subsystem: AppIdentifiers.subsystem,
        category: "MarkdownStreamingPerf"
    )

    // MARK: - Thresholds

    /// Parse + build combined above this threshold triggers a slow-path log.
    private static let slowThresholdMs = 5

    /// Cooldown between slow-path log emissions to avoid log floods.
    private static let cooldownNs: UInt64 = 2_000_000_000

    // MARK: - State

    private static var lastSlowLogNs: UInt64 = 0

    // MARK: - Public API

    static func timestampNs() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }

    /// Record a completed incremental parse cycle.
    ///
    /// - Parameters:
    ///   - parseDurationNs: Wall-clock nanoseconds spent in `parseCommonMark`.
    ///   - buildDurationNs: Wall-clock nanoseconds spent in `FlatSegment.build`.
    ///   - lineCount: Number of lines in the parsed region (whole document for a
    ///     full parse, the open tail otherwise). Evaluated at most once, and only
    ///     when a recording or the slow-path log actually reads it: counting a
    ///     full document is O(answer).
    ///   - isTailOnly: `true` when only the tail (last block) was re-parsed.
    ///   - isStreaming: `true` when called from the streaming path.
    static func record(
        parseDurationNs: UInt64,
        buildDurationNs: UInt64,
        lineCount: @autoclosure () -> Int,
        isTailOnly: Bool,
        isStreaming: Bool
    ) {
        var resolvedLineCount: Int?
        if signposter.isEnabled {
            let lines = lineCount()
            resolvedLineCount = lines
            signposter.emitEvent(
                "markdown.parse",
                "\(isTailOnly ? "tail" : "full") lines=\(lines)"
            )
        }

        let parseMs = Int(parseDurationNs / 1_000_000)
        let buildMs = Int(buildDurationNs / 1_000_000)
        let totalMs = parseMs + buildMs

        guard totalMs >= slowThresholdMs else { return }
        guard shouldEmitSlowLog() else { return }

        ClientLog.info(
            "MarkdownPerf",
            "Slow markdown parse",
            metadata: [
                "parseMs": String(parseMs),
                "buildMs": String(buildMs),
                "lineCount": String(resolvedLineCount ?? lineCount()),
                "tailOnly": isTailOnly ? "1" : "0",
                "streaming": isStreaming ? "1" : "0",
            ]
        )
    }

    // MARK: - Full Cycle (parse + build + view apply)

    /// Surface identifier for distinguishing markdown rendering contexts.
    enum Surface: String, Sendable {
        case fullScreenThinking = "fullscreen.thinking"
        case fullScreenMarkdown = "fullscreen.markdown"
        case inlineAssistant = "inline.assistant"
        case toolExpanded = "tool.expanded"
    }

    /// Record a complete streaming markdown render cycle including view apply.
    ///
    /// This captures the full main-thread cost: CommonMark parse + FlatSegment
    /// build + UIKit view manipulation (segment applier). The `surface` tag
    /// lets us compare full-screen (no collection view) vs inline (cell height
    /// invalidation) vs tool (fixed viewport) costs. `change` says whether the
    /// cycle grew the open block in place or built views, and `tail` what block
    /// the markdown ends in (`tail(of:)`): an append costs what the new text
    /// costs, a block build what the block does.
    static func recordFullCycle(
        totalNs: UInt64,
        segmentCount: Int,
        isStreaming: Bool,
        surface: Surface,
        change: TelemetryTag.Change,
        tail: TelemetryTag.Tail
    ) {
        signposter.emitEvent(
            "markdown.fullCycle",
            "\(surface.rawValue) segs=\(segmentCount)"
        )

        let totalMs = Int(totalNs / 1_000_000)

        // Streaming cycles only; the catalog emit policy drops the noise floor.
        if isStreaming {
            Telemetry.record(
                AppMarkdownStreaming(
                    durationMs: Double(totalMs),
                    segments: segmentCount,
                    surface: surface.rawValue,
                    change: change,
                    tail: tail
                )
            )
        }

        guard totalMs >= slowThresholdMs else { return }
        guard shouldEmitSlowLog() else { return }

        ClientLog.info(
            "MarkdownPerf",
            "Slow markdown full cycle",
            metadata: [
                "totalMs": String(totalMs),
                "segments": String(segmentCount),
                "streaming": isStreaming ? "1" : "0",
                "surface": surface.rawValue,
            ]
        )
    }

    /// The block markdown ends in, as `app.markdown_streaming` tags it: a fenced
    /// block (code, a chart, a diagram, a map, data, math, a layout row), a
    /// table, or prose, which media and rules come from.
    static func tail(of segments: [FlatSegment]) -> TelemetryTag.Tail {
        switch segments.last {
        case .table:
            .table
        case .codeBlock, .mermaidDiagram, .vegaLiteChart, .geoJSONMap, .dataTable, .latexBlock, .layout:
            .fence
        case .text, .thematicBreak, .image, .video, .audio, .usdz, .liveStream, .page, nil:
            .text
        }
    }

    // MARK: - Helpers

    private static func shouldEmitSlowLog() -> Bool {
        let now = DispatchTime.now().uptimeNanoseconds
        guard now &- lastSlowLogNs >= cooldownNs else { return false }
        lastSlowLogNs = now
        return true
    }
}
