import CoreGraphics
import CoreText
import Foundation

/// Renders `MermaidDiagram` flowcharts using Sugiyama layout + Core Graphics.
///
/// Conforms to `GraphicalDocumentRenderer`. Sequence diagrams return a
/// placeholder — only flowcharts are supported in this phase.
///
/// Pipeline: measure text → build layout input → Sugiyama → route edges, then
/// narrower variants only if that overflows `maxWidth` (`layoutFlowchart`), then
/// a draw plan for the chosen layout so drawing only paints.
///
/// Thread safety: all methods are `nonisolated`. The draw closure captures only
/// value types and the pre-laid-out result. `CGContext` is not thread-safe itself
/// — callers must ensure the context is only used from one thread at a time
/// (which UIView.draw / NSView.draw guarantees).
struct MermaidFlowchartRenderer: GraphicalDocumentRenderer, Sendable {
    typealias Document = MermaidDiagram

    /// How far a layout pass departs from the natural spacing and wrapping to
    /// fit `maxWidth`. Natural unless `layoutFlowchart` is fitting a diagram.
    private struct FlowFit: Sendable {
        /// Half the sibling gaps and slimmer subgraph padding.
        var tight = false
        /// Three quarters of the rank gaps. Only for a root that runs across,
        /// the one case where rank gaps add width.
        var tightRanks = false
        /// Wrap node and edge labels to about 100pt instead of about 160pt.
        var narrowLabels = false
    }

    private var fit = FlowFit()

    /// Below this width a left-to-right diagram that does not fit is turned to
    /// run top to bottom. Wider surfaces keep the author's direction.
    static let directionBreakpoint: CGFloat = 640

    /// Laid-out flowchart ready for drawing.
    struct FlowchartLayout: Sendable {
        let graphResult: GraphLayoutResult
        let flowchart: FlowchartDiagram
        /// Final cluster frames after compound layout. Top-level subgraphs are
        /// laid out as graph units so these frames never overlap sibling units.
        let subgraphFrames: [String: CGRect]
        let nodeLabels: [String: String]       // id → display label
        let nodeShapes: [String: FlowNodeShape] // id → shape
        let edgeLabels: [String: String]       // edge key → label
        let edgeStyles: [String: FlowEdgeStyle] // edge key → style
        let edgeIds: [String: String]          // edge key → edge id
        let edgeKeys: [String]                 // edge path index → edge key
        let edgeStyleDirectives: [String: [String: String]] // edge key → css props
        let edgeEndpointSubgraphs: [String: FlowEdgeEndpointSubgraphs] // edge key → original subgraph endpoints
        let classDefs: [String: [String: String]]
        let styleDirectives: [String: [String: String]] // nodeId → css props
        let fontSize: CGFloat
        let theme: RenderTheme
        let isPlaceholder: Bool
        let placeholderText: String?
        /// Custom draw block for non-flowchart diagram types (sequence, gantt, mindmap).
        /// When set, `draw()` calls this instead of the flowchart drawing logic.
        let customDraw: (@Sendable (CGContext, CGPoint) -> Void)?
        /// Total size for custom-drawn diagrams.
        let customSize: CGSize?
        /// Layout-space hit regions. Empty for families that do not emit selection geometry.
        var semanticRegions: [SemanticRegion] = []
        /// Flowchart/state drawing resolved once after fitting: colors, shape
        /// paths, label placement, and CoreText lines. `draw` then issues only
        /// Core Graphics calls. Nil for custom-drawn families and placeholders.
        var drawPlan: FlowDrawPlan?

        /// Shared bag for dedicated renderers (pie, xy, gitGraph, …).
        static func custom(
            size: CGSize,
            nodePositions: [String: CGRect] = [:],
            nodeLabels: [String: String] = [:],
            configuration: RenderConfiguration,
            edgePaths: [GraphLayoutEdgePath] = [],
            draw: @escaping @Sendable (CGContext, CGPoint) -> Void
        ) -> Self {
            custom(
                size: size,
                graphResult: GraphLayoutResult(
                    nodePositions: nodePositions, edgePaths: edgePaths, totalSize: size
                ),
                nodeLabels: nodeLabels,
                configuration: configuration,
                draw: draw
            )
        }

        /// Bag for a dedicated renderer that keeps its own graph layout result
        /// (class and ER node frames and edge paths).
        static func custom(
            size: CGSize,
            graphResult: GraphLayoutResult,
            nodeLabels: [String: String] = [:],
            configuration: RenderConfiguration,
            draw: @escaping @Sendable (CGContext, CGPoint) -> Void
        ) -> Self {
            Self(
                graphResult: graphResult,
                flowchart: .empty,
                subgraphFrames: [:],
                nodeLabels: nodeLabels,
                nodeShapes: [:],
                edgeLabels: [:],
                edgeStyles: [:],
                edgeIds: [:],
                edgeKeys: [],
                edgeStyleDirectives: [:],
                edgeEndpointSubgraphs: [:],
                classDefs: [:],
                styleDirectives: [:],
                fontSize: configuration.fontSize,
                theme: configuration.theme,
                isPlaceholder: false,
                placeholderText: nil,
                customDraw: draw,
                customSize: size
            )
        }
    }

    typealias LayoutResult = FlowchartLayout

    struct FlowEdgeEndpointSubgraphs: Sendable {
        let from: String?
        let to: String?
    }

    nonisolated func layout(
        _ document: MermaidDiagram,
        configuration: RenderConfiguration
    ) -> FlowchartLayout {
        switch document {
        case .flowchart(let flowchart):
            return layoutFlowchart(flowchart, configuration: configuration)
        case .sequence(let diagram):
            return MermaidSequenceRenderer.layout(diagram, configuration: configuration)
        case .gantt(let diagram):
            return MermaidGanttRenderer.layout(diagram, configuration: configuration)
        case .mindmap(let diagram):
            return MermaidMindmapRenderer.layout(diagram, configuration: configuration)
        case .state(let diagram):
            return layoutFlowchart(flowchart(from: diagram), configuration: configuration)
        case .pie, .xyChart, .quadrantChart:
            // Charts draw as Vega-Lite (`VegaLiteMermaidChart`); every app path
            // routes them there, so only a chart with nothing to draw lands here.
            let reason = document.chartIssue ?? "the chart draws natively"
            return placeholderLayout(text: reason.prefix(1).uppercased() + reason.dropFirst(), configuration: configuration)
        case .timeline(let diagram):
            return MermaidTimelineRenderer.layout(diagram, configuration: configuration)
        case .classDiagram(let diagram):
            return MermaidClassRenderer.layout(diagram, configuration: configuration)
        case .erDiagram(let diagram):
            return MermaidERRenderer.layout(diagram, configuration: configuration)
        case .gitGraph(let diagram):
            return MermaidGitGraphRenderer.layout(diagram, configuration: configuration)
        case .sankey(let diagram):
            return MermaidSankeyRenderer.layout(diagram, configuration: configuration)
        case .kanban(let diagram):
            return MermaidKanbanRenderer.layout(diagram, configuration: configuration)
        case .journey(let diagram):
            return MermaidJourneyRenderer.layout(diagram, configuration: configuration)
        case .unsupported(let type):
            return placeholderLayout(
                text: "Unsupported diagram type: \(type)",
                configuration: configuration
            )
        }
    }

    nonisolated private func flowchart(from diagram: StateDiagram) -> FlowchartDiagram {
        let compositeIds = Set(diagram.composites.flatMap(stateCompositeIds(in:)))
        var nodes = diagram.states
            .filter { !compositeIds.contains($0.id) }
            .map { state in
                FlowNode(id: state.id, label: state.label, shape: flowShape(for: state.kind))
            }
        var edges: [FlowEdge] = []
        var styleDirectives: [FlowStyleDirective] = []
        var terminalIndex = 0
        var extraStateIdsByComposite: [String: [String]] = [:]

        for state in diagram.states {
            var merged: [String: String] = [:]
            for className in state.classes {
                for (key, value) in diagram.classDefs[className] ?? [:] {
                    merged[key] = value
                }
            }
            if !merged.isEmpty {
                styleDirectives.append(FlowStyleDirective(nodeId: state.id, properties: merged))
            }
        }

        func nodeId(for endpoint: StateEndpoint, isSource: Bool, scopeId: String?) -> String {
            switch endpoint {
            case .state(let id):
                return id
            case .terminal:
                terminalIndex += 1
                let id = isSource ? "__state_start_\(terminalIndex)" : "__state_end_\(terminalIndex)"
                nodes.append(FlowNode(id: id, label: "", shape: isSource ? .circle : .doubleCircle))
                if let scopeId {
                    extraStateIdsByComposite[scopeId, default: []].append(id)
                }
                return id
            }
        }

        for transition in diagram.transitions {
            edges.append(FlowEdge(
                from: nodeId(for: transition.from, isSource: true, scopeId: transition.scopeId),
                to: nodeId(for: transition.to, isSource: false, scopeId: transition.scopeId),
                label: transition.label,
                style: .arrow
            ))
        }

        for (index, note) in diagram.notes.enumerated() {
            let noteId = "__state_note_\(index)"
            nodes.append(FlowNode(id: noteId, label: note.text, shape: .rectangle))
            edges.append(FlowEdge(from: note.stateId, to: noteId, label: nil, style: .dotted))
            styleDirectives.append(FlowStyleDirective(
                nodeId: noteId,
                properties: ["fill": "theme.accentYellow", "stroke": "theme.accentOrange"]
            ))
        }

        var classApplications: [String: [String]] = [:]
        for state in diagram.states where !state.classes.isEmpty {
            classApplications[state.id] = state.classes
        }
        return FlowchartDiagram(
            direction: diagram.direction,
            nodes: nodes,
            edges: edges,
            subgraphs: diagram.composites.map {
                flowSubgraph(
                    from: $0,
                    extraStateIdsByComposite: extraStateIdsByComposite,
                    compositeIds: compositeIds
                )
            },
            classDefs: diagram.classDefs,
            styleDirectives: styleDirectives,
            classApplications: classApplications
        )
    }

    nonisolated private func flowShape(for kind: StateNodeKind) -> FlowNodeShape {
        switch kind {
        case .normal: return .rounded
        case .choice: return .diamond
        case .fork, .join: return .rectangle
        }
    }

    nonisolated private func flowSubgraph(
        from composite: StateComposite,
        extraStateIdsByComposite: [String: [String]],
        compositeIds: Set<String>
    ) -> FlowSubgraph {
        let nodeIds = (composite.stateIds + (extraStateIdsByComposite[composite.id] ?? []))
            .filter { !compositeIds.contains($0) }
        return FlowSubgraph(
            id: composite.id,
            title: composite.label,
            direction: composite.direction,
            nodeIds: nodeIds,
            regionCount: composite.regions.count,
            subgraphs: composite.children.map {
                flowSubgraph(
                    from: $0,
                    extraStateIdsByComposite: extraStateIdsByComposite,
                    compositeIds: compositeIds
                )
            }
        )
    }

    nonisolated private func stateCompositeIds(in composite: StateComposite) -> [String] {
        [composite.id] + composite.children.flatMap(stateCompositeIds(in:))
    }

    nonisolated func draw(
        _ layout: FlowchartLayout,
        in ctx: CGContext,
        at origin: CGPoint
    ) {
        if let customDraw = layout.customDraw {
            customDraw(ctx, origin)
            return
        }
        if layout.isPlaceholder {
            drawPlaceholder(layout, in: ctx, at: origin)
            return
        }
        drawFlowchart(layout, in: ctx, at: origin)
    }

    nonisolated func boundingBox(_ layout: FlowchartLayout) -> CGSize {
        if let size = layout.customSize {
            return size
        }
        if layout.isPlaceholder {
            return CGSize(width: 300, height: 40)
        }
        let padding: CGFloat = flowchartOuterPadding
        let contentBounds = flowchartContentBounds(layout)
        return CGSize(
            width: contentBounds.width + padding * 2,
            height: contentBounds.height + padding * 2
        )
    }

    // MARK: - Fit to width

    /// Lays the diagram out at its natural size and, only when that is wider
    /// than `maxWidth`, tries variants ranked least change first:
    ///
    /// 1. Tighter node, rank, and subgraph spacing.
    /// 2. Tighter spacing plus narrower edge labels, and node text wrapped
    ///    down to its phone floor (`wrapFlowNodeLabel`).
    /// 3. Below `directionBreakpoint`, and only when the author's direction
    ///    still needs shrinking below reading size
    ///    (`bestFallsBelowReadingScale`),
    ///    turn a left-to-right root to run top to bottom, along with any
    ///    left-to-right subgraph that is too wide alone (other subgraph
    ///    directions stay as written), then the turned diagram with tighter
    ///    spacing, then with narrower labels too.
    ///
    /// `RenderFitChoice` keeps whichever needs the least scaling to fit the
    /// width; ties go to the smaller change. So a left-to-right diagram that
    /// reads in place, shrunk at most to `minimumReadingScale`, keeps its
    /// direction, and one that would show smaller turns whenever turning
    /// makes it narrower. The width is the chat bubble's (full screen reuses
    /// that layout), so a phone turns and a wider iPad bubble may keep the
    /// author's direction. Text always stays at `fontSize`.
    ///
    /// Each pass is a full layout on the caller's thread, so a variant is
    /// skipped when one already shows at full size or when a cheap lower
    /// bound on its width (`fitWidthFloor`, `spacingWidthFloor`) rules out
    /// beating the best. Smaller changes whose bound allows reading in place
    /// go first, so the turn sees the best of them; the rest are laid out
    /// after the turn, and only if they could still win.
    private func layoutFlowchart(
        _ flowchart: FlowchartDiagram,
        configuration: RenderConfiguration
    ) -> FlowchartLayout {
        let limit = configuration.maxWidth
        let natural = measured(layoutFlowchartPass(flowchart, configuration: configuration))
        var choice = RenderFitChoice(natural: natural, size: natural.size, configuration: configuration)
        guard choice.needsFit else { return finalized(natural) }

        // Tighter corridors can leave the router no clear lane. A variant that
        // drops an edge the natural layout drew is never used.
        func routedEdgeCount(_ layout: FlowchartLayout) -> Int {
            layout.graphResult.edgePaths.count(where: { $0.points.count >= 2 })
        }
        let naturalRoutedEdges = routedEdgeCount(natural.layout)
        /// Offers `layout` to the choice; returns its padded size.
        @discardableResult
        func consider(_ layout: FlowchartLayout, changeRank: Int) -> CGSize {
            let candidate = measured(layout)
            if routedEdgeCount(layout) >= naturalRoutedEdges {
                choice.consider(candidate, size: candidate.size, changeRank: changeRank)
            }
            return candidate.size
        }
        func runsAcross(_ direction: FlowDirection) -> Bool {
            direction == .LR || direction == .RL
        }

        var tight = self
        tight.fit.tight = true
        tight.fit.tightRanks = runsAcross(flowchart.direction)
        var narrow = tight
        narrow.fit.narrowLabels = true

        let naturalWidths = natural.layout.graphResult.nodePositions.mapValues(\.width)
        let widestNode = (naturalWidths.values.max() ?? 0) + flowchartOuterPadding * 2
        let tightFloor = max(
            tight.fitWidthFloor(natural.layout, nodeWidths: naturalWidths),
            tight.spacingWidthFloor(natural.layout, naturalWidth: natural.size.width, widestNode: widestNode)
        )
        let narrowLabels = narrow.rewrappedLabels(of: natural.layout)
        var narrowFloor = narrowLabels.map { narrow.fitWidthFloor(natural.layout, nodeWidths: $0.nodeWidths) }

        // Smaller changes that could read in place go first, so one that
        // does keeps the author's direction.
        let readableWidth = limit / RenderConfiguration.minimumReadingScale
        var tightWidth: CGFloat?
        var triedNarrow = false
        if tightFloor <= readableWidth, choice.canImprove(minimumWidth: tightFloor) {
            tightWidth = consider(tight.layoutFlowchartPass(flowchart, configuration: configuration), changeRank: 1).width
        }
        // Tight spacing that came out wider than natural re-packed parts into
        // fewer, wider rows. Narrower labels share that spacing and its
        // packing budget, so the narrow pass would re-pack the same way and
        // is skipped; `RenderFitChoice` would reject it as wider anyway.
        func narrowCanBeNarrower() -> Bool {
            (tightWidth ?? 0) <= natural.size.width + 0.5
        }
        // Across, width is the ranks side by side, so narrower labels can
        // shorten the tight layout by at most how much the labels shrank.
        func boundNarrowByTight() {
            guard let tightWidth, let narrowLabels, let floor = narrowFloor,
                  runsAcross(flowchart.direction) else { return }
            narrowFloor = max(floor, tightWidth - narrowLabels.totalShrink)
        }
        boundNarrowByTight()
        if let narrowFloor, narrowFloor <= readableWidth, narrowCanBeNarrower(),
           choice.canImprove(minimumWidth: narrowFloor) {
            consider(narrow.layoutFlowchartPass(flowchart, configuration: configuration), changeRank: 2)
            triedNarrow = true
        }

        if limit < Self.directionBreakpoint, choice.bestFallsBelowReadingScale,
           choice.canImprove(minimumWidth: widestNode),
           let turned = turnedFlowchart(flowchart, naturalFrames: natural.layout.subgraphFrames, limit: limit) {
            // Then tighter spacing, then narrower labels, each only while
            // the turned diagram still overflows the width.
            var turnedWidth = consider(layoutFlowchartPass(turned, configuration: configuration), changeRank: 3).width
            var tightTurned = self
            tightTurned.fit.tight = true
            tightTurned.fit.tightRanks = runsAcross(turned.direction)
            if turnedWidth > limit, choice.canImprove(minimumWidth: widestNode) {
                turnedWidth = consider(
                    tightTurned.layoutFlowchartPass(turned, configuration: configuration),
                    changeRank: 4
                ).width
            }
            var narrowTurned = tightTurned
            narrowTurned.fit.narrowLabels = true
            if turnedWidth > limit, let narrowLabels,
               choice.canImprove(minimumWidth: (narrowLabels.nodeWidths.values.max() ?? 0) + flowchartOuterPadding * 2) {
                consider(narrowTurned.layoutFlowchartPass(turned, configuration: configuration), changeRank: 5)
            }
        }

        // Then the smaller changes that cannot fit but could still show
        // larger than the best. Both keep the natural ranks.
        if tightWidth == nil, choice.canImprove(minimumWidth: tightFloor) {
            tightWidth = consider(tight.layoutFlowchartPass(flowchart, configuration: configuration), changeRank: 1).width
            boundNarrowByTight()
        }
        if !triedNarrow, let narrowFloor, narrowCanBeNarrower(),
           choice.canImprove(minimumWidth: narrowFloor) {
            consider(narrow.layoutFlowchartPass(flowchart, configuration: configuration), changeRank: 2)
        }
        return finalized(choice.best)
    }

    /// A laid-out candidate with its edge label placement and padded size,
    /// computed once and reused when it becomes the final layout.
    private struct MeasuredFlowchart {
        let layout: FlowchartLayout
        let labels: [Int: EdgeLabelLayout]
        let bounds: CGRect
        /// Same as `boundingBox(layout)`.
        let size: CGSize
    }

    private func measured(_ layout: FlowchartLayout) -> MeasuredFlowchart {
        let labels = edgeLabelLayouts(layout)
        let bounds = flowchartContentBounds(layout, labelLayouts: labels)
        return MeasuredFlowchart(
            layout: layout,
            labels: labels,
            bounds: bounds,
            size: CGSize(
                width: bounds.width + flowchartOuterPadding * 2,
                height: bounds.height + flowchartOuterPadding * 2
            )
        )
    }

    /// Labels under this renderer's wrapping: each node's width and how much
    /// narrower all labels got in total (nodes plus edge labels). Nil when
    /// that wrapping breaks no label differently from `layout` (a
    /// narrow-label pass would only repeat the tight pass).
    private func rewrappedLabels(
        of layout: FlowchartLayout
    ) -> (nodeWidths: [String: CGFloat], totalShrink: CGFloat)? {
        let font = CTFontCreateWithName("Helvetica" as CFString, layout.fontSize, nil)
        var rewraps = false
        var widths: [String: CGFloat] = [:]
        var shrink: CGFloat = 0
        for node in layout.flowchart.nodes {
            let label = node.isMarkdown
                ? node.label
                : wrapFlowNodeLabel(node.label, shape: node.shape, font: font, fontSize: layout.fontSize)
            if label != layout.nodeLabels[node.id] { rewraps = true }
            let textSize = MermaidTextUtils.measureText(label, font: font, fontSize: layout.fontSize, isMarkdown: node.isMarkdown)
            let size = padForShape(textSize, shape: node.shape, fontSize: layout.fontSize)
            widths[node.id] = size.width
            let natural = layout.graphResult.nodePositions[node.id]?.size ?? size
            shrink += max(0, natural.width - size.width)
        }
        let (labelFont, labelFontSize) = flowEdgeLabelFont(fontSize: layout.fontSize)
        for (index, edge) in layout.flowchart.edges.enumerated() {
            guard let label = edge.label, !label.isEmpty, index < layout.edgeKeys.count,
                  let current = layout.edgeLabels[layout.edgeKeys[index]] else { continue }
            let wrapped = wrapFlowEdgeLabel(label, fontSize: layout.fontSize)
            guard wrapped != current else { continue }
            rewraps = true
            shrink += max(0, MermaidTextUtils.measureText(current, font: labelFont, fontSize: labelFontSize).width
                - MermaidTextUtils.measureText(wrapped, font: labelFont, fontSize: labelFontSize).width)
        }
        return rewraps ? (widths, shrink) : nil
    }

    /// A lower bound on the padded width of `natural` laid out again with
    /// this renderer's tighter spacing and the same labels. Tightening only
    /// scales the space between nodes: rank gaps by `rankGapScale` across,
    /// sibling gaps by `siblingGapScale` where they run across (a top-down
    /// root or subgraph), and subgraph side padding. Node widths and the
    /// outer padding stay, and at least the widest node lies on any span.
    private func spacingWidthFloor(_ natural: FlowchartLayout, naturalWidth: CGFloat, widestNode: CGFloat) -> CGFloat {
        let fontSize = natural.fontSize
        var naturalSpacing = self
        naturalSpacing.fit = FlowFit()
        func directions(_ subgraph: FlowSubgraph) -> [FlowDirection?] {
            [subgraph.direction] + subgraph.subgraphs.flatMap(directions)
        }
        let subgraphDirections = natural.flowchart.subgraphs.flatMap(directions)
        let runsAcross = { (direction: FlowDirection?) in direction == .LR || direction == .RL }
        let allAcross = runsAcross(natural.flowchart.direction)
            && subgraphDirections.allSatisfy { $0 == nil || runsAcross($0) }
        let gapScale = allAcross ? rankGapScale : min(rankGapScale, siblingGapScale)
        let sidePadding = naturalSpacing.subgraphHorizontalPadding(fontSize: fontSize)
        let padScale = subgraphHorizontalPadding(fontSize: fontSize) / max(sidePadding, 1)
        // `widestNode` already includes the outer padding.
        let flexible = max(0, naturalWidth - widestNode)
        let padding = min(flexible, CGFloat(subgraphDirections.count) * 2 * sidePadding)
        return widestNode + gapScale * (flexible - padding) + padScale * padding
    }

    /// A lower bound on the padded width of a variant of `natural` that keeps
    /// its direction and ranks, with nodes `nodeWidths` wide and this
    /// renderer's spacing. Spacing and wrapping never change ranks, which
    /// come from the graph alone. A left-to-right root without subgraphs is
    /// at least its ranks side by side (each as wide as its widest node)
    /// with the base rank gap between them; anything else is at least its
    /// widest node.
    private func fitWidthFloor(_ natural: FlowchartLayout, nodeWidths: [String: CGFloat]) -> CGFloat {
        let padding = flowchartOuterPadding * 2
        let widest = (nodeWidths.values.max() ?? 0) + padding
        let direction = natural.flowchart.direction
        guard direction == .LR || direction == .RL, natural.flowchart.subgraphs.isEmpty else { return widest }
        // Nodes of one rank share a column, so their natural x extents
        // overlap; distinct ranks are separated by a rank gap.
        let columns = natural.graphResult.nodePositions
            .map { (id: $0.key, minX: $0.value.minX, maxX: $0.value.maxX) }
            .sorted { $0.minX < $1.minX }
        var ranks = 0
        var total: CGFloat = 0
        var columnMaxX = -CGFloat.infinity
        var columnWidest: CGFloat = 0
        for node in columns {
            if node.minX >= columnMaxX {
                total += columnWidest
                ranks += 1
                columnWidest = 0
            }
            columnMaxX = max(columnMaxX, node.maxX)
            columnWidest = max(columnWidest, nodeWidths[node.id] ?? 0)
        }
        total += columnWidest
        let gaps = CGFloat(max(ranks - 1, 0)) * flowRankGap(fontSize: natural.fontSize)
        return max(widest, total + gaps + padding)
    }

    /// The diagram turned to run top to bottom: a left-to-right root, and any
    /// left-to-right subgraph whose natural frame alone is wider than the
    /// room. Nil when nothing would turn.
    private func turnedFlowchart(
        _ flowchart: FlowchartDiagram,
        naturalFrames: [String: CGRect],
        limit: CGFloat
    ) -> FlowchartDiagram? {
        func runsAcross(_ direction: FlowDirection?) -> Bool {
            direction == .LR || direction == .RL
        }
        let room = limit - flowchartOuterPadding * 2
        var turnsSubgraph = false
        func turned(_ subgraph: FlowSubgraph) -> FlowSubgraph {
            var direction = subgraph.direction
            if runsAcross(direction), (naturalFrames[subgraph.id]?.width ?? 0) > room {
                direction = .TB
                turnsSubgraph = true
            }
            return FlowSubgraph(
                id: subgraph.id,
                title: subgraph.title,
                direction: direction,
                nodeIds: subgraph.nodeIds,
                regionCount: subgraph.regionCount,
                subgraphs: subgraph.subgraphs.map(turned),
                isMarkdown: subgraph.isMarkdown
            )
        }
        let subgraphs = flowchart.subgraphs.map(turned)
        let turnsRoot = runsAcross(flowchart.direction)
        guard turnsRoot || turnsSubgraph else { return nil }
        return FlowchartDiagram(
            direction: turnsRoot ? .TB : flowchart.direction,
            nodes: flowchart.nodes,
            edges: flowchart.edges,
            subgraphs: subgraphs,
            classDefs: flowchart.classDefs,
            styleDirectives: flowchart.styleDirectives,
            classApplications: flowchart.classApplications
        )
    }

    /// Hit regions and the draw plan, built once for the chosen layout only.
    private func finalized(_ candidate: MeasuredFlowchart) -> FlowchartLayout {
        var layout = candidate.layout
        layout.semanticRegions = semanticRegions(
            for: layout,
            contentBounds: candidate.bounds,
            labelLayouts: candidate.labels
        )
        layout.drawPlan = makeDrawPlan(layout, contentBounds: candidate.bounds, labelLayouts: candidate.labels)
        return layout
    }

    // MARK: - Flowchart layout

    private func layoutFlowchartPass(
        _ flowchart: FlowchartDiagram,
        configuration: RenderConfiguration
    ) -> FlowchartLayout {
        let fontSize = configuration.fontSize

        // Build display labels and shapes. Plain labels wrap so one sentence
        // does not become a canvas-wide box; markdown keeps its own lines.
        let font = CTFontCreateWithName("Helvetica" as CFString, fontSize, nil)
        var nodeLabels: [String: String] = [:]
        var nodeShapes: [String: FlowNodeShape] = [:]
        for node in flowchart.nodes {
            nodeLabels[node.id] = node.isMarkdown
                ? node.label
                : wrapFlowNodeLabel(node.label, shape: node.shape, font: font, fontSize: fontSize)
            nodeShapes[node.id] = node.shape
        }

        // Measure node sizes.
        var layoutNodes: [GraphLayoutNode] = []
        for node in flowchart.nodes {
            let textSize = MermaidTextUtils.measureText(
                nodeLabels[node.id] ?? node.label,
                font: font,
                fontSize: fontSize,
                isMarkdown: node.isMarkdown
            )
            let paddedSize = padForShape(textSize, shape: node.shape, fontSize: fontSize)
            layoutNodes.append(GraphLayoutNode(id: node.id, size: paddedSize))
        }

        // Build edges. Mermaid allows edges to use subgraph IDs; the layout
        // engine only knows concrete nodes, so use a representative member node
        // as the layout anchor and draw the visible endpoint at the subgraph frame.
        let subgraphAnchors = makeSubgraphAnchors(flowchart.subgraphs, edges: flowchart.edges)
        let layoutEdgeSpecs = flowchart.edges.map { edge in
            resolvedLayoutEdgeSpec(edge, anchors: subgraphAnchors)
        }

        // Map direction.
        let direction = flowchart.direction.graphLayoutDirection

        // Wrap first so reserved rank/sibling space matches the strings we store.
        var wrappedEdgeLabels: [Int: String] = [:]
        var labeledEnds: [(from: String, to: String, label: String)] = []
        for (index, pair) in zip(flowchart.edges, layoutEdgeSpecs).enumerated() {
            let (edge, spec) = pair
            guard let label = edge.label, !label.isEmpty else { continue }
            let wrapped = wrapFlowEdgeLabel(label, fontSize: fontSize)
            wrappedEdgeLabels[index] = wrapped
            labeledEnds.append((spec.from, spec.to, wrapped))
        }
        let layoutEdges = flowLayoutEdges(
            layoutEdgeSpecs,
            wrappedLabels: wrappedEdgeLabels,
            direction: direction,
            fontSize: fontSize
        )
        let reservedRank = reservedRankLabelSpace(
            labels: labeledEnds.map(\.label),
            direction: direction,
            fontSize: fontSize
        )
        let reservedSibling = reservedSiblingLabelSpace(
            labeledEnds,
            direction: direction,
            fontSize: fontSize
        )

        func positioned(
            _ chart: FlowchartDiagram,
            _ nodes: [GraphLayoutNode],
            _ edges: [GraphLayoutEdge]
        ) -> GraphLayoutResult {
            if chart.subgraphs.isEmpty {
                return SugiyamaLayout.layout(GraphLayoutInput(
                    nodes: nodes,
                    edges: edges,
                    direction: direction,
                    nodeSpacing: flowNodeGap(fontSize: fontSize) + reservedSibling,
                    rankSpacing: flowRankGap(fontSize: fontSize)
                ))
            }
            // A flat node layout followed by drawing cluster bounds causes large
            // subgraphs to overlap each other and unrelated nodes. Mermaid's
            // compound layout treats clusters as first-class graph units. Do the
            // same here: lay out each cluster internally, then lay out the
            // top-level clusters and ungrouped nodes as a second graph.
            return compoundGraphResult(
                flowchart: chart,
                layoutNodes: nodes,
                layoutEdges: edges,
                direction: direction,
                fontSize: fontSize,
                maxWidth: configuration.maxWidth,
                reservedSibling: reservedSibling,
                reservedRank: reservedRank
            )
        }

        let positionedGraphResult = shelfPackedComponents(
            flowchart: flowchart,
            layoutNodes: layoutNodes,
            layoutEdges: layoutEdges,
            layoutEdgeSpecs: layoutEdgeSpecs,
            direction: direction,
            fontSize: fontSize,
            maxWidth: configuration.maxWidth,
            layout: positioned
        )
        let subgraphFrames = makeSubgraphFrameMap(
            flowchart.subgraphs,
            positions: positionedGraphResult.nodePositions,
            fontSize: fontSize
        )
        let routedEdgePaths = routeEdgesRespectingSubgraphDirections(
            layoutEdges,
            positions: positionedGraphResult.nodePositions,
            flowchart: flowchart,
            rootDirection: direction,
            subgraphFrames: subgraphFrames,
            fontSize: fontSize
        )
        let finalEdgePaths = zip(routedEdgePaths, layoutEdgeSpecs).map { path, spec in
            edgePathAdjustedForSubgraphEndpoints(
                path,
                spec: spec,
                subgraphFrames: subgraphFrames
            )
        }
        let graphResult = GraphLayoutResult(
            nodePositions: positionedGraphResult.nodePositions,
            edgePaths: finalEdgePaths,
            totalSize: positionedGraphResult.totalSize
        )

        // Build edge metadata maps keyed by concrete edge instances. Keep
        // base `from->to` aliases for existing single-edge callers/tests, but
        // drawing uses edgeKeys so parallel edges do not overwrite each other.
        var edgeLabels: [String: String] = [:]
        var edgeStyles: [String: FlowEdgeStyle] = [:]
        var edgeIds: [String: String] = [:]
        var edgeKeys: [String] = []
        var edgeEndpointSubgraphs: [String: FlowEdgeEndpointSubgraphs] = [:]
        for (index, pair) in zip(flowchart.edges, layoutEdgeSpecs).enumerated() {
            let (edge, spec) = pair
            let baseKey = "\(spec.from)->\(spec.to)"
            let key = uniqueEdgeKey(baseKey, index: index)
            edgeKeys.append(key)
            if let label = wrappedEdgeLabels[index] {
                edgeLabels[key] = label
                edgeLabels[baseKey] = edgeLabels[baseKey] ?? label
            }
            edgeStyles[key] = edge.style
            edgeStyles[baseKey] = edgeStyles[baseKey] ?? edge.style
            if let id = edge.id {
                edgeIds[key] = id
                edgeIds[baseKey] = edgeIds[baseKey] ?? id
            }
            if spec.fromSubgraph != nil || spec.toSubgraph != nil {
                let endpoints = FlowEdgeEndpointSubgraphs(
                    from: spec.fromSubgraph,
                    to: spec.toSubgraph
                )
                edgeEndpointSubgraphs[key] = endpoints
                edgeEndpointSubgraphs[baseKey] = edgeEndpointSubgraphs[baseKey] ?? endpoints
            }
        }

        // Build style map. Mermaid classDef/class styles apply first;
        // explicit `style` directives override class properties.
        var styleMap: [String: [String: String]] = [:]
        for node in flowchart.nodes {
            var merged: [String: String] = [:]
            if let defaultClass = flowchart.classDefs["default"] {
                mergeStyle(defaultClass, into: &merged)
            }
            for className in flowchart.classApplications[node.id] ?? [] {
                if let classStyle = flowchart.classDefs[className] {
                    mergeStyle(classStyle, into: &merged)
                }
            }
            if !merged.isEmpty {
                styleMap[node.id] = merged
            }
        }
        var styleById: [String: [String: String]] = [:]
        for (id, classNames) in flowchart.classApplications {
            var merged: [String: String] = [:]
            if let defaultClass = flowchart.classDefs["default"] {
                mergeStyle(defaultClass, into: &merged)
            }
            for className in classNames {
                if let classStyle = flowchart.classDefs[className] {
                    mergeStyle(classStyle, into: &merged)
                }
            }
            if !merged.isEmpty {
                styleById[id] = merged
            }
        }
        for directive in flowchart.styleDirectives {
            var merged = styleById[directive.nodeId] ?? [:]
            mergeStyle(directive.properties, into: &merged)
            styleById[directive.nodeId] = merged
        }
        for node in flowchart.nodes {
            if let nodeStyle = styleById[node.id] {
                styleMap[node.id] = nodeStyle
            }
        }
        for subgraphId in flowchart.subgraphs.flatMap(allSubgraphIds(in:)) {
            if let subgraphStyle = styleById[subgraphId] {
                styleMap[subgraphId] = subgraphStyle
            }
        }

        var edgeStyleMap: [String: [String: String]] = [:]
        for (key, id) in edgeIds {
            if let edgeStyle = styleById[id] {
                edgeStyleMap[key] = edgeStyle
            }
        }

        return FlowchartLayout(
            graphResult: graphResult,
            flowchart: flowchart,
            subgraphFrames: subgraphFrames,
            nodeLabels: nodeLabels,
            nodeShapes: nodeShapes,
            edgeLabels: edgeLabels,
            edgeStyles: edgeStyles,
            edgeIds: edgeIds,
            edgeKeys: edgeKeys,
            edgeStyleDirectives: edgeStyleMap,
            edgeEndpointSubgraphs: edgeEndpointSubgraphs,
            classDefs: flowchart.classDefs,
            styleDirectives: styleMap,
            fontSize: fontSize,
            theme: configuration.theme,
            isPlaceholder: false,
            placeholderText: nil,
            customDraw: nil,
            customSize: nil
        )
    }

    private func semanticRegions(
        for layout: FlowchartLayout,
        contentBounds: CGRect,
        labelLayouts: [Int: EdgeLabelLayout]
    ) -> [SemanticRegion] {
        let offset = CGPoint(
            x: flowchartOuterPadding - contentBounds.minX,
            y: flowchartOuterPadding - contentBounds.minY
        )
        var regions: [SemanticRegion] = []
        for (id, rect) in layout.graphResult.nodePositions {
            let shape = layout.nodeShapes[id] ?? .default
            let shifted = rect.offsetBy(dx: offset.x, dy: offset.y)
            regions.append(SemanticRegion(
                targetID: MermaidSemanticID.node(id),
                geometry: nodeGeometry(shape, rect: shifted),
                precedence: 100
            ))
        }
        let edgeIDs = MermaidSemanticID.edgeIDs(for: layout.flowchart.edges)
        for (index, path) in layout.graphResult.edgePaths.enumerated() {
            guard index < edgeIDs.count, path.points.count >= 2 else { continue }
            let key = index < layout.edgeKeys.count
                ? layout.edgeKeys[index]
                : "\(path.from)->\(path.to)"
            let style = layout.edgeStyles[key]
                ?? (index < layout.flowchart.edges.count ? layout.flowchart.edges[index].style : .arrow)
            if style == .invisible { continue }
            let styleProperties = layout.edgeStyleDirectives[key] ?? [:]
            let points = path.points.map { CGPoint(x: $0.x + offset.x, y: $0.y + offset.y) }
            let width = edgeStrokeWidth(style: style, styleProperties: styleProperties)
            let geometry: SemanticGeometry
            if path.isCubic {
                geometry = .strokedPath(
                    SemanticPath(cgPath: edgeDrawingPath(GraphLayoutEdgePath(
                        from: path.from,
                        to: path.to,
                        points: points,
                        isCubic: true
                    ))),
                    strokeWidth: width
                )
            } else {
                geometry = .polyline(points: points, strokeWidth: width)
            }
            regions.append(SemanticRegion(
                targetID: edgeIDs[index],
                geometry: geometry,
                precedence: 40
            ))
            if let labelLayout = labelLayouts[index] {
                regions.append(SemanticRegion(
                    targetID: edgeIDs[index],
                    geometry: .rectangle(labelLayout.rect.offsetBy(dx: offset.x, dy: offset.y)),
                    precedence: 55
                ))
            }
        }
        return regions
    }

    private func edgeStrokeWidth(style: FlowEdgeStyle, styleProperties: [String: String]) -> CGFloat {
        let fallback: CGFloat = style == .thick ? 3 : 1.5
        return parseLineWidth(styleProperties["stroke-width"]) ?? fallback
    }

    private func nodeGeometry(_ shape: FlowNodeShape, rect: CGRect) -> SemanticGeometry {
        let path = nodeShapePath(shape, rect: rect)
        let semantic = SemanticPath(cgPath: path)
        if semantic.isEmpty {
            return .rectangle(rect)
        }
        return .path(semantic)
    }

    private struct SubgraphAnchors {
        let sourceBySubgraphId: [String: String]
        let sinkBySubgraphId: [String: String]

        func anchor(for id: String, isSource: Bool) -> String? {
            if isSource {
                return sinkBySubgraphId[id] ?? sourceBySubgraphId[id]
            }
            return sourceBySubgraphId[id] ?? sinkBySubgraphId[id]
        }
    }

    private struct LayoutEdgeSpec {
        let from: String
        let to: String
        let fromSubgraph: String?
        let toSubgraph: String?
    }

    private func makeSubgraphAnchors(_ subgraphs: [FlowSubgraph], edges: [FlowEdge]) -> SubgraphAnchors {
        var sourceBySubgraphId: [String: String] = [:]
        var sinkBySubgraphId: [String: String] = [:]

        func collect(_ subgraph: FlowSubgraph) {
            let memberIds = Set(allNodeIds(in: subgraph))
            let sortedMembers = memberIds.sorted()
            if let fallback = sortedMembers.first {
                let incomingIds = Set(edges.filter { memberIds.contains($0.to) && memberIds.contains($0.from) }.map(\.to))
                let outgoingIds = Set(edges.filter { memberIds.contains($0.from) && memberIds.contains($0.to) }.map(\.from))
                sourceBySubgraphId[subgraph.id] = sortedMembers.first { !incomingIds.contains($0) } ?? fallback
                sinkBySubgraphId[subgraph.id] = sortedMembers.first { !outgoingIds.contains($0) } ?? fallback
            }
            for child in subgraph.subgraphs {
                collect(child)
            }
        }

        for subgraph in subgraphs {
            collect(subgraph)
        }

        return SubgraphAnchors(sourceBySubgraphId: sourceBySubgraphId, sinkBySubgraphId: sinkBySubgraphId)
    }

    private func resolvedLayoutEdgeSpec(_ edge: FlowEdge, anchors: SubgraphAnchors) -> LayoutEdgeSpec {
        let resolvedFrom = anchors.anchor(for: edge.from, isSource: true)
        let resolvedTo = anchors.anchor(for: edge.to, isSource: false)
        return LayoutEdgeSpec(
            from: resolvedFrom ?? edge.from,
            to: resolvedTo ?? edge.to,
            fromSubgraph: resolvedFrom == nil ? nil : edge.from,
            toSubgraph: resolvedTo == nil ? nil : edge.to
        )
    }

    private func uniqueEdgeKey(_ baseKey: String, index: Int) -> String {
        "\(baseKey)#\(index)"
    }

    /// Modest wrap budget so long labels break into a few lines instead of stretching the canvas.
    private func flowEdgeLabelWrapBudget(fontSize: CGFloat) -> CGFloat {
        fontSize * (fit.narrowLabels ? 7 : 12)
    }

    /// Phone-first node text: wrap near 160pt (140pt in diamonds) at 14pt.
    /// Fitting a narrow width wraps it no tighter than 140pt: a chart that
    /// still overflows turns or shows smaller instead of stacking a few words
    /// per line in a tall, narrow box. A longer single identifier widens the
    /// box up to twice that before it is broken mid-word.
    private func wrapFlowNodeLabel(
        _ label: String,
        shape: FlowNodeShape,
        font: CTFont,
        fontSize: CGFloat
    ) -> String {
        let budget = shape == .diamond || fit.narrowLabels ? fontSize * 10 : fontSize * 11.5
        let widestWord = label.split(whereSeparator: \.isWhitespace)
            .map { MermaidTextUtils.measureText(String($0), font: font, fontSize: fontSize).width }
            .max() ?? 0
        return MermaidTextUtils.wrapText(
            label,
            maxWidth: min(max(budget, widestWord), budget * 2),
            font: font,
            fontSize: fontSize
        )
    }

    private func flowNodeGap(fontSize: CGFloat) -> CGFloat {
        fontSize * 2 * siblingGapScale
    }

    /// Gap for a plain one-to-one connection. Shared trunks and labels
    /// raise only the rank gaps they cross (`flowLayoutEdges`).
    private func flowRankGap(fontSize: CGFloat) -> CGFloat {
        fontSize * 2.3 * rankGapScale
    }

    /// Tight fitting halves gaps between siblings, where width comes from in
    /// a top-down layout, and trims rank gaps less so edges keep room to route.
    private var siblingGapScale: CGFloat { fit.tight ? 0.5 : 1 }
    private var rankGapScale: CGFloat { fit.tightRanks ? 0.75 : 1 }

    /// Layout edges with the rank gap each one needs: a fan-out/fan-in bus
    /// needs room for its trunk plus unique stubs, and a label needs its
    /// along-rank extent clear of both nodes.
    private func flowLayoutEdges(
        _ specs: [LayoutEdgeSpec],
        wrappedLabels: [Int: String],
        direction: GraphLayoutDirection,
        fontSize: CGFloat
    ) -> [GraphLayoutEdge] {
        var outDegree: [String: Int] = [:]
        var inDegree: [String: Int] = [:]
        for spec in specs {
            outDegree[spec.from, default: 0] += 1
            inDegree[spec.to, default: 0] += 1
        }
        let (labelFont, labelFontSize) = flowEdgeLabelFont(fontSize: fontSize)
        let isHorizontal = direction == .leftToRight || direction == .rightToLeft
        return specs.enumerated().map { index, spec in
            var gap: CGFloat = 0
            if (outDegree[spec.from] ?? 0) > 1 || (inDegree[spec.to] ?? 0) > 1 {
                gap = fontSize * 3.7 * rankGapScale
            }
            if let label = wrappedLabels[index] {
                // A label needs its own corridor clear of both nodes and of
                // any shared bus, so it keeps the full pre-phone label gap.
                let size = MermaidTextUtils.measureText(label, font: labelFont, fontSize: labelFontSize)
                gap = max(gap, fontSize * 4.5 * rankGapScale + (isHorizontal ? size.width : size.height))
            }
            return GraphLayoutEdge(from: spec.from, to: spec.to, minRankGap: gap)
        }
    }

    private func flowEdgeLabelFont(fontSize: CGFloat) -> (CTFont, CGFloat) {
        let labelFontSize = fontSize * 0.85
        return (CTFontCreateWithName("Helvetica" as CFString, labelFontSize, nil), labelFontSize)
    }

    private func wrapFlowEdgeLabel(_ label: String, fontSize: CGFloat) -> String {
        let (font, labelFontSize) = flowEdgeLabelFont(fontSize: fontSize)
        return MermaidTextUtils.wrapText(
            label,
            maxWidth: flowEdgeLabelWrapBudget(fontSize: fontSize),
            font: font,
            fontSize: labelFontSize
        )
    }

    /// Extra rank gap so wrapped midpoint labels sit in the corridor, not on nodes.
    private func reservedRankLabelSpace(
        labels: [String],
        direction: GraphLayoutDirection,
        fontSize: CGFloat
    ) -> CGFloat {
        let (font, labelFontSize) = flowEdgeLabelFont(fontSize: fontSize)
        let isHorizontal = direction == .leftToRight || direction == .rightToLeft
        var extra: CGFloat = 0
        for label in labels {
            let size = MermaidTextUtils.measureText(label, font: font, fontSize: labelFontSize)
            let alongRank = isHorizontal ? size.width : size.height
            extra = max(extra, alongRank + fontSize * 0.5)
        }
        return extra
    }

    /// Extra sibling gap so same-rank fan-out/fan-in labels can occupy separate lanes.
    private func reservedSiblingLabelSpace(
        _ labeledEdges: [(from: String, to: String, label: String)],
        direction: GraphLayoutDirection,
        fontSize: CGFloat
    ) -> CGFloat {
        let (font, labelFontSize) = flowEdgeLabelFont(fontSize: fontSize)
        let isHorizontal = direction == .leftToRight || direction == .rightToLeft
        let padding = fontSize * 0.5
        var extra: CGFloat = 0
        var byFrom: [String: [String]] = [:]
        var byTo: [String: [String]] = [:]
        for edge in labeledEdges {
            byFrom[edge.from, default: []].append(edge.label)
            byTo[edge.to, default: []].append(edge.label)
        }
        for group in Array(byFrom.values) + Array(byTo.values) where group.count >= 2 {
            let crosses = group.map { label -> CGFloat in
                let size = MermaidTextUtils.measureText(label, font: font, fontSize: labelFontSize)
                return isHorizontal ? size.height : size.width
            }
            guard let maxCross = crosses.max() else { continue }
            extra = max(extra, maxCross * 0.5 + padding)
        }
        return extra
    }

    private func allNodeIds(in subgraph: FlowSubgraph) -> [String] {
        subgraph.nodeIds + subgraph.subgraphs.flatMap(allNodeIds(in:))
    }

    private func allSubgraphIds(in subgraph: FlowSubgraph) -> [String] {
        [subgraph.id] + subgraph.subgraphs.flatMap(allSubgraphIds(in:))
    }

    private func compoundGraphResult(
        flowchart: FlowchartDiagram,
        layoutNodes: [GraphLayoutNode],
        layoutEdges: [GraphLayoutEdge],
        direction: GraphLayoutDirection,
        fontSize: CGFloat,
        maxWidth: CGFloat,
        reservedSibling: CGFloat = 0,
        reservedRank: CGFloat = 0,
        directionEligibilityFlowchart: FlowchartDiagram? = nil
    ) -> GraphLayoutResult {
        let eligibilityFlowchart = directionEligibilityFlowchart ?? flowchart
        let nodesById = Dictionary(uniqueKeysWithValues: layoutNodes.map { ($0.id, $0) })
        let topLevelSubgraphs = flowchart.subgraphs
        let unitPrefix = "__oppi_mermaid_subgraph_unit__"

        var ownerUnitByNodeId: [String: String] = [:]
        var subgraphByUnitId: [String: FlowSubgraph] = [:]
        var localResultByUnitId: [String: GraphLayoutResult] = [:]
        var localFrameByUnitId: [String: CGRect] = [:]
        var unitNodes: [GraphLayoutNode] = []

        for subgraph in topLevelSubgraphs {
            let memberIds = Set(allNodeIds(in: subgraph)).intersection(nodesById.keys)
            guard !memberIds.isEmpty else { continue }

            let unitId = unitPrefix + subgraph.id
            for nodeId in memberIds where ownerUnitByNodeId[nodeId] == nil {
                ownerUnitByNodeId[nodeId] = unitId
            }

            let localNodes = layoutNodes.filter { memberIds.contains($0.id) }
            let localEdges = layoutEdges.filter {
                memberIds.contains($0.from) && memberIds.contains($0.to)
            }
            let localDirection: GraphLayoutDirection
            if let requestedDirection = subgraph.direction,
               canApplySubgraphDirection(subgraph, flowchart: eligibilityFlowchart) {
                localDirection = requestedDirection.graphLayoutDirection
            } else {
                localDirection = direction
            }
            let localResult: GraphLayoutResult
            if subgraph.subgraphs.isEmpty {
                localResult = layoutSubgraphContents(
                    nodes: localNodes,
                    edges: localEdges,
                    direction: localDirection,
                    nodeSpacing: flowNodeGap(fontSize: fontSize) + reservedSibling,
                    rankSpacing: flowRankGap(fontSize: fontSize),
                    maxWidth: maxWidth
                )
            } else {
                let nestedIds = Set(subgraph.subgraphs.flatMap(allSubgraphIds(in:)))
                let localFlowchart = FlowchartDiagram(
                    direction: flowDirection(for: localDirection),
                    nodes: flowchart.nodes.filter { memberIds.contains($0.id) },
                    edges: flowchart.edges.filter {
                        (memberIds.contains($0.from) || nestedIds.contains($0.from))
                            && (memberIds.contains($0.to) || nestedIds.contains($0.to))
                    },
                    subgraphs: subgraph.subgraphs,
                    classDefs: flowchart.classDefs,
                    styleDirectives: flowchart.styleDirectives,
                    classApplications: flowchart.classApplications
                )
                localResult = compoundGraphResult(
                    flowchart: localFlowchart,
                    layoutNodes: localNodes,
                    layoutEdges: localEdges,
                    direction: localDirection,
                    fontSize: fontSize,
                    maxWidth: maxWidth,
                    reservedSibling: reservedSibling,
                    reservedRank: reservedRank,
                    directionEligibilityFlowchart: eligibilityFlowchart
                )
            }
            let localFrames = makeSubgraphFrameMap(
                [subgraph],
                positions: localResult.nodePositions,
                fontSize: fontSize
            )
            let localFrame = localFrames[subgraph.id]
                ?? CGRect(origin: .zero, size: localResult.totalSize)

            subgraphByUnitId[unitId] = subgraph
            localResultByUnitId[unitId] = localResult
            localFrameByUnitId[unitId] = localFrame
            unitNodes.append(GraphLayoutNode(id: unitId, size: localFrame.size))
        }

        for node in layoutNodes where ownerUnitByNodeId[node.id] == nil {
            ownerUnitByNodeId[node.id] = node.id
            unitNodes.append(node)
        }
        // Units follow their first member's source order, so clusters and
        // loose nodes keep the author's sequence for cycle breaking and ranks.
        var firstIndexByUnit: [String: Int] = [:]
        for (index, node) in layoutNodes.enumerated() {
            if let unit = ownerUnitByNodeId[node.id], firstIndexByUnit[unit] == nil {
                firstIndexByUnit[unit] = index
            }
        }
        unitNodes = unitNodes.enumerated().sorted { lhs, rhs in
            let l = firstIndexByUnit[lhs.element.id] ?? Int.max
            let r = firstIndexByUnit[rhs.element.id] ?? Int.max
            return l == r ? lhs.offset < rhs.offset : l < r
        }.map(\.element)

        var seenUnitEdges: Set<String> = []
        var unitEdges: [GraphLayoutEdge] = []
        for edge in layoutEdges {
            guard let fromUnit = ownerUnitByNodeId[edge.from],
                  let toUnit = ownerUnitByNodeId[edge.to],
                  fromUnit != toUnit else { continue }
            let key = "\(fromUnit)->\(toUnit)"
            guard seenUnitEdges.insert(key).inserted else { continue }
            unitEdges.append(GraphLayoutEdge(from: fromUnit, to: toUnit))
        }

        let unitResult = SugiyamaLayout.layout(GraphLayoutInput(
            nodes: unitNodes,
            edges: unitEdges,
            direction: direction,
            nodeSpacing: fontSize * 4 * siblingGapScale + reservedSibling,
            rankSpacing: fontSize * 5 * rankGapScale + reservedRank
        ))

        var positions: [String: CGRect] = [:]
        for (unitId, unitRect) in unitResult.nodePositions {
            if subgraphByUnitId[unitId] != nil,
               let localResult = localResultByUnitId[unitId],
               let localFrame = localFrameByUnitId[unitId] {
                let dx = unitRect.minX - localFrame.minX
                let dy = unitRect.minY - localFrame.minY
                for (nodeId, rect) in localResult.nodePositions {
                    positions[nodeId] = rect.offsetBy(dx: dx, dy: dy)
                }
            } else if nodesById[unitId] != nil {
                positions[unitId] = unitRect
            }
        }

        // Only placement is used: `layoutFlowchartPass` routes every edge once
        // against the final positions and subgraph frames.
        return GraphLayoutResult(
            nodePositions: positions,
            edgePaths: [],
            totalSize: totalSize(for: positions)
        )
    }

    /// Top-down diagrams wider than `maxWidth` that are made of disconnected
    /// parts (separate graphs or unlinked top-level subgraphs) stack those
    /// parts in source order on shelves instead of one wide row. Connected
    /// parts are never split, and LR/RL layouts already stack them.
    private func shelfPackedComponents(
        flowchart: FlowchartDiagram,
        layoutNodes: [GraphLayoutNode],
        layoutEdges: [GraphLayoutEdge],
        layoutEdgeSpecs: [LayoutEdgeSpec],
        direction: GraphLayoutDirection,
        fontSize: CGFloat,
        maxWidth: CGFloat,
        layout: (FlowchartDiagram, [GraphLayoutNode], [GraphLayoutEdge]) -> GraphLayoutResult
    ) -> GraphLayoutResult {
        let whole = layout(flowchart, layoutNodes, layoutEdges)
        guard direction == .topToBottom || direction == .bottomToTop,
              layoutNodes.count > 1 else { return whole }

        func bounds(_ result: GraphLayoutResult, subgraphs: [FlowSubgraph]) -> CGRect {
            let rects = Array(result.nodePositions.values)
                + Array(makeSubgraphFrameMap(subgraphs, positions: result.nodePositions, fontSize: fontSize).values)
            return rects.dropFirst().reduce(rects.first ?? .zero) { $0.union($1) }
        }
        guard bounds(whole, subgraphs: flowchart.subgraphs).width > maxWidth else { return whole }

        // Union-find over edges and top-level subgraph membership.
        var parent = Dictionary(uniqueKeysWithValues: layoutNodes.map { ($0.id, $0.id) })
        func root(_ id: String) -> String {
            var current = id
            while let next = parent[current], next != current { current = next }
            return current
        }
        func join(_ a: String, _ b: String) {
            guard parent[a] != nil, parent[b] != nil else { return }
            let (ra, rb) = (root(a), root(b))
            if ra != rb { parent[rb] = ra }
        }
        for edge in layoutEdges { join(edge.from, edge.to) }
        for subgraph in flowchart.subgraphs {
            // Member lists can name ids that are not layout nodes (a cluster
            // id used as a node); chain only the ones that are.
            let members = allNodeIds(in: subgraph).filter { parent[$0] != nil }
            for (previous, member) in zip(members, members.dropFirst()) { join(previous, member) }
        }
        var componentOrder: [String] = []
        var members: [String: Set<String>] = [:]
        for node in layoutNodes {
            let id = root(node.id)
            if members[id] == nil { componentOrder.append(id) }
            members[id, default: []].insert(node.id)
        }
        guard componentOrder.count > 1 else { return whole }

        let columnGap = flowNodeGap(fontSize: fontSize)
        let rowGap = flowRankGap(fontSize: fontSize)
        var positions: [String: CGRect] = [:]
        var cursor = CGPoint.zero
        var rowHeight: CGFloat = 0
        var rows: [(ids: [String], width: CGFloat)] = [([], 0)]
        for componentId in componentOrder {
            let ids = members[componentId] ?? []
            let subgraphs = flowchart.subgraphs.filter { !ids.isDisjoint(with: allNodeIds(in: $0)) }
            let edgePairs = zip(flowchart.edges, layoutEdgeSpecs).filter {
                ids.contains($0.1.from) && ids.contains($0.1.to)
            }
            let chart = FlowchartDiagram(
                direction: flowchart.direction,
                nodes: flowchart.nodes.filter { ids.contains($0.id) },
                edges: edgePairs.map(\.0),
                subgraphs: subgraphs,
                classDefs: flowchart.classDefs,
                styleDirectives: flowchart.styleDirectives,
                classApplications: flowchart.classApplications
            )
            let result = layout(
                chart,
                layoutNodes.filter { ids.contains($0.id) },
                layoutEdges.filter { ids.contains($0.from) && ids.contains($0.to) }
            )
            let box = bounds(result, subgraphs: subgraphs)
            if cursor.x > 0, cursor.x + box.width > maxWidth {
                cursor = CGPoint(x: 0, y: cursor.y + rowHeight + rowGap)
                rowHeight = 0
                rows.append(([], 0))
            }
            for (id, rect) in result.nodePositions {
                positions[id] = rect.offsetBy(dx: cursor.x - box.minX, dy: cursor.y - box.minY)
            }
            rows[rows.count - 1].ids.append(contentsOf: result.nodePositions.keys)
            rows[rows.count - 1].width = cursor.x + box.width
            cursor.x += box.width + columnGap
            rowHeight = max(rowHeight, box.height)
        }
        // Center shelves on the widest one, like ranks in a top-down flow.
        let widest = rows.map(\.width).max() ?? 0
        for row in rows {
            let dx = (widest - row.width) / 2
            for id in row.ids {
                positions[id] = positions[id]?.offsetBy(dx: dx, dy: 0)
            }
        }
        return GraphLayoutResult(
            nodePositions: positions,
            edgePaths: [],
            totalSize: totalSize(for: positions)
        )
    }

    private func flowDirection(for direction: GraphLayoutDirection) -> FlowDirection {
        switch direction {
        case .topToBottom: return .TB
        case .bottomToTop: return .BT
        case .leftToRight: return .LR
        case .rightToLeft: return .RL
        }
    }

    private struct SubgraphRoutingContext {
        let memberIds: Set<String>
        let direction: GraphLayoutDirection
        let depth: Int
    }

    private func routeEdgesRespectingSubgraphDirections(
        _ edges: [GraphLayoutEdge],
        positions: [String: CGRect],
        flowchart: FlowchartDiagram,
        rootDirection: GraphLayoutDirection,
        subgraphFrames: [String: CGRect] = [:],
        fontSize: CGFloat = 13
    ) -> [GraphLayoutEdgePath] {
        var contexts: [SubgraphRoutingContext] = []

        func collect(
            _ subgraph: FlowSubgraph,
            inheritedDirection: GraphLayoutDirection,
            depth: Int
        ) {
            let effectiveDirection: GraphLayoutDirection
            if let requestedDirection = subgraph.direction,
               canApplySubgraphDirection(subgraph, flowchart: flowchart) {
                effectiveDirection = requestedDirection.graphLayoutDirection
            } else {
                effectiveDirection = inheritedDirection
            }
            contexts.append(SubgraphRoutingContext(
                memberIds: Set(allNodeIds(in: subgraph)),
                direction: effectiveDirection,
                depth: depth
            ))
            for child in subgraph.subgraphs {
                collect(child, inheritedDirection: effectiveDirection, depth: depth + 1)
            }
        }

        for subgraph in flowchart.subgraphs {
            collect(subgraph, inheritedDirection: rootDirection, depth: 0)
        }
        contexts.sort { $0.depth > $1.depth }

        let clearance = max(5, fontSize * 0.45)
        let titleHeight = subgraphTitleHeight(fontSize: fontSize) + 4
        let nodeShapes = Dictionary(uniqueKeysWithValues: flowchart.nodes.map { ($0.id, $0.shape) })
        let nodeSubgraphs = nodeSubgraphMembership(flowchart.subgraphs)
        var occupiedSegments = RouteSegmentUsage()
        var routedPairCounts: [String: Int] = [:]
        var routed: [GraphLayoutEdgePath?] = Array(repeating: nil, count: edges.count)
        var acceptedLabelRects: [CGRect] = []
        var acceptedArrowRects: [CGRect] = []

        func titleObstacles(for edge: GraphLayoutEdge) -> [CGRect] {
            let skip = (nodeSubgraphs[edge.from] ?? []).symmetricDifference(nodeSubgraphs[edge.to] ?? [])
            return subgraphFrames.compactMap { id, frame in
                // Entry/exit edges may cross their own subgraph title instead of
                // taking a perimeter detour around the cluster chrome.
                if skip.contains(id) { return nil }
                return CGRect(
                    x: frame.minX,
                    y: frame.minY,
                    width: frame.width,
                    height: min(titleHeight, frame.height)
                ).insetBy(dx: -clearance, dy: 0)
            }
        }

        func nodeObstacles(for edge: GraphLayoutEdge) -> [CGRect] {
            positions.map { id, rect in
                if id == edge.from || id == edge.to {
                    return rect
                }
                return rect.insetBy(dx: -clearance, dy: -clearance)
            }
        }

        func decorationObstacles() -> [CGRect] {
            acceptedLabelRects
        }

        func labelPeers() -> [GraphLayoutEdgePath] {
            var peers: [GraphLayoutEdgePath] = []
            for (index, points) in sharedTrunks {
                peers.append(GraphLayoutEdgePath(
                    from: edges[index].from,
                    to: edges[index].to,
                    points: points
                ))
            }
            for path in routed.compactMap({ $0 }) where path.points.count >= 2 {
                if !peers.contains(where: {
                    $0.from == path.from && $0.to == path.to && $0.points == path.points
                }) {
                    peers.append(path)
                }
            }
            return peers
        }

        func rememberDecorations(path: GraphLayoutEdgePath, label: String?) {
            acceptedArrowRects.append(edgeArrowheadRect(path, fontSize: fontSize))
            if let label, let labelLayout = edgeLabelLayout(
                label,
                path: path,
                fontSize: fontSize,
                among: labelPeers(),
                clearOf: Array(positions.values)
            ) {
                acceptedLabelRects.append(labelLayout.rect)
            }
        }

        func direction(for edge: GraphLayoutEdge) -> GraphLayoutDirection {
            contexts.first {
                $0.memberIds.contains(edge.from) && $0.memberIds.contains(edge.to)
            }?.direction ?? rootDirection
        }

        let edgeDirections = edges.map(direction(for:))
        let edgeLabels = flowchart.edges.map { edge -> String? in
            guard let label = edge.label, !label.isEmpty else { return nil }
            return wrapFlowEdgeLabel(label, fontSize: fontSize)
        }
        let (labelFont, labelFontSize) = flowEdgeLabelFont(fontSize: fontSize)
        let maxLabelHeight = edgeLabels.compactMap { label -> CGFloat? in
            guard let label else { return nil }
            return MermaidTextUtils.measureText(label, font: labelFont, fontSize: labelFontSize).height
        }.max() ?? 0
        let sharedTrunks = makeSharedTrunkPaths(
            edges: edges,
            positions: positions,
            edgeDirections: edgeDirections,
            nodeShapes: nodeShapes,
            clearance: clearance,
            fontSize: fontSize,
            minUniqueStub: maxLabelHeight + fontSize * 0.6 + 8
        )

        for (index, edge) in edges.enumerated() {
            guard let trunk = sharedTrunks[index],
                  backEdgeSidePorts(edge, positions: positions, direction: edgeDirections[index], clearance: clearance) == nil,
                  positions[edge.from] != nil, positions[edge.to] != nil,
                  !pathIntersectsObstacles(
                    trunk,
                    obstacles: nodeObstacles(for: edge) + titleObstacles(for: edge)
                  )
            else { continue }
            let path = GraphLayoutEdgePath(from: edge.from, to: edge.to, points: trunk)
            let label = index < edgeLabels.count ? edgeLabels[index] : nil
            if sharedTrunkObscuresLabelOrArrowhead(
                path,
                label: label,
                fontSize: fontSize,
                nodeObstacles: nodeObstacles(for: edge),
                nodeRects: Array(positions.values),
                acceptedLabelRects: acceptedLabelRects,
                acceptedArrowRects: acceptedArrowRects,
                among: labelPeers()
            ) {
                continue
            }
            rememberDecorations(path: path, label: label)
            occupiedSegments.register(trunk)
            routed[index] = path
        }

        for (index, edge) in edges.enumerated() where routed[index] == nil {
            guard positions[edge.from] != nil, positions[edge.to] != nil else {
                routed[index] = GraphLayoutEdgePath(from: edge.from, to: edge.to, points: [])
                continue
            }
            let edgeDirection = direction(for: edge)
            guard let fallback = routeEdges(
                [edge],
                positions: positions,
                direction: edgeDirection,
                laneSeed: index,
                nodeShapes: nodeShapes,
                allEdges: edges
            ).first else {
                routed[index] = GraphLayoutEdgePath(from: edge.from, to: edge.to, points: [])
                continue
            }

            let label = index < edgeLabels.count ? edgeLabels[index] : nil
            let obstacles = nodeObstacles(for: edge) + titleObstacles(for: edge) + decorationObstacles()
            let pairKey = "\(edge.from)->\(edge.to)"
            let parallelOrdinal = routedPairCounts[pairKey, default: 0]
            routedPairCounts[pairKey] = parallelOrdinal + 1

            // A loop back to an earlier rank leaves and enters from the side,
            // so it does not share the forward ports or run up the main trunk.
            if let side = backEdgeSidePorts(edge, positions: positions, direction: edgeDirection, clearance: clearance) {
                let routedPoints = obstacleAwareRoute(
                    from: side.start,
                    to: side.end,
                    direction: edgeDirection,
                    obstacles: obstacles,
                    occupiedSegments: occupiedSegments,
                    clearance: clearance,
                    bendPenalty: fontSize * 1.5,
                    sharedPenaltyMultiplier: 6,
                    avoidOccupiedSegments: false,
                    considerAllObstacles: true,
                    stubs: (side.startStub, side.endStub)
                ).flatMap { pathIntersectsObstacles($0, obstacles: obstacles) ? nil : $0 }
                    ?? safePerimeterRoute(
                        from: side.start,
                        to: side.end,
                        direction: edgeDirection,
                        obstacles: obstacles,
                        clearance: clearance,
                        laneOrdinal: parallelOrdinal,
                        stubs: (side.startStub, side.endStub)
                    )
                if let routedPoints {
                    let path = GraphLayoutEdgePath(from: edge.from, to: edge.to, points: routedPoints)
                    rememberDecorations(path: path, label: label)
                    occupiedSegments.register(routedPoints)
                    routed[index] = path
                    continue
                }
            }
            // An end on a diamond's slanted side lies inside the diamond's
            // box, which is then no obstacle to its own edge. A reroute runs
            // between the points where the flow crosses those boxes, and the
            // edge keeps its straight stretch along the flow inside them.
            let start = fallback.points[0]
            let end = fallback.points[fallback.points.count - 1]
            let fromBox = positions[edge.from].flatMap { obstacleContainsInteriorPoint($0, point: start) ? $0 : nil }
            let toBox = positions[edge.to].flatMap { obstacleContainsInteriorPoint($0, point: end) ? $0 : nil }
            let fallbackInk = inkPolyline(fallback)
            let fallbackObstacles = obstacles.filter { $0 != fromBox && $0 != toBox }
            let usesOccupied = pathUsesOccupiedSegment(fallbackInk, usage: occupiedSegments)
            let needsParallelLane = (parallelOrdinal > 0 && usesOccupied) || usesOccupied
            let needsReroute = pathIntersectsObstacles(fallbackInk, obstacles: fallbackObstacles)
                || needsParallelLane
            let sharedPenaltyMultiplier: CGFloat = needsParallelLane ? 6 : 0.5
            var routeStart = start
            if let fromBox {
                switch edgeDirection {
                case .topToBottom: routeStart.y = fromBox.maxY
                case .bottomToTop: routeStart.y = fromBox.minY
                case .leftToRight: routeStart.x = fromBox.maxX
                case .rightToLeft: routeStart.x = fromBox.minX
                }
            }
            var routeEnd = end
            if let toBox {
                switch edgeDirection {
                case .topToBottom: routeEnd.y = toBox.minY
                case .bottomToTop: routeEnd.y = toBox.maxY
                case .leftToRight: routeEnd.x = toBox.minX
                case .rightToLeft: routeEnd.x = toBox.maxX
                }
            }
            var points: [CGPoint]
            if needsReroute {
                var routedPoints = obstacleAwareRoute(
                    from: routeStart,
                    to: routeEnd,
                    direction: edgeDirection,
                    obstacles: obstacles,
                    occupiedSegments: occupiedSegments,
                    clearance: clearance,
                    bendPenalty: fontSize * 1.5,
                    sharedPenaltyMultiplier: sharedPenaltyMultiplier,
                    avoidOccupiedSegments: needsParallelLane
                )
                if let candidate = routedPoints,
                   pathIntersectsObstacles(candidate, obstacles: obstacles) {
                    routedPoints = obstacleAwareRoute(
                        from: routeStart,
                        to: routeEnd,
                        direction: edgeDirection,
                        obstacles: obstacles,
                        occupiedSegments: occupiedSegments,
                        clearance: clearance,
                        bendPenalty: fontSize * 1.5,
                        sharedPenaltyMultiplier: sharedPenaltyMultiplier,
                        avoidOccupiedSegments: needsParallelLane,
                        considerAllObstacles: true
                    )
                }
                if let routedPoints,
                   !pathIntersectsObstacles(routedPoints, obstacles: obstacles) {
                    points = routedPoints
                } else if let perimeter = safePerimeterRoute(
                    from: routeStart,
                    to: routeEnd,
                    direction: edgeDirection,
                    obstacles: obstacles,
                    clearance: clearance,
                    laneOrdinal: parallelOrdinal
                ) {
                    points = perimeter
                } else {
                    // A missing edge is safer than knowingly drawing through
                    // unrelated content when both bounded routing lanes fail.
                    points = []
                }
                if !points.isEmpty, routeStart != start || routeEnd != end {
                    points = simplifiedOrthogonalPath([start] + points + [end])
                }
            } else {
                points = fallback.points
            }

            let path = GraphLayoutEdgePath(
                from: edge.from,
                to: edge.to,
                points: points,
                isCubic: !needsReroute && fallback.isCubic
            )
            if !points.isEmpty {
                rememberDecorations(path: path, label: label)
                occupiedSegments.register(inkPolyline(path))
            }
            routed[index] = path
        }

        return routed.enumerated().map { index, path in
            path ?? GraphLayoutEdgePath(from: edges[index].from, to: edges[index].to, points: [])
        }
    }

    private struct BackEdgePorts {
        let start: CGPoint
        let end: CGPoint
        let startStub: CGPoint
        let endStub: CGPoint
    }

    /// Side ports for an edge that points against the flow (a loop back to an
    /// earlier rank): the side facing away from the target's column, at both
    /// ends, with stubs leaving outward. Nil for forward and same-rank edges.
    private func backEdgeSidePorts(
        _ edge: GraphLayoutEdge,
        positions: [String: CGRect],
        direction: GraphLayoutDirection,
        clearance: CGFloat
    ) -> BackEdgePorts? {
        guard edge.from != edge.to,
              let from = positions[edge.from],
              let to = positions[edge.to] else { return nil }
        let stub = clearance * 2
        switch direction {
        case .topToBottom, .bottomToTop:
            let isBack = direction == .topToBottom ? to.maxY <= from.minY : to.minY >= from.maxY
            guard isBack else { return nil }
            let left = from.midX < to.midX - 1
            let start = CGPoint(x: left ? from.minX : from.maxX, y: from.midY)
            let end = CGPoint(x: left ? to.minX : to.maxX, y: to.midY)
            let dx = left ? -stub : stub
            return BackEdgePorts(
                start: start,
                end: end,
                startStub: CGPoint(x: start.x + dx, y: start.y),
                endStub: CGPoint(x: end.x + dx, y: end.y)
            )
        case .leftToRight, .rightToLeft:
            let isBack = direction == .leftToRight ? to.maxX <= from.minX : to.minX >= from.maxX
            guard isBack else { return nil }
            let top = from.midY < to.midY - 1
            let start = CGPoint(x: from.midX, y: top ? from.minY : from.maxY)
            let end = CGPoint(x: to.midX, y: top ? to.minY : to.maxY)
            let dy = top ? -stub : stub
            return BackEdgePorts(
                start: start,
                end: end,
                startStub: CGPoint(x: start.x, y: start.y + dy),
                endStub: CGPoint(x: end.x, y: end.y + dy)
            )
        }
    }

    private func nodeSubgraphMembership(_ subgraphs: [FlowSubgraph]) -> [String: Set<String>] {
        var membership: [String: Set<String>] = [:]
        func collect(_ subgraph: FlowSubgraph, ancestors: Set<String>) {
            let ids = ancestors.union([subgraph.id])
            for nodeId in allNodeIds(in: subgraph) {
                membership[nodeId, default: []].formUnion(ids)
            }
            for child in subgraph.subgraphs {
                collect(child, ancestors: ids)
            }
        }
        for subgraph in subgraphs {
            collect(subgraph, ancestors: [])
        }
        return membership
    }

    private func makeSharedTrunkPaths(
        edges: [GraphLayoutEdge],
        positions: [String: CGRect],
        edgeDirections: [GraphLayoutDirection],
        nodeShapes: [String: FlowNodeShape],
        clearance: CGFloat,
        fontSize: CGFloat,
        minUniqueStub: CGFloat = 0
    ) -> [Int: [CGPoint]] {
        var assigned: [Int: [CGPoint]] = [:]
        let sharedStub = max(10, clearance * 2)
        // Unique stubs must fit wrapped label height plus arrowhead without reaching the bus.
        let uniqueStub = max(sharedStub, fontSize * 2.8, 38, minUniqueStub)
        let corridorThreshold = max(36, clearance * 6)

        func isHorizontal(_ direction: GraphLayoutDirection) -> Bool {
            direction == .leftToRight || direction == .rightToLeft
        }

        func directionKey(_ direction: GraphLayoutDirection) -> Int {
            switch direction {
            case .topToBottom: return 0
            case .bottomToTop: return 1
            case .leftToRight: return 2
            case .rightToLeft: return 3
            }
        }

        func sign(from: CGRect, to: CGRect, direction: GraphLayoutDirection) -> Int {
            if isHorizontal(direction) {
                return to.midX >= from.midX ? 1 : -1
            }
            return to.midY >= from.midY ? 1 : -1
        }

        func port(on rect: CGRect, asSource: Bool, sign: Int, direction: GraphLayoutDirection) -> CGPoint {
            if isHorizontal(direction) {
                let useMax = asSource ? sign > 0 : sign < 0
                return CGPoint(x: useMax ? rect.maxX : rect.minX, y: rect.midY)
            }
            let useMax = asSource ? sign > 0 : sign < 0
            return CGPoint(x: rect.midX, y: useMax ? rect.maxY : rect.minY)
        }

        func qualifies(_ count: Int, shape: FlowNodeShape?) -> Bool {
            if shape == .diamond { return count >= 3 }
            return count >= 2
        }

        func corridorCoord(_ rect: CGRect, direction: GraphLayoutDirection) -> CGFloat {
            isHorizontal(direction) ? rect.midX : rect.midY
        }

        func clusterByCorridor(_ indexes: [Int], coord: (Int) -> CGFloat) -> [[Int]] {
            let sorted = indexes.sorted { coord($0) < coord($1) }
            var groups: [[Int]] = []
            var current: [Int] = []
            var last: CGFloat?
            for index in sorted {
                let value = coord(index)
                if let last, value - last > corridorThreshold, !current.isEmpty {
                    groups.append(current)
                    current = [index]
                } else {
                    current.append(index)
                }
                last = value
            }
            if !current.isEmpty {
                groups.append(current)
            }
            return groups
        }

        func emit(
            indexes: [Int],
            direction: GraphLayoutDirection,
            groupSign: Int,
            startRect: CGRect,
            endRects: [CGRect],
            fanOut: Bool
        ) {
            let horizontal = isHorizontal(direction)
            let start = fanOut
                ? port(on: startRect, asSource: true, sign: groupSign, direction: direction)
                : port(on: startRect, asSource: true, sign: groupSign, direction: direction)
            let endSample = fanOut
                ? port(on: endRects[0], asSource: false, sign: groupSign, direction: direction)
                : port(on: startRect, asSource: false, sign: groupSign, direction: direction)
            let bus: CGFloat
            if horizontal {
                if fanOut {
                    let edgeX = groupSign > 0
                        ? (endRects.map(\.minX).min() ?? start.x) - uniqueStub
                        : (endRects.map(\.maxX).max() ?? start.x) + uniqueStub
                    let limit = groupSign > 0 ? start.x + sharedStub : start.x - sharedStub
                    bus = groupSign > 0 ? max(edgeX, limit) : min(edgeX, limit)
                } else {
                    bus = groupSign > 0 ? endSample.x - sharedStub : endSample.x + sharedStub
                }
            } else if fanOut {
                let edgeY = groupSign > 0
                    ? (endRects.map(\.minY).min() ?? start.y) - uniqueStub
                    : (endRects.map(\.maxY).max() ?? start.y) + uniqueStub
                let limit = groupSign > 0 ? start.y + sharedStub : start.y - sharedStub
                bus = groupSign > 0 ? max(edgeY, limit) : min(edgeY, limit)
            } else {
                bus = groupSign > 0 ? endSample.y - sharedStub : endSample.y + sharedStub
            }
            for index in indexes {
                guard assigned[index] == nil else { continue }
                let fromRect = positions[edges[index].from]
                let toRect = positions[edges[index].to]
                guard let fromRect, let toRect else { continue }
                let fromPort = port(on: fromRect, asSource: true, sign: groupSign, direction: direction)
                let toPort = port(on: toRect, asSource: false, sign: groupSign, direction: direction)
                if horizontal {
                    assigned[index] = simplifiedOrthogonalPath([
                        fromPort,
                        CGPoint(x: bus, y: fromPort.y),
                        CGPoint(x: bus, y: toPort.y),
                        toPort,
                    ])
                } else {
                    assigned[index] = simplifiedOrthogonalPath([
                        fromPort,
                        CGPoint(x: fromPort.x, y: bus),
                        CGPoint(x: toPort.x, y: bus),
                        toPort,
                    ])
                }
            }
        }

        func assignFanOut(from id: String, indexes: [Int]) {
            // A diamond's branches each leave on their own (`diamondFlowExit`).
            guard nodeShapes[id] != .diamond, let fromRect = positions[id] else { return }
            var buckets: [String: [Int]] = [:]
            for index in indexes {
                guard index < edgeDirections.count, let toRect = positions[edges[index].to] else { continue }
                let direction = edgeDirections[index]
                let groupSign = sign(from: fromRect, to: toRect, direction: direction)
                buckets["\(directionKey(direction)):\(groupSign)", default: []].append(index)
            }
            for (_, group) in buckets {
                guard let first = group.first else { continue }
                let direction = edgeDirections[first]
                let groupSign = sign(
                    from: fromRect,
                    to: positions[edges[first].to] ?? fromRect,
                    direction: direction
                )
                for cluster in clusterByCorridor(group, coord: { corridorCoord(positions[edges[$0].to] ?? .zero, direction: direction) }) {
                    let distinctTo = Set(cluster.map { edges[$0].to })
                    guard qualifies(distinctTo.count, shape: nodeShapes[id]) else { continue }
                    let targets = distinctTo.compactMap { positions[$0] }
                    guard !targets.isEmpty else { continue }
                    emit(
                        indexes: cluster,
                        direction: direction,
                        groupSign: groupSign,
                        startRect: fromRect,
                        endRects: targets,
                        fanOut: true
                    )
                }
            }
        }

        func assignFanIn(to id: String, indexes: [Int]) {
            guard let toRect = positions[id] else { return }
            var buckets: [String: [Int]] = [:]
            for index in indexes {
                guard index < edgeDirections.count, let fromRect = positions[edges[index].from] else { continue }
                let direction = edgeDirections[index]
                let groupSign = sign(from: fromRect, to: toRect, direction: direction)
                buckets["\(directionKey(direction)):\(groupSign)", default: []].append(index)
            }
            for (_, group) in buckets {
                guard let first = group.first else { continue }
                let direction = edgeDirections[first]
                let groupSign = sign(
                    from: positions[edges[first].from] ?? toRect,
                    to: toRect,
                    direction: direction
                )
                for cluster in clusterByCorridor(group, coord: { corridorCoord(positions[edges[$0].from] ?? .zero, direction: direction) }) {
                    let distinctFrom = Set(cluster.map { edges[$0].from })
                    guard qualifies(distinctFrom.count, shape: nodeShapes[id]) else { continue }
                    let sources = distinctFrom.compactMap { positions[$0] }
                    guard !sources.isEmpty else { continue }
                    emit(
                        indexes: cluster,
                        direction: direction,
                        groupSign: groupSign,
                        startRect: toRect,
                        endRects: sources,
                        fanOut: false
                    )
                }
            }
        }

        var outgoing: [String: [Int]] = [:]
        var incoming: [String: [Int]] = [:]
        for (index, edge) in edges.enumerated() {
            outgoing[edge.from, default: []].append(index)
            incoming[edge.to, default: []].append(index)
        }
        for (id, indexes) in outgoing {
            assignFanOut(from: id, indexes: indexes)
        }
        for (id, indexes) in incoming {
            assignFanIn(to: id, indexes: indexes)
        }
        return assigned
    }

    private func edgeArrowheadRect(_ path: GraphLayoutEdgePath, fontSize: CGFloat) -> CGRect {
        let size = fontSize * 0.6
        let tip = path.points.last ?? .zero
        return CGRect(
            x: tip.x - size,
            y: tip.y - size,
            width: size * 2,
            height: size * 2
        )
    }

    private func sharedTrunkObscuresLabelOrArrowhead(
        _ path: GraphLayoutEdgePath,
        label: String?,
        fontSize: CGFloat,
        nodeObstacles: [CGRect],
        nodeRects: [CGRect],
        acceptedLabelRects: [CGRect],
        acceptedArrowRects: [CGRect],
        among others: [GraphLayoutEdgePath]
    ) -> Bool {
        // Later unlabeled routes still have to miss earlier labels and other
        // arrowhead envelopes; returning early let shared trunks paint through both.
        if pathIntersectsObstacles(path.points, obstacles: acceptedLabelRects) {
            return true
        }
        let tip = path.points.last ?? .zero
        let foreignArrows = acceptedArrowRects.filter {
            abs($0.midX - tip.x) > 0.6 || abs($0.midY - tip.y) > 0.6
        }
        if pathIntersectsObstacles(path.points, obstacles: foreignArrows) {
            return true
        }
        guard let label, let labelLayout = edgeLabelLayout(
            label,
            path: path,
            fontSize: fontSize,
            among: others,
            clearOf: nodeRects
        ) else {
            return false
        }
        let arrowRect = edgeArrowheadRect(path, fontSize: fontSize)
        if labelLayout.rect.intersects(arrowRect.insetBy(dx: -1, dy: -1)) {
            return true
        }
        if acceptedLabelRects.contains(where: { $0.intersects(labelLayout.rect.insetBy(dx: 1, dy: 1)) }) {
            return true
        }
        if acceptedArrowRects.contains(where: { $0.intersects(labelLayout.rect.insetBy(dx: 1, dy: 1)) }) {
            return true
        }
        let padded = labelLayout.rect.insetBy(dx: 2, dy: 2)
        let start = path.points.first ?? .zero
        return nodeObstacles.contains { obstacle in
            if obstacle.contains(start) || obstacle.contains(tip) { return false }
            return obstacle.intersects(padded)
        }
    }

    private enum RouteAxis: Int, Hashable {
        case none
        case horizontal
        case vertical
    }

    private struct RouteSearchState: Hashable {
        let pointIndex: Int
        let axis: RouteAxis
    }

    private struct RouteQueueEntry {
        let state: RouteSearchState
        let cost: CGFloat
        let estimate: CGFloat
        let serial: Int
    }

    private struct RouteNeighbor {
        let x: Int
        let y: Int
        let axis: RouteAxis
    }

    private struct RouteSegmentUsage {
        private var counts: [RouteSegmentKey: Int] = [:]
        private var horizontalByY: [Int: [RouteSegmentKey]] = [:]
        private var verticalByX: [Int: [RouteSegmentKey]] = [:]

        mutating func register(_ points: [CGPoint]) {
            for (first, second) in zip(points, points.dropFirst()) {
                let key = RouteSegmentKey(first, second)
                if counts[key] == nil {
                    if key.y1 == key.y2 {
                        horizontalByY[key.y1, default: []].append(key)
                    } else if key.x1 == key.x2 {
                        verticalByX[key.x1, default: []].append(key)
                    }
                }
                counts[key, default: 0] += 1
            }
        }

        func usage(from first: CGPoint, to second: CGPoint) -> Int {
            let firstX = Int((first.x * 2).rounded())
            let firstY = Int((first.y * 2).rounded())
            let secondX = Int((second.x * 2).rounded())
            let secondY = Int((second.y * 2).rounded())
            if firstY == secondY {
                let minX = min(firstX, secondX)
                let maxX = max(firstX, secondX)
                return (horizontalByY[firstY] ?? []).reduce(into: 0) { total, key in
                    if minX < key.x2, maxX > key.x1 {
                        total += counts[key] ?? 0
                    }
                }
            }
            if firstX == secondX {
                let minY = min(firstY, secondY)
                let maxY = max(firstY, secondY)
                return (verticalByX[firstX] ?? []).reduce(into: 0) { total, key in
                    if minY < key.y2, maxY > key.y1 {
                        total += counts[key] ?? 0
                    }
                }
            }
            return 0
        }
    }

    private struct RouteSegmentKey: Hashable {
        let x1: Int
        let y1: Int
        let x2: Int
        let y2: Int

        init(_ first: CGPoint, _ second: CGPoint) {
            let firstX = Int((first.x * 2).rounded())
            let firstY = Int((first.y * 2).rounded())
            let secondX = Int((second.x * 2).rounded())
            let secondY = Int((second.y * 2).rounded())
            if firstX < secondX || (firstX == secondX && firstY <= secondY) {
                x1 = firstX
                y1 = firstY
                x2 = secondX
                y2 = secondY
            } else {
                x1 = secondX
                y1 = secondY
                x2 = firstX
                y2 = firstY
            }
        }
    }

    private func obstacleAwareRoute(
        from start: CGPoint,
        to end: CGPoint,
        direction: GraphLayoutDirection,
        obstacles: [CGRect],
        occupiedSegments: RouteSegmentUsage,
        clearance: CGFloat,
        bendPenalty: CGFloat,
        sharedPenaltyMultiplier: CGFloat,
        avoidOccupiedSegments: Bool,
        considerAllObstacles: Bool = false,
        stubs: (CGPoint, CGPoint)? = nil
    ) -> [CGPoint]? {
        let (routeStart, routeEnd) = stubs ?? routePortStubs(
            from: start,
            to: end,
            direction: direction,
            distance: clearance
        )
        let relevantBounds = CGRect(
            x: min(routeStart.x, routeEnd.x),
            y: min(routeStart.y, routeEnd.y),
            width: abs(routeEnd.x - routeStart.x),
            height: abs(routeEnd.y - routeStart.y)
        ).insetBy(dx: -clearance * 12, dy: -clearance * 12)
        let relevantObstacles = considerAllObstacles
            ? obstacles
            : obstacles.filter { $0.intersects(relevantBounds) }

        var xCoordinates = [routeStart.x, routeEnd.x]
        var yCoordinates = [routeStart.y, routeEnd.y]
        for obstacle in relevantObstacles {
            xCoordinates.append(contentsOf: [obstacle.minX, obstacle.maxX])
            yCoordinates.append(contentsOf: [obstacle.minY, obstacle.maxY])
        }
        if let obstacleBounds = relevantObstacles.reduce(nil as CGRect?, { partial, rect in
            partial.map { $0.union(rect) } ?? rect
        }) {
            xCoordinates.append(contentsOf: [
                obstacleBounds.minX - clearance * 2,
                obstacleBounds.maxX + clearance * 2,
            ])
            yCoordinates.append(contentsOf: [
                obstacleBounds.minY - clearance * 2,
                obstacleBounds.maxY + clearance * 2,
            ])
        }

        let isHorizontal = direction == .leftToRight || direction == .rightToLeft
        if isHorizontal {
            yCoordinates.append(contentsOf: [
                routeStart.y - clearance * 2,
                routeStart.y + clearance * 2,
                routeEnd.y - clearance * 2,
                routeEnd.y + clearance * 2,
            ])
        } else {
            xCoordinates.append(contentsOf: [
                routeStart.x - clearance * 2,
                routeStart.x + clearance * 2,
                routeEnd.x - clearance * 2,
                routeEnd.x + clearance * 2,
            ])
        }

        let xs = normalizedRouteCoordinates(xCoordinates)
        let ys = normalizedRouteCoordinates(yCoordinates)
        guard xs.count >= 2, ys.count >= 2, xs.count * ys.count <= 6_400,
              let startX = xs.firstIndex(of: routeStart.x),
              let startY = ys.firstIndex(of: routeStart.y),
              let endX = xs.firstIndex(of: routeEnd.x),
              let endY = ys.firstIndex(of: routeEnd.y)
        else { return nil }

        let pointCount = xs.count * ys.count
        func pointIndex(x: Int, y: Int) -> Int { y * xs.count + x }
        func gridPoint(_ index: Int) -> CGPoint {
            CGPoint(x: xs[index % xs.count], y: ys[index / xs.count])
        }
        func isBlocked(_ point: CGPoint) -> Bool {
            relevantObstacles.contains { obstacleContainsInteriorPoint($0, point: point) }
        }

        var available = Array(repeating: true, count: pointCount)
        for index in 0..<pointCount {
            let point = gridPoint(index)
            available[index] = !isBlocked(point) || point == routeStart || point == routeEnd
        }

        let startIndex = pointIndex(x: startX, y: startY)
        let endIndex = pointIndex(x: endX, y: endY)
        let startState = RouteSearchState(pointIndex: startIndex, axis: .none)
        var distances: [RouteSearchState: CGFloat] = [startState: 0]
        var previous: [RouteSearchState: RouteSearchState] = [:]
        var queue: [RouteQueueEntry] = []
        var serial = 0

        func heuristic(_ point: CGPoint) -> CGFloat {
            abs(point.x - routeEnd.x) + abs(point.y - routeEnd.y)
        }
        pushRouteQueue(
            RouteQueueEntry(state: startState, cost: 0, estimate: heuristic(routeStart), serial: serial),
            into: &queue
        )

        var finalState: RouteSearchState?
        while let entry = popRouteQueue(from: &queue) {
            guard entry.cost <= (distances[entry.state] ?? .greatestFiniteMagnitude) else { continue }
            if entry.state.pointIndex == endIndex {
                finalState = entry.state
                break
            }

            let currentIndex = entry.state.pointIndex
            let xIndex = currentIndex % xs.count
            let yIndex = currentIndex / xs.count
            let candidates = [
                RouteNeighbor(x: xIndex - 1, y: yIndex, axis: .horizontal),
                RouteNeighbor(x: xIndex + 1, y: yIndex, axis: .horizontal),
                RouteNeighbor(x: xIndex, y: yIndex - 1, axis: .vertical),
                RouteNeighbor(x: xIndex, y: yIndex + 1, axis: .vertical),
            ]
            for candidate in candidates {
                let nextX = candidate.x
                let nextY = candidate.y
                let axis = candidate.axis
                guard nextX >= 0, nextX < xs.count, nextY >= 0, nextY < ys.count else { continue }
                let nextIndex = pointIndex(x: nextX, y: nextY)
                guard available[nextIndex] else { continue }
                let currentPoint = gridPoint(currentIndex)
                let nextPoint = gridPoint(nextIndex)
                guard !segmentIntersectsObstacles(currentPoint, nextPoint, obstacles: relevantObstacles) else {
                    continue
                }
                let occupiedUsage = occupiedSegments.usage(from: currentPoint, to: nextPoint)
                if avoidOccupiedSegments, occupiedUsage > 0 { continue }

                let segmentLength = abs(nextPoint.x - currentPoint.x) + abs(nextPoint.y - currentPoint.y)
                let bendCost = entry.state.axis == .none || entry.state.axis == axis ? 0 : bendPenalty
                let sharedCost = CGFloat(occupiedUsage) * bendPenalty * sharedPenaltyMultiplier
                let nextCost = entry.cost + segmentLength + bendCost + sharedCost
                let nextState = RouteSearchState(pointIndex: nextIndex, axis: axis)
                guard nextCost + 0.001 < (distances[nextState] ?? .greatestFiniteMagnitude) else { continue }

                distances[nextState] = nextCost
                previous[nextState] = entry.state
                serial += 1
                pushRouteQueue(
                    RouteQueueEntry(
                        state: nextState,
                        cost: nextCost,
                        estimate: nextCost + heuristic(nextPoint),
                        serial: serial
                    ),
                    into: &queue
                )
            }
        }

        guard var state = finalState else { return nil }
        var reversedPoints = [gridPoint(state.pointIndex)]
        while let predecessor = previous[state] {
            state = predecessor
            reversedPoints.append(gridPoint(state.pointIndex))
        }
        let gridPath = simplifiedOrthogonalPath(reversedPoints.reversed())
        return simplifiedOrthogonalPath([start] + gridPath + [end])
    }

    private func routePortStubs(
        from start: CGPoint,
        to end: CGPoint,
        direction: GraphLayoutDirection,
        distance: CGFloat
    ) -> (CGPoint, CGPoint) {
        switch direction {
        case .topToBottom, .bottomToTop:
            let sign: CGFloat = end.y >= start.y ? 1 : -1
            return (
                CGPoint(x: start.x, y: start.y + sign * distance),
                CGPoint(x: end.x, y: end.y - sign * distance)
            )
        case .leftToRight, .rightToLeft:
            let sign: CGFloat = end.x >= start.x ? 1 : -1
            return (
                CGPoint(x: start.x + sign * distance, y: start.y),
                CGPoint(x: end.x - sign * distance, y: end.y)
            )
        }
    }

    private func safePerimeterRoute(
        from start: CGPoint,
        to end: CGPoint,
        direction: GraphLayoutDirection,
        obstacles: [CGRect],
        clearance: CGFloat,
        laneOrdinal: Int,
        stubs: (CGPoint, CGPoint)? = nil
    ) -> [CGPoint]? {
        let (startStub, endStub) = stubs ?? routePortStubs(
            from: start,
            to: end,
            direction: direction,
            distance: clearance
        )
        let obstacleBounds = obstacles.reduce(nil as CGRect?) { partial, rect in
            partial.map { $0.union(rect) } ?? rect
        } ?? CGRect(
            x: min(start.x, end.x),
            y: min(start.y, end.y),
            width: abs(end.x - start.x),
            height: abs(end.y - start.y)
        )
        let laneOffset = CGFloat(laneOrdinal) * clearance * 2
        let isHorizontal = direction == .leftToRight || direction == .rightToLeft
        let candidates: [[CGPoint]]
        if isHorizontal {
            let top = obstacleBounds.minY - clearance * 2 - laneOffset
            let bottom = obstacleBounds.maxY + clearance * 2 + laneOffset
            candidates = [top, bottom].map { corridorY in
                simplifiedOrthogonalPath([
                    start,
                    startStub,
                    CGPoint(x: startStub.x, y: corridorY),
                    CGPoint(x: endStub.x, y: corridorY),
                    endStub,
                    end,
                ])
            }
        } else {
            let left = obstacleBounds.minX - clearance * 2 - laneOffset
            let right = obstacleBounds.maxX + clearance * 2 + laneOffset
            candidates = [left, right].map { corridorX in
                simplifiedOrthogonalPath([
                    start,
                    startStub,
                    CGPoint(x: corridorX, y: startStub.y),
                    CGPoint(x: corridorX, y: endStub.y),
                    endStub,
                    end,
                ])
            }
        }

        return candidates
            .filter { !pathIntersectsObstacles($0, obstacles: obstacles) }
            .min { routeLength($0) < routeLength($1) }
    }

    private func routeLength(_ points: [CGPoint]) -> CGFloat {
        zip(points, points.dropFirst()).reduce(0) {
            $0 + abs($1.0.x - $1.1.x) + abs($1.0.y - $1.1.y)
        }
    }

    private func normalizedRouteCoordinates(_ values: [CGFloat]) -> [CGFloat] {
        Array(Set(values).sorted())
    }

    private func obstacleContainsInteriorPoint(_ obstacle: CGRect, point: CGPoint) -> Bool {
        let epsilon: CGFloat = 0.1
        return point.x > obstacle.minX + epsilon
            && point.x < obstacle.maxX - epsilon
            && point.y > obstacle.minY + epsilon
            && point.y < obstacle.maxY - epsilon
    }

    private func segmentIntersectsObstacles(
        _ first: CGPoint,
        _ second: CGPoint,
        obstacles: [CGRect]
    ) -> Bool {
        let epsilon: CGFloat = 0.1
        if abs(first.y - second.y) < epsilon {
            let minX = min(first.x, second.x)
            let maxX = max(first.x, second.x)
            return obstacles.contains {
                first.y > $0.minY + epsilon && first.y < $0.maxY - epsilon
                    && maxX > $0.minX + epsilon && minX < $0.maxX - epsilon
            }
        }
        if abs(first.x - second.x) < epsilon {
            let minY = min(first.y, second.y)
            let maxY = max(first.y, second.y)
            return obstacles.contains {
                first.x > $0.minX + epsilon && first.x < $0.maxX - epsilon
                    && maxY > $0.minY + epsilon && minY < $0.maxY - epsilon
            }
        }
        let dx = second.x - first.x
        let dy = second.y - first.y
        let steps = max(4, Int(hypot(dx, dy) / 2))
        return obstacles.contains { obstacle in
            for step in 1..<steps {
                let t = CGFloat(step) / CGFloat(steps)
                let point = CGPoint(x: first.x + dx * t, y: first.y + dy * t)
                if obstacleContainsInteriorPoint(obstacle, point: point) {
                    return true
                }
            }
            return false
        }
    }

    private func pathIntersectsObstacles(_ points: [CGPoint], obstacles: [CGRect]) -> Bool {
        zip(points, points.dropFirst()).contains {
            segmentIntersectsObstacles($0.0, $0.1, obstacles: obstacles)
        }
    }

    private func pathUsesOccupiedSegment(
        _ points: [CGPoint],
        usage: RouteSegmentUsage
    ) -> Bool {
        zip(points, points.dropFirst()).contains {
            usage.usage(from: $0.0, to: $0.1) > 0
        }
    }

    private func simplifiedOrthogonalPath<S: Sequence>(_ points: S) -> [CGPoint]
    where S.Element == CGPoint {
        var result: [CGPoint] = []
        for point in points {
            if result.count >= 2 {
                let first = result[result.count - 2]
                let second = result[result.count - 1]
                let isVertical = abs(first.x - second.x) < 0.1 && abs(second.x - point.x) < 0.1
                let isHorizontal = abs(first.y - second.y) < 0.1 && abs(second.y - point.y) < 0.1
                if isVertical || isHorizontal {
                    result[result.count - 1] = point
                    continue
                }
            }
            if result.last != point {
                result.append(point)
            }
        }
        return result
    }

    private func pushRouteQueue(_ entry: RouteQueueEntry, into queue: inout [RouteQueueEntry]) {
        queue.append(entry)
        var index = queue.count - 1
        while index > 0 {
            let parent = (index - 1) / 2
            guard routeQueueEntry(entry, sortsBefore: queue[parent]) else { break }
            queue[index] = queue[parent]
            index = parent
        }
        queue[index] = entry
    }

    private func popRouteQueue(from queue: inout [RouteQueueEntry]) -> RouteQueueEntry? {
        guard let first = queue.first else { return nil }
        let last = queue.removeLast()
        guard !queue.isEmpty else { return first }

        var index = 0
        while true {
            let left = index * 2 + 1
            guard left < queue.count else { break }
            let right = left + 1
            let child = right < queue.count && routeQueueEntry(queue[right], sortsBefore: queue[left])
                ? right
                : left
            guard routeQueueEntry(queue[child], sortsBefore: last) else { break }
            queue[index] = queue[child]
            index = child
        }
        queue[index] = last
        return first
    }

    private func routeQueueEntry(_ lhs: RouteQueueEntry, sortsBefore rhs: RouteQueueEntry) -> Bool {
        if abs(lhs.estimate - rhs.estimate) > 0.001 {
            return lhs.estimate < rhs.estimate
        }
        return lhs.serial < rhs.serial
    }

    private func layoutSubgraphContents(
        nodes: [GraphLayoutNode],
        edges: [GraphLayoutEdge],
        direction: GraphLayoutDirection,
        nodeSpacing: CGFloat,
        rankSpacing: CGFloat,
        maxWidth: CGFloat
    ) -> GraphLayoutResult {
        let input = GraphLayoutInput(
            nodes: nodes,
            edges: edges,
            direction: direction,
            nodeSpacing: nodeSpacing,
            rankSpacing: rankSpacing
        )
        guard direction == .topToBottom || direction == .bottomToTop else {
            return SugiyamaLayout.layout(input)
        }

        var neighbors = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, Set<String>()) })
        for edge in edges {
            neighbors[edge.from, default: []].insert(edge.to)
            neighbors[edge.to, default: []].insert(edge.from)
        }

        var visited: Set<String> = []
        var components: [[String]] = []
        for node in nodes where visited.insert(node.id).inserted {
            var component = [node.id]
            var head = 0
            while head < component.count {
                let current = component[head]
                head += 1
                for neighbor in (neighbors[current] ?? []).sorted()
                    where visited.insert(neighbor).inserted {
                    component.append(neighbor)
                }
            }
            components.append(component)
        }

        // One or two components remain compact on one rank. Larger groups are
        // shelf-packed to the document width instead of becoming a single very
        // wide row that is illegible when fit to an iPhone viewport.
        guard components.count > 2 else {
            return SugiyamaLayout.layout(input)
        }

        let nodesById = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
        let targetWidth = max(
            nodes.map(\.size.width).max() ?? 1,
            maxWidth - subgraphHorizontalPadding(fontSize: nodeSpacing / 3) * 2
        )
        var positions: [String: CGRect] = [:]
        var cursorX: CGFloat = 0
        var cursorY: CGFloat = 0
        var rowHeight: CGFloat = 0

        for component in components {
            let ids = Set(component)
            let componentNodes = component.compactMap { nodesById[$0] }
            let componentEdges = edges.filter { ids.contains($0.from) && ids.contains($0.to) }
            let result = SugiyamaLayout.layout(GraphLayoutInput(
                nodes: componentNodes,
                edges: componentEdges,
                direction: direction,
                nodeSpacing: nodeSpacing,
                rankSpacing: rankSpacing
            ))
            let size = result.totalSize

            if cursorX > 0, cursorX + size.width > targetWidth {
                cursorX = 0
                cursorY += rowHeight + rankSpacing
                rowHeight = 0
            }
            for (nodeId, rect) in result.nodePositions {
                positions[nodeId] = rect.offsetBy(dx: cursorX, dy: cursorY)
            }
            cursorX += size.width + nodeSpacing
            rowHeight = max(rowHeight, size.height)
        }

        // Placement only; edges are routed once the whole diagram is placed.
        return GraphLayoutResult(
            nodePositions: positions,
            edgePaths: [],
            totalSize: totalSize(for: positions)
        )
    }

    private func makeSubgraphFrameMap(
        _ subgraphs: [FlowSubgraph],
        positions: [String: CGRect],
        fontSize: CGFloat
    ) -> [String: CGRect] {
        var frames: [String: CGRect] = [:]

        func collect(_ subgraph: FlowSubgraph) -> CGRect? {
            var contentRect: CGRect?
            for nodeId in subgraph.nodeIds {
                guard let nodeRect = positions[nodeId] else { continue }
                contentRect = contentRect.map { $0.union(nodeRect) } ?? nodeRect
            }
            for child in subgraph.subgraphs {
                guard let childFrame = collect(child) else { continue }
                contentRect = contentRect.map { $0.union(childFrame) } ?? childFrame
            }
            guard let contentRect else { return nil }

            let horizontalPadding = subgraphHorizontalPadding(fontSize: fontSize)
            let topPadding = subgraphTopPadding(fontSize: fontSize)
            let bottomPadding = subgraphBottomPadding(fontSize: fontSize)
            let frame = CGRect(
                x: contentRect.minX - horizontalPadding,
                y: contentRect.minY - topPadding,
                width: contentRect.width + horizontalPadding * 2,
                height: contentRect.height + topPadding + bottomPadding
            )
            frames[subgraph.id] = frame
            return frame
        }

        for subgraph in subgraphs {
            _ = collect(subgraph)
        }
        return frames
    }

    private func canApplySubgraphDirection(_ subgraph: FlowSubgraph, flowchart: FlowchartDiagram) -> Bool {
        let memberIds = Set(allNodeIds(in: subgraph))
        guard memberIds.count > 1 else { return false }
        for edge in flowchart.edges {
            let fromIsMember = memberIds.contains(edge.from)
            let toIsMember = memberIds.contains(edge.to)
            if fromIsMember != toIsMember {
                return false
            }
        }
        return true
    }

    private enum DiamondVertex {
        case top, right, bottom, left

        func point(in rect: CGRect) -> CGPoint {
            switch self {
            case .top: return CGPoint(x: rect.midX, y: rect.minY)
            case .right: return CGPoint(x: rect.maxX, y: rect.midY)
            case .bottom: return CGPoint(x: rect.midX, y: rect.maxY)
            case .left: return CGPoint(x: rect.minX, y: rect.midY)
            }
        }

        /// Unit vector pointing out of the shape at this vertex.
        var outward: CGVector {
            switch self {
            case .top: return CGVector(dx: 0, dy: -1)
            case .right: return CGVector(dx: 1, dy: 0)
            case .bottom: return CGVector(dx: 0, dy: 1)
            case .left: return CGVector(dx: -1, dy: 0)
            }
        }
    }

    /// Unit vector of the flow: the way ranks advance.
    private func flowVector(_ direction: GraphLayoutDirection) -> CGVector {
        switch direction {
        case .topToBottom: return CGVector(dx: 0, dy: 1)
        case .bottomToTop: return CGVector(dx: 0, dy: -1)
        case .leftToRight: return CGVector(dx: 1, dy: 0)
        case .rightToLeft: return CGVector(dx: -1, dy: 0)
        }
    }

    /// Whether `target` lies wholly past `rect`'s flow-facing side.
    private func isDownstream(_ target: CGRect, of rect: CGRect, direction: GraphLayoutDirection) -> Bool {
        switch direction {
        case .topToBottom: return target.minY >= rect.maxY - 1
        case .bottomToTop: return target.maxY <= rect.minY + 1
        case .leftToRight: return target.minX >= rect.maxX - 1
        case .rightToLeft: return target.maxX <= rect.minX + 1
        }
    }

    /// Room between neighboring branch ends on a diamond's flow-facing side.
    private var diamondPortPitch: CGFloat { 16 }

    /// Where branch `slot` of `count` leaves a diamond: every branch to a
    /// downstream node leaves the side facing the flow, spaced
    /// `diamondPortPitch` apart around the vertex in the order of their
    /// targets, within the middle 60% of that side, and set onto the
    /// slanted outline so it starts on the drawn shape.
    private func diamondFlowExit(
        _ rect: CGRect,
        slot: Int,
        count: Int,
        direction: GraphLayoutDirection
    ) -> CGPoint {
        let across = direction == .leftToRight || direction == .rightToLeft
        let side = across ? rect.height : rect.width
        let pitch = count > 1 ? min(diamondPortPitch, side * 0.6 / CGFloat(count - 1)) : 0
        let offset = (CGFloat(slot) - CGFloat(count - 1) / 2) * pitch
        switch direction {
        case .topToBottom:
            return CGPoint(x: rect.midX + offset, y: rect.maxY - abs(offset) * rect.height / rect.width)
        case .bottomToTop:
            return CGPoint(x: rect.midX + offset, y: rect.minY + abs(offset) * rect.height / rect.width)
        case .leftToRight:
            return CGPoint(x: rect.maxX - abs(offset) * rect.width / rect.height, y: rect.midY + offset)
        case .rightToLeft:
            return CGPoint(x: rect.minX + abs(offset) * rect.width / rect.height, y: rect.midY + offset)
        }
    }

    /// Where an edge from `exit` enters a downstream `target`: its upstream
    /// side, in line with `exit` when the middle 60% of that side reaches
    /// it (so the edge runs straight), else the side's middle. On a diamond
    /// the point is set onto the slanted outline.
    private func flowEntry(
        on target: CGRect,
        from exit: CGPoint,
        isDiamond: Bool,
        direction: GraphLayoutDirection
    ) -> CGPoint {
        let across = direction == .leftToRight || direction == .rightToLeft
        let middle = across ? target.midY : target.midX
        let reach = (across ? target.height : target.width) * 0.3
        let exitCross = across ? exit.y : exit.x
        let offset = abs(exitCross - middle) <= reach ? exitCross - middle : 0
        let inset = isDiamond
            ? abs(offset) * (across ? target.width / target.height : target.height / target.width)
            : 0
        switch direction {
        case .topToBottom: return CGPoint(x: middle + offset, y: target.minY + inset)
        case .bottomToTop: return CGPoint(x: middle + offset, y: target.maxY - inset)
        case .leftToRight: return CGPoint(x: target.minX + inset, y: middle + offset)
        case .rightToLeft: return CGPoint(x: target.maxX - inset, y: middle + offset)
        }
    }

    /// The middle of `rect`'s side facing the flow.
    private func flowSideMiddle(of rect: CGRect, direction: GraphLayoutDirection) -> CGPoint {
        switch direction {
        case .topToBottom: return CGPoint(x: rect.midX, y: rect.maxY)
        case .bottomToTop: return CGPoint(x: rect.midX, y: rect.minY)
        case .leftToRight: return CGPoint(x: rect.maxX, y: rect.midY)
        case .rightToLeft: return CGPoint(x: rect.minX, y: rect.midY)
        }
    }

    private func routeEdges(
        _ edges: [GraphLayoutEdge],
        positions: [String: CGRect],
        direction: GraphLayoutDirection,
        laneSeed: Int = 0,
        nodeShapes: [String: FlowNodeShape] = [:],
        allEdges: [GraphLayoutEdge]? = nil
    ) -> [GraphLayoutEdgePath] {
        let isHorizontal = direction == .leftToRight || direction == .rightToLeft
        let contextEdges = allEdges ?? edges
        var outgoingTargets: [String: [String]] = [:]
        for edge in contextEdges {
            outgoingTargets[edge.from, default: []].append(edge.to)
        }

        return edges.enumerated().compactMap { index, edge in
            guard let fromRect = positions[edge.from], let toRect = positions[edge.to] else { return nil }
            let fromCenter = CGPoint(x: fromRect.midX, y: fromRect.midY)
            let toCenter = CGPoint(x: toRect.midX, y: toRect.midY)
            let fromIsDiamond = nodeShapes[edge.from] == .diamond
            let toIsDiamond = nodeShapes[edge.to] == .diamond

            // A diamond's branches to downstream nodes all leave the side
            // facing the flow and curve into the target's upstream side.
            if fromIsDiamond, isDownstream(toRect, of: fromRect, direction: direction) {
                let flow = flowVector(direction)
                let across = isHorizontal
                var branches: [String] = []
                for target in outgoingTargets[edge.from] ?? [] where !branches.contains(target) {
                    if let rect = positions[target], isDownstream(rect, of: fromRect, direction: direction) {
                        branches.append(target)
                    }
                }
                branches.sort { first, second in
                    let firstCross = across ? positions[first]?.midY ?? 0 : positions[first]?.midX ?? 0
                    let secondCross = across ? positions[second]?.midY ?? 0 : positions[second]?.midX ?? 0
                    return abs(firstCross - secondCross) > 1 ? firstCross < secondCross : first < second
                }
                let exit = diamondFlowExit(
                    fromRect,
                    slot: branches.firstIndex(of: edge.to) ?? 0,
                    count: max(branches.count, 1),
                    direction: direction
                )
                let entry = flowEntry(on: toRect, from: exit, isDiamond: toIsDiamond, direction: direction)
                let points = abs(exit.x - entry.x) <= 1 || abs(exit.y - entry.y) <= 1
                    ? [exit, entry]
                    : cubicConnector(from: exit, leaving: flow, to: entry, entering: flow)
                return GraphLayoutEdgePath(from: edge.from, to: edge.to, points: points, isCubic: points.count == 4)
            }
            // An edge into a downstream diamond meets its upstream side the
            // same way: straight where the slanted outline reaches across.
            if toIsDiamond, isDownstream(toRect, of: fromRect, direction: direction) {
                let flow = flowVector(direction)
                let exit = flowSideMiddle(of: fromRect, direction: direction)
                let entry = flowEntry(on: toRect, from: exit, isDiamond: true, direction: direction)
                let points = abs(exit.x - entry.x) <= 1 || abs(exit.y - entry.y) <= 1
                    ? [exit, entry]
                    : cubicConnector(from: exit, leaving: flow, to: entry, entering: flow)
                return GraphLayoutEdgePath(from: edge.from, to: edge.to, points: points, isCubic: points.count == 4)
            }

            let fromPoint: CGPoint
            let toPoint: CGPoint
            var fromVertex: DiamondVertex?
            var toVertex: DiamondVertex?
            if fromIsDiamond {
                let vertex = diamondVertex(from: fromRect, to: toRect)
                fromVertex = vertex
                fromPoint = vertex.point(in: fromRect)
            } else if isHorizontal {
                fromPoint = fromCenter.x < toCenter.x
                    ? CGPoint(x: fromRect.maxX, y: fromRect.midY)
                    : CGPoint(x: fromRect.minX, y: fromRect.midY)
            } else if fromCenter.y < toCenter.y {
                fromPoint = CGPoint(x: fromRect.midX, y: fromRect.maxY)
            } else {
                fromPoint = CGPoint(x: fromRect.midX, y: fromRect.minY)
            }

            if toIsDiamond {
                let vertex = diamondVertex(from: toRect, to: fromRect)
                toVertex = vertex
                toPoint = vertex.point(in: toRect)
            } else if fromIsDiamond {
                toPoint = facingPort(on: toRect, from: fromPoint)
            } else if isHorizontal {
                toPoint = fromCenter.x < toCenter.x
                    ? CGPoint(x: toRect.minX, y: toRect.midY)
                    : CGPoint(x: toRect.maxX, y: toRect.midY)
            } else if fromCenter.y < toCenter.y {
                toPoint = CGPoint(x: toRect.midX, y: toRect.minY)
            } else {
                toPoint = CGPoint(x: toRect.midX, y: toRect.maxY)
            }

            if abs(fromPoint.x - toPoint.x) <= 1 || abs(fromPoint.y - toPoint.y) <= 1 {
                return GraphLayoutEdgePath(from: edge.from, to: edge.to, points: [fromPoint, toPoint])
            }

            if fromIsDiamond || toIsDiamond {
                let leaving = fromVertex?.outward ?? sideNormal(at: fromPoint, of: fromRect)
                let entering = toVertex.map { CGVector(dx: -$0.outward.dx, dy: -$0.outward.dy) }
                    ?? CGVector(
                        dx: -sideNormal(at: toPoint, of: toRect).dx,
                        dy: -sideNormal(at: toPoint, of: toRect).dy
                    )
                return GraphLayoutEdgePath(
                    from: edge.from,
                    to: edge.to,
                    points: cubicConnector(from: fromPoint, leaving: leaving, to: toPoint, entering: entering),
                    isCubic: true
                )
            }

            var points = [fromPoint]
            let laneStep: CGFloat = 4
            let lanePattern = [0, -1, 1, -2, 2]
            let laneIndex = CGFloat(lanePattern[(index + laneSeed) % lanePattern.count])
            if isHorizontal {
                let midpoint = (fromPoint.x + toPoint.x) / 2
                let maxOffset = abs(toPoint.x - fromPoint.x) * 0.2
                let midRank = midpoint + min(max(laneIndex * laneStep, -maxOffset), maxOffset)
                points.append(CGPoint(x: midRank, y: fromPoint.y))
                points.append(CGPoint(x: midRank, y: toPoint.y))
            } else {
                let midpoint = (fromPoint.y + toPoint.y) / 2
                let maxOffset = abs(toPoint.y - fromPoint.y) * 0.2
                let midRank = midpoint + min(max(laneIndex * laneStep, -maxOffset), maxOffset)
                points.append(CGPoint(x: fromPoint.x, y: midRank))
                points.append(CGPoint(x: toPoint.x, y: midRank))
            }
            points.append(toPoint)
            return GraphLayoutEdgePath(from: edge.from, to: edge.to, points: points)
        }
    }

    /// The vertex facing `other`, for an end that is not a branch to a
    /// downstream node (those use `diamondFlowExit`).
    private func diamondVertex(from rect: CGRect, to other: CGRect) -> DiamondVertex {
        let dx = other.midX - rect.midX
        let dy = other.midY - rect.midY
        let heightAlign = max(8, min(rect.height, other.height) * 0.35)
        let widthAlign = max(8, min(rect.width, other.width) * 0.35)
        if abs(dy) <= heightAlign {
            return dx < 0 ? .left : .right
        }
        if abs(dx) <= widthAlign {
            return dy < 0 ? .top : .bottom
        }
        if abs(dx) >= abs(dy) * 0.35 {
            return dx < 0 ? .left : .right
        }
        return dy < 0 ? .top : .bottom
    }

    private func facingPort(on rect: CGRect, from point: CGPoint) -> CGPoint {
        let dx = point.x - rect.midX
        let dy = point.y - rect.midY
        if abs(dx) > abs(dy) {
            return CGPoint(x: point.x < rect.midX ? rect.minX : rect.maxX, y: rect.midY)
        }
        return CGPoint(x: rect.midX, y: point.y < rect.midY ? rect.minY : rect.maxY)
    }

    /// Outward unit normal of the rect side that `point` lies on.
    private func sideNormal(at point: CGPoint, of rect: CGRect) -> CGVector {
        let distances: [(CGFloat, CGVector)] = [
            (abs(point.y - rect.minY), CGVector(dx: 0, dy: -1)),
            (abs(point.x - rect.maxX), CGVector(dx: 1, dy: 0)),
            (abs(point.y - rect.maxY), CGVector(dx: 0, dy: 1)),
            (abs(point.x - rect.minX), CGVector(dx: -1, dy: 0)),
        ]
        return distances.min { $0.0 < $1.0 }?.1 ?? CGVector(dx: 0, dy: 1)
    }

    /// Control points of one cubic curve that leaves `from` heading
    /// `leaving` and arrives at `to` heading `entering` (both unit vectors),
    /// so it meets both ends square to their sides. Each handle reaches
    /// half the way the curve travels along its own end's heading, an even
    /// S; a curve that runs far across for its length turns sooner (down
    /// to a quarter at sixteen times as far across), so it crosses in a
    /// straighter line instead of bulging. Pele draws its S-curves the same
    /// way.
    private func cubicConnector(
        from: CGPoint,
        leaving: CGVector,
        to: CGPoint,
        entering: CGVector
    ) -> [CGPoint] {
        let dx = to.x - from.x
        let dy = to.y - from.y
        func handle(_ heading: CGVector) -> CGFloat {
            let along = abs(dx * heading.dx + dy * heading.dy)
            let across = abs(dx * heading.dy - dy * heading.dx)
            let ease = max(0.25, min(0.5, 4 * along / max(across, 1)))
            return max(along * ease, 8)
        }
        let start = handle(leaving)
        let end = handle(entering)
        return [
            from,
            CGPoint(x: from.x + leaving.dx * start, y: from.y + leaving.dy * start),
            CGPoint(x: to.x - entering.dx * end, y: to.y - entering.dy * end),
            to,
        ]
    }

    /// Cubic Bézier point at `t`.
    private func cubicPoint(_ points: [CGPoint], at t: CGFloat) -> CGPoint {
        let u = 1 - t
        let a = u * u * u, b = 3 * u * u * t, c = 3 * u * t * t, d = t * t * t
        return CGPoint(
            x: a * points[0].x + b * points[1].x + c * points[2].x + d * points[3].x,
            y: a * points[0].y + b * points[1].y + c * points[2].y + d * points[3].y
        )
    }

    /// The edge as drawn, as a polyline: a cubic is flattened, a polyline
    /// is returned as is. Obstacle checks and label sliding follow this.
    private func inkPolyline(_ path: GraphLayoutEdgePath) -> [CGPoint] {
        guard path.isCubic, path.points.count == 4 else { return path.points }
        let steps = 24
        return (0 ... steps).map { cubicPoint(path.points, at: CGFloat($0) / CGFloat(steps)) }
    }

    private func totalSize(for positions: [String: CGRect]) -> CGSize {
        var maxX: CGFloat = 0
        var maxY: CGFloat = 0
        for rect in positions.values {
            maxX = max(maxX, rect.maxX)
            maxY = max(maxY, rect.maxY)
        }
        return CGSize(width: maxX, height: maxY)
    }

    // MARK: - Shape padding

    /// Add shape-specific padding around text.
    private func padForShape(_ textSize: CGSize, shape: FlowNodeShape, fontSize: CGFloat) -> CGSize {
        let hPad: CGFloat
        let vPad: CGFloat

        switch shape {
        case .diamond:
            // Diamonds need extra padding because text is inscribed in a rotated square.
            hPad = textSize.height + fontSize * 2
            vPad = textSize.width * 0.4 + fontSize
        case .hexagon:
            hPad = fontSize * 3
            vPad = fontSize * 1.5
        case .circle:
            // Circle: make it square with padding.
            let maxDim = max(textSize.width, textSize.height)
            return CGSize(width: maxDim + fontSize * 2, height: maxDim + fontSize * 2)
        case .stadium:
            hPad = fontSize * 2.5
            vPad = fontSize * 1.2
        default:
            hPad = fontSize * 1.5
            vPad = fontSize * 1.0
        }

        return CGSize(width: textSize.width + hPad, height: textSize.height + vPad)
    }

    // MARK: - Placeholder

    func placeholderLayout(
        text: String,
        configuration: RenderConfiguration
    ) -> FlowchartLayout {
        FlowchartLayout(
            graphResult: GraphLayoutResult(nodePositions: [:], edgePaths: [], totalSize: .zero),
            flowchart: .empty,
            subgraphFrames: [:],
            nodeLabels: [:],
            nodeShapes: [:],
            edgeLabels: [:],
            edgeStyles: [:],
            edgeIds: [:],
            edgeKeys: [],
            edgeStyleDirectives: [:],
            edgeEndpointSubgraphs: [:],
            classDefs: [:],
            styleDirectives: [:],
            fontSize: configuration.fontSize,
            theme: configuration.theme,
            isPlaceholder: true,
            placeholderText: text,
            customDraw: nil,
            customSize: nil
        )
    }

    // MARK: - Drawing: Placeholder

    private func drawPlaceholder(
        _ layout: FlowchartLayout,
        in ctx: CGContext,
        at origin: CGPoint
    ) {
        let text = layout.placeholderText ?? ""
        let font = CTFontCreateWithName("Helvetica" as CFString, layout.fontSize, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: layout.theme.foregroundDim,
        ]
        let attrString = NSAttributedString(string: text, attributes: attributes)
        let line = CTLineCreateWithAttributedString(attrString)

        MermaidTextUtils.drawCTLine(line, at: CGPoint(x: origin.x + 10, y: origin.y + 10), fontSize: 14, in: ctx)
    }

    // MARK: - Drawing: Flowchart

    /// Everything `drawFlowchart` paints, resolved once at layout time in
    /// content coordinates: style colors, shape and edge paths, arrowheads,
    /// label placement, and typeset text. CTLine and CGPath are immutable once
    /// built, so drawing the plan from any thread is safe.
    struct FlowDrawPlan: @unchecked Sendable {
        fileprivate struct Subgraph {
            let rect: CGRect
            let fill: CGColor
            let stroke: CGColor
            let lineWidth: CGFloat
            let regionCount: Int
            let title: MermaidPreparedText?
            let titleRect: CGRect
            /// The title could not move clear of every edge in its band, so
            /// it is painted after the edges on a backing in the cluster fill:
            /// a crossing edge passes behind the text, never over it.
            let titleBacking: CGRect?
        }

        fileprivate struct Edge {
            let path: CGPath
            let color: CGColor
            let lineWidth: CGFloat
            let dash: [CGFloat]?
            /// Filled triangle (tip, left, right) for styles with an arrowhead.
            let arrowhead: [CGPoint]?
        }

        fileprivate struct Label {
            let rect: CGRect
            let text: MermaidPreparedText
        }

        fileprivate struct Node {
            let shape: FlowNodeShape
            let rect: CGRect
            let path: CGPath
            let fill: CGColor
            let stroke: CGColor
            let lineWidth: CGFloat
            let label: MermaidPreparedText
        }

        fileprivate let contentBounds: CGRect
        /// Parents before their children, so nested clusters paint on top.
        fileprivate let subgraphs: [Subgraph]
        fileprivate let edges: [Edge]
        fileprivate let labels: [Label]
        fileprivate let nodes: [Node]
    }

    private func makeDrawPlan(
        _ layout: FlowchartLayout,
        contentBounds: CGRect,
        labelLayouts: [Int: EdgeLabelLayout]
    ) -> FlowDrawPlan {
        let theme = layout.theme
        let fontSize = layout.fontSize

        var subgraphs: [FlowDrawPlan.Subgraph] = []
        let defaultSubgraphFill = subgraphFillColor(theme: theme)
        let defaultSubgraphStroke = subgraphStrokeColor(theme: theme)
        let titleFontSize = fontSize * 0.85
        let titleFont = CTFontCreateWithName("Helvetica-Bold" as CFString, titleFontSize, nil)
        let edgeInk = layout.graphResult.edgePaths.map(\.points).filter { $0.count >= 2 }
        func collect(_ subgraph: FlowSubgraph) {
            guard let rect = subgraphFrame(subgraph, layout: layout) else { return }
            let style = layout.styleDirectives[subgraph.id] ?? [:]
            let title = subgraph.title ?? subgraph.id
            let band = CGRect(
                x: rect.minX + 10,
                y: rect.minY + 4,
                width: max(1, rect.width - 20),
                height: max(fontSize * 1.4, subgraphTitleHeight(fontSize: fontSize) - 6)
            )
            // A title wider than its cluster is cut to the band, so neither
            // the text nor its backing reaches past the cluster's edges.
            let titleText = title.isEmpty ? nil : MermaidPreparedText(
                title,
                font: titleFont,
                fontSize: titleFontSize,
                color: parseStyleColor(style["color"], theme: theme) ?? theme.foreground,
                isMarkdown: subgraph.isMarkdown
            ).truncated(toWidth: band.width)
            let placement = titleText.map {
                subgraphTitlePlacement($0.size, in: band, cluster: rect, avoiding: edgeInk)
            }
            subgraphs.append(FlowDrawPlan.Subgraph(
                rect: rect,
                fill: parseStyleColor(style["fill"], theme: theme) ?? defaultSubgraphFill,
                stroke: parseStyleColor(style["stroke"], theme: theme) ?? defaultSubgraphStroke,
                lineWidth: parseLineWidth(style["stroke-width"]) ?? 1,
                regionCount: subgraph.regionCount,
                title: titleText,
                titleRect: placement?.rect ?? band,
                titleBacking: placement?.backing
            ))
            subgraph.subgraphs.forEach(collect)
        }
        layout.flowchart.subgraphs.forEach(collect)

        var edges: [FlowDrawPlan.Edge] = []
        var labels: [FlowDrawPlan.Label] = []
        for (index, edgePath) in layout.graphResult.edgePaths.enumerated() {
            if let labelLayout = labelLayouts[index],
               let label = layout.edgeLabels[edgeKey(layout, index: index)] {
                labels.append(FlowDrawPlan.Label(
                    rect: labelLayout.rect,
                    text: MermaidPreparedText(
                        label,
                        font: labelLayout.font,
                        fontSize: labelLayout.fontSize,
                        color: theme.foreground,
                        isMarkdown: index < layout.flowchart.edges.count
                            && layout.flowchart.edges[index].isMarkdown
                    )
                ))
            }
            let key = edgeKey(layout, index: index)
            let style = layout.edgeStyles[key] ?? .arrow
            let points = edgePath.points
            guard points.count >= 2, style != .invisible else { continue }
            let styleProperties = layout.edgeStyleDirectives[key] ?? [:]
            let color = parseStyleColor(styleProperties["stroke"], theme: theme) ?? theme.foreground
            let parsedDash = parseDashArray(styleProperties["stroke-dasharray"])
            edges.append(FlowDrawPlan.Edge(
                path: edgeDrawingPath(edgePath),
                color: color,
                lineWidth: edgeStrokeWidth(style: style, styleProperties: styleProperties),
                dash: style == .dotted ? (parsedDash ?? [4, 4]) : parsedDash,
                arrowhead: style.hasArrowhead
                    ? arrowheadTriangle(at: points[points.count - 1], from: points[points.count - 2], size: fontSize * 0.6)
                    : nil
            ))
        }

        var nodes: [FlowDrawPlan.Node] = []
        let nodeFont = CTFontCreateWithName("Helvetica" as CFString, fontSize, nil)
        var seen: Set<String> = []
        for node in layout.flowchart.nodes where seen.insert(node.id).inserted {
            guard let rect = layout.graphResult.nodePositions[node.id] else { continue }
            let shape = layout.nodeShapes[node.id] ?? .default
            let style = layout.styleDirectives[node.id] ?? [:]
            let fill = parseStyleColor(style["fill"], theme: theme) ?? theme.background
            nodes.append(FlowDrawPlan.Node(
                shape: shape,
                rect: rect,
                path: nodeShapePath(shape, rect: rect),
                fill: fill,
                stroke: parseStyleColor(style["stroke"], theme: theme) ?? theme.foreground,
                lineWidth: parseLineWidth(style["stroke-width"]) ?? 1.5,
                label: MermaidPreparedText(
                    layout.nodeLabels[node.id] ?? node.id,
                    font: nodeFont,
                    fontSize: fontSize,
                    color: MermaidShapes.contrastingTextColor(on: fill, theme: theme),
                    isMarkdown: node.isMarkdown
                )
            ))
        }

        return FlowDrawPlan(
            contentBounds: contentBounds,
            subgraphs: subgraphs,
            edges: edges,
            labels: labels,
            nodes: nodes
        )
    }

    /// Where a cluster title sits in its band: centered, unless an edge that
    /// enters or leaves the cluster runs through the centered text (common
    /// once a diagram runs top to bottom); then the left or right end of the
    /// band, whichever is clear. When no spot is clear (a cluster too narrow
    /// to step aside), the title stays centered with a backing rect so the
    /// edge is painted behind it.
    private func subgraphTitlePlacement(
        _ size: CGSize,
        in band: CGRect,
        cluster: CGRect,
        avoiding edges: [[CGPoint]]
    ) -> (rect: CGRect, backing: CGRect?) {
        let width = min(size.width, band.width)
        let candidates = [band.midX - width / 2, band.minX, band.maxX - width].map {
            CGRect(x: $0, y: band.minY, width: width, height: band.height)
        }
        let clearance: CGFloat = 3
        if let clear = candidates.first(where: { candidate in
            let obstacle = [candidate.insetBy(dx: -clearance, dy: 0)]
            return !edges.contains { pathIntersectsObstacles($0, obstacles: obstacle) }
        }) {
            return (clear, nil)
        }
        let rect = candidates[0]
        let text = CGRect(
            x: rect.midX - size.width / 2,
            y: rect.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
        return (rect, text.insetBy(dx: -clearance, dy: -1).intersection(cluster))
    }

    private func edgeKey(_ layout: FlowchartLayout, index: Int) -> String {
        if index < layout.edgeKeys.count { return layout.edgeKeys[index] }
        let path = layout.graphResult.edgePaths[index]
        return "\(path.from)->\(path.to)"
    }

    private func drawFlowchart(
        _ layout: FlowchartLayout,
        in ctx: CGContext,
        at origin: CGPoint
    ) {
        let plan = layout.drawPlan ?? {
            let labels = edgeLabelLayouts(layout)
            return makeDrawPlan(
                layout,
                contentBounds: flowchartContentBounds(layout, labelLayouts: labels),
                labelLayouts: labels
            )
        }()
        let padding: CGFloat = flowchartOuterPadding
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.translateBy(
            x: origin.x + padding - plan.contentBounds.minX,
            y: origin.y + padding - plan.contentBounds.minY
        )

        // Subgraph/composite-state containers behind the graph content.
        // Mermaid v11 clusters are solid filled rectangles with a top label.
        for subgraph in plan.subgraphs {
            ctx.saveGState()
            ctx.setFillColor(subgraph.fill)
            ctx.setStrokeColor(subgraph.stroke)
            ctx.setLineWidth(subgraph.lineWidth)
            ctx.addRect(subgraph.rect)
            ctx.drawPath(using: .fillStroke)
            ctx.restoreGState()
            if subgraph.regionCount > 0 {
                drawSubgraphRegions(
                    count: subgraph.regionCount,
                    in: subgraph.rect,
                    color: layout.theme.foregroundDim,
                    fontSize: layout.fontSize,
                    ctx: ctx
                )
            }
            if subgraph.titleBacking == nil {
                subgraph.title?.draw(centeredIn: subgraph.titleRect, in: ctx)
            }
        }

        // Strokes, then arrowheads, then labels. Interleaving let later shared
        // trunks paint across earlier labels and other arrowhead envelopes.
        for edge in plan.edges {
            ctx.saveGState()
            ctx.setStrokeColor(edge.color)
            ctx.setLineWidth(edge.lineWidth)
            if let dash = edge.dash {
                ctx.setLineDash(phase: 0, lengths: dash)
            }
            ctx.addPath(edge.path)
            ctx.strokePath()
            ctx.restoreGState()
        }
        for edge in plan.edges {
            guard let triangle = edge.arrowhead else { continue }
            ctx.setFillColor(edge.color)
            ctx.addLines(between: triangle)
            ctx.closePath()
            ctx.fillPath()
        }
        for subgraph in plan.subgraphs {
            guard let backing = subgraph.titleBacking, let title = subgraph.title else { continue }
            ctx.setFillColor(subgraph.fill)
            ctx.fill(backing)
            title.draw(centeredIn: subgraph.titleRect, in: ctx)
        }
        ctx.setFillColor(layout.theme.background)
        for label in plan.labels {
            // Background behind the label for readability.
            ctx.fill(label.rect)
            label.text.drawCentered(at: CGPoint(x: label.rect.minX + 3, y: label.rect.minY + 2), in: ctx)
        }

        for node in plan.nodes {
            ctx.saveGState()
            ctx.setLineWidth(node.lineWidth)
            ctx.setStrokeColor(node.stroke)
            ctx.setFillColor(node.fill)
            ctx.addPath(node.path)
            ctx.drawPath(using: .fillStroke)
            drawNodeShapeOverlays(node.shape, rect: node.rect, in: ctx)
            ctx.restoreGState()
            node.label.draw(centeredIn: node.rect, in: ctx)
        }
    }

    private func drawSubgraphRegions(
        count: Int,
        in rect: CGRect,
        color: CGColor,
        fontSize: CGFloat,
        ctx: CGContext
    ) {
        guard count > 0 else { return }
        ctx.saveGState()
        ctx.setStrokeColor(color)
        ctx.setLineWidth(1)
        ctx.setLineDash(phase: 0, lengths: [4, 4])

        let contentTop = rect.minY + fontSize * 2
        let availableHeight = max(1, rect.maxY - contentTop)
        for index in 1 ... count {
            let y = contentTop + availableHeight * CGFloat(index) / CGFloat(count + 1)
            ctx.move(to: CGPoint(x: rect.minX + 8, y: y))
            ctx.addLine(to: CGPoint(x: rect.maxX - 8, y: y))
        }
        ctx.strokePath()
        ctx.restoreGState()
    }

    private var flowchartOuterPadding: CGFloat { 20 }

    /// Edge label placement by edge path index, for edges that have a label.
    private func edgeLabelLayouts(_ layout: FlowchartLayout) -> [Int: EdgeLabelLayout] {
        var result: [Int: EdgeLabelLayout] = [:]
        for (index, path) in layout.graphResult.edgePaths.enumerated() {
            let key = index < layout.edgeKeys.count
                ? layout.edgeKeys[index]
                : "\(path.from)->\(path.to)"
            guard let label = layout.edgeLabels[key],
                  let labelLayout = edgeLabelLayout(
                      label,
                      path: path,
                      fontSize: layout.fontSize,
                      isMarkdown: index < layout.flowchart.edges.count
                          && layout.flowchart.edges[index].isMarkdown,
                      among: layout.graphResult.edgePaths,
                      clearOf: Array(layout.graphResult.nodePositions.values)
                  ) else { continue }
            result[index] = labelLayout
        }
        alignFanOutLabels(&result, layout: layout)
        return result
    }

    /// Labels on a fan-out (two or more labelled edges from one node into
    /// one rank) share one line across the flow, as near halfway between the
    /// node and the rank as stays clear, each where its own edge crosses
    /// that line, so the branches read as a set instead of sitting at uneven
    /// depths. A line is used only when every moved label clears every node
    /// box, arrowhead and other label, and every other edge's line (a shared
    /// fan-out bus runs right along the halfway line); with none, each label
    /// keeps the place `edgeLabelLayout` gave it.
    private func alignFanOutLabels(_ labels: inout [Int: EdgeLabelLayout], layout: FlowchartLayout) {
        let paths = layout.graphResult.edgePaths
        let nodes = layout.graphResult.nodePositions
        var fanOuts: [String: [Int]] = [:]
        for index in labels.keys.sorted() where paths[index].from != paths[index].to {
            fanOuts[paths[index].from, default: []].append(index)
        }
        // Sources in a fixed order: an aligned set is an obstacle to the next.
        for source in fanOuts.keys.sorted() {
            guard let members = fanOuts[source], members.count >= 2,
                  let from = nodes[source] else { continue }
            let targets = members.compactMap { nodes[paths[$0].to] }
            guard targets.count == members.count else { continue }
            // The line runs across the flow: `along` reads a point's
            // position in the flow, `entry` the side of a target it enters.
            let along: (CGPoint) -> CGFloat
            let entries: [CGFloat]
            let exit: CGFloat
            if targets.allSatisfy({ $0.minY >= from.maxY }) {
                (along, entries, exit) = ({ $0.y }, targets.map(\.minY), from.maxY)
            } else if targets.allSatisfy({ $0.maxY <= from.minY }) {
                (along, entries, exit) = ({ $0.y }, targets.map(\.maxY), from.minY)
            } else if targets.allSatisfy({ $0.minX >= from.maxX }) {
                (along, entries, exit) = ({ $0.x }, targets.map(\.minX), from.maxX)
            } else if targets.allSatisfy({ $0.maxX <= from.minX }) {
                (along, entries, exit) = ({ $0.x }, targets.map(\.maxX), from.minX)
            } else {
                continue
            }
            guard let entry = entries.first,
                  entries.allSatisfy({ abs($0 - entry) < 1 }) else { continue }
            /// The fan-out's labels on the line `fraction` of the way from
            /// the source to the rank, or nil when one would not be clear.
            func aligned(at fraction: CGFloat) -> [Int: EdgeLabelLayout]? {
                let line = exit + (entry - exit) * fraction
                var moved: [Int: EdgeLabelLayout] = [:]
                for index in members {
                    guard let label = labels[index],
                          let point = crossing(of: inkPolyline(paths[index]), at: line, along: along)
                    else { return nil }
                    moved[index] = EdgeLabelLayout(
                        rect: CGRect(
                            x: point.x - label.rect.width / 2,
                            y: point.y - label.rect.height / 2,
                            width: label.rect.width,
                            height: label.rect.height
                        ),
                        textSize: label.textSize,
                        font: label.font,
                        fontSize: label.fontSize
                    )
                }
                let others = labels.filter { moved[$0.key] == nil }.map(\.value.rect)
                // Arrowhead envelopes, as drawn (`arrowheadTriangle`, size 0.6 em).
                let arrowSize = layout.fontSize * 0.6
                let arrowheads = paths.compactMap(\.points.last).map {
                    CGRect(x: $0.x - arrowSize, y: $0.y - arrowSize, width: arrowSize * 2, height: arrowSize * 2)
                }
                let placed = moved.sorted { $0.key < $1.key }
                let clear = placed.enumerated().allSatisfy { offset, item in
                    let rect = item.value.rect
                    let padded = rect.insetBy(dx: -2, dy: -2)
                    return !nodes.values.contains { $0.intersects(padded) }
                        && !others.contains { $0.intersects(rect) }
                        && !arrowheads.contains { $0.intersects(padded) }
                        && !placed[(offset + 1)...].contains { $0.value.rect.intersects(rect) }
                        && !paths.indices.contains { other in
                            other != item.key
                                && pathIntersectsObstacles(inkPolyline(paths[other]), obstacles: [rect])
                        }
                }
                return clear ? moved : nil
            }
            // Halfway first, then a little toward either end.
            for fraction: CGFloat in [0.5, 0.6, 0.4, 0.7, 0.3] {
                guard let moved = aligned(at: fraction) else { continue }
                labels.merge(moved) { _, new in new }
                break
            }
        }
    }

    /// Where `ink` first reaches `line` along the flow, `along` reading a
    /// point's position in it. Nil when the edge never crosses it.
    private func crossing(
        of ink: [CGPoint],
        at line: CGFloat,
        along: (CGPoint) -> CGFloat
    ) -> CGPoint? {
        for (first, second) in zip(ink, ink.dropFirst()) {
            let start = along(first), end = along(second)
            guard min(start, end) <= line, line <= max(start, end) else { continue }
            let t = end == start ? 0 : (line - start) / (end - start)
            return CGPoint(x: first.x + (second.x - first.x) * t, y: first.y + (second.y - first.y) * t)
        }
        return nil
    }

    private func flowchartContentBounds(
        _ layout: FlowchartLayout,
        labelLayouts: [Int: EdgeLabelLayout]? = nil
    ) -> CGRect {
        if let plan = layout.drawPlan { return plan.contentBounds }
        guard !layout.graphResult.nodePositions.isEmpty else { return .zero }
        var bounds = CGRect(origin: .zero, size: layout.graphResult.totalSize)
        for subgraph in layout.flowchart.subgraphs {
            guard let frame = subgraphFrame(subgraph, layout: layout) else { continue }
            bounds = bounds.union(frame)
        }
        let edgeMargin = max(2, layout.fontSize * 0.7)
        for point in layout.graphResult.edgePaths.flatMap(\.points) {
            bounds = bounds.union(CGRect(
                x: point.x - edgeMargin,
                y: point.y - edgeMargin,
                width: edgeMargin * 2,
                height: edgeMargin * 2
            ))
        }
        for labelLayout in (labelLayouts ?? edgeLabelLayouts(layout)).values {
            bounds = bounds.union(labelLayout.rect)
        }
        return bounds
    }

    private func subgraphFrame(_ subgraph: FlowSubgraph, layout: FlowchartLayout) -> CGRect? {
        layout.subgraphFrames[subgraph.id]
    }

    // Subgraph padding is baked into `subgraphFrames` at layout time, so a
    // tight layout draws correctly with any renderer instance. The title
    // height is drawn from, so it never changes with fitting.
    private func subgraphHorizontalPadding(fontSize: CGFloat) -> CGFloat {
        fit.tight ? max(12, fontSize) : max(24, fontSize * 2)
    }

    private func subgraphTopPadding(fontSize: CGFloat) -> CGFloat {
        fit.tight
            ? subgraphTitleHeight(fontSize: fontSize) + fontSize * 0.5
            : max(32, subgraphTitleHeight(fontSize: fontSize) + fontSize)
    }

    private func subgraphBottomPadding(fontSize: CGFloat) -> CGFloat {
        fit.tight ? max(12, fontSize) : max(24, fontSize * 1.8)
    }

    private func subgraphTitleHeight(fontSize: CGFloat) -> CGFloat {
        max(22, fontSize * 1.7)
    }

    private func subgraphFillColor(theme: RenderTheme) -> CGColor {
        guard let background = MermaidShapes.sRGBComponents(theme.background) else {
            return theme.background
        }
        let luminance = MermaidShapes.relativeLuminance(
            red: background.red,
            green: background.green,
            blue: background.blue
        )
        let amount: CGFloat = luminance < 0.5 ? 0.18 : 0.06
        return blendColor(theme.foreground, over: theme.background, amount: amount) ?? theme.background
    }

    private func subgraphStrokeColor(theme: RenderTheme) -> CGColor {
        theme.foregroundDim.copy(alpha: 0.55) ?? theme.foregroundDim
    }

    private func edgePathAdjustedForSubgraphEndpoints(
        _ edgePath: GraphLayoutEdgePath,
        spec: LayoutEdgeSpec,
        subgraphFrames: [String: CGRect]
    ) -> GraphLayoutEdgePath {
        var points = edgePath.points
        if let fromSubgraph = spec.fromSubgraph,
           let frame = subgraphFrames[fromSubgraph] {
            points = pathClippedLeavingFrame(points, frame: frame)
        }
        if let toSubgraph = spec.toSubgraph,
           let frame = subgraphFrames[toSubgraph] {
            points = Array(pathClippedLeavingFrame(Array(points.reversed()), frame: frame).reversed())
        }
        if edgePath.isCubic {
            // A curve keeps its four control points: clipping may only move
            // an end along its straight first or last handle.
            return GraphLayoutEdgePath(
                from: edgePath.from,
                to: edgePath.to,
                points: points.count == 4 ? points : edgePath.points,
                isCubic: true
            )
        }
        return GraphLayoutEdgePath(
            from: edgePath.from,
            to: edgePath.to,
            points: simplifiedOrthogonalPath(points)
        )
    }

    private func pathClippedLeavingFrame(_ points: [CGPoint], frame: CGRect) -> [CGPoint] {
        guard points.count >= 2 else { return points }
        for index in 0..<(points.count - 1) {
            let first = points[index]
            let second = points[index + 1]
            guard frame.contains(first), !frame.contains(second),
                  let boundary = orthogonalBoundaryIntersection(
                      from: first,
                      to: second,
                      frame: frame
                  ) else { continue }
            return [boundary] + Array(points[(index + 1)...])
        }
        return points
    }

    private func orthogonalBoundaryIntersection(
        from first: CGPoint,
        to second: CGPoint,
        frame: CGRect
    ) -> CGPoint? {
        let epsilon: CGFloat = 0.1
        if abs(first.x - second.x) < epsilon {
            return CGPoint(
                x: first.x,
                y: second.y < frame.minY ? frame.minY : frame.maxY
            )
        }
        if abs(first.y - second.y) < epsilon {
            return CGPoint(
                x: second.x < frame.minX ? frame.minX : frame.maxX,
                y: first.y
            )
        }
        return nil
    }

    // MARK: - Node shapes

    private func drawNodeShapeOverlays(_ shape: FlowNodeShape, rect: CGRect, in ctx: CGContext) {
        switch shape {
        case .doubleCircle:
            ctx.addEllipse(in: rect.insetBy(dx: 4, dy: 4))
            ctx.strokePath()
        case .crossedCircle:
            ctx.move(to: CGPoint(x: rect.minX + rect.width * 0.28, y: rect.minY + rect.height * 0.28))
            ctx.addLine(to: CGPoint(x: rect.maxX - rect.width * 0.28, y: rect.maxY - rect.height * 0.28))
            ctx.move(to: CGPoint(x: rect.maxX - rect.width * 0.28, y: rect.minY + rect.height * 0.28))
            ctx.addLine(to: CGPoint(x: rect.minX + rect.width * 0.28, y: rect.maxY - rect.height * 0.28))
            ctx.strokePath()
        case .dividedRectangle:
            ctx.move(to: CGPoint(x: rect.minX, y: rect.minY + rect.height * 0.35))
            ctx.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + rect.height * 0.35))
            ctx.strokePath()
        case .windowPane:
            ctx.move(to: CGPoint(x: rect.midX, y: rect.minY))
            ctx.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
            ctx.move(to: CGPoint(x: rect.minX, y: rect.midY))
            ctx.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            ctx.strokePath()
        case .datastore:
            ctx.move(to: CGPoint(x: rect.minX, y: rect.minY + rect.height * 0.2))
            ctx.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + rect.height * 0.2))
            ctx.move(to: CGPoint(x: rect.minX, y: rect.maxY - rect.height * 0.2))
            ctx.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - rect.height * 0.2))
            ctx.strokePath()
        case .linedCylinder, .linedDocument:
            for fraction in [CGFloat(0.35), CGFloat(0.5), CGFloat(0.65)] {
                let y = rect.minY + rect.height * fraction
                ctx.move(to: CGPoint(x: rect.minX + rect.width * 0.18, y: y))
                ctx.addLine(to: CGPoint(x: rect.maxX - rect.width * 0.18, y: y))
            }
            ctx.strokePath()
        default:
            break
        }
    }

    private func nodeShapePath(_ shape: FlowNodeShape, rect: CGRect) -> CGPath {
        switch shape {
        case .rectangle, .default, .dividedRectangle, .windowPane:
            return CGPath(roundedRect: rect, cornerWidth: 4, cornerHeight: 4, transform: nil)
        case .rounded:
            return CGPath(roundedRect: rect, cornerWidth: 8, cornerHeight: 8, transform: nil)
        case .stadium, .delay:
            let radius = rect.height / 2
            return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        case .diamond:
            return diamondPath(rect)
        case .hexagon:
            return MermaidShapes.hexagonPath(rect)
        case .circle, .filledCircle:
            return CGPath(ellipseIn: rect, transform: nil)
        case .cylindrical, .linedCylinder:
            return CGPath(roundedRect: rect, cornerWidth: 6, cornerHeight: 6, transform: nil)
        case .horizontalCylinder:
            return CGPath(roundedRect: rect, cornerWidth: rect.height * 0.5, cornerHeight: rect.height * 0.5, transform: nil)
        case .subroutine:
            return subroutinePath(rect)
        case .asymmetric, .odd:
            return asymmetricPath(rect)
        case .parallelogram:
            return parallelogramPath(rect)
        case .parallelogramAlt, .slopedRectangle:
            return parallelogramAltPath(rect)
        case .trapezoid:
            return trapezoidPath(rect)
        case .trapezoidAlt:
            return trapezoidAltPath(rect)
        case .doubleCircle, .crossedCircle:
            return CGPath(ellipseIn: rect, transform: nil)
        case .bang:
            return bangPath(rect)
        case .notchedRectangle:
            return notchedRectanglePath(rect)
        case .cloud:
            return cloudPath(rect)
        case .hourglass, .bowTieRectangle:
            return hourglassPath(rect)
        case .bolt:
            return boltPath(rect)
        case .brace:
            return bracePath(rect, rightSide: false)
        case .braceRight:
            return bracePath(rect, rightSide: true)
        case .braces:
            return bracesPath(rect)
        case .datastore:
            return datastorePath(rect)
        case .curvedTrapezoid:
            return curvedTrapezoidPath(rect)
        case .document, .linedDocument:
            return documentPath(rect)
        case .triangle:
            return trianglePath(rect)
        case .forkJoin:
            return CGPath(roundedRect: rect.insetBy(dx: 0, dy: rect.height * 0.32), cornerWidth: 2, cornerHeight: 2, transform: nil)
        case .notchedPentagon:
            return notchedPentagonPath(rect)
        case .flippedTriangle:
            return flippedTrianglePath(rect)
        case .stackedDocument:
            return stackedDocumentPath(rect)
        case .stackedRectangle:
            return stackedRectanglePath(rect)
        case .flag:
            return flagPath(rect)
        case .taggedDocument:
            return taggedDocumentPath(rect)
        case .taggedRectangle:
            return taggedRectanglePath(rect)
        case .textBlock:
            return CGMutablePath()
        }
    }

    private func diamondPath(_ rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        let cx = rect.midX, cy = rect.midY
        path.move(to: CGPoint(x: cx, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: cy))
        path.addLine(to: CGPoint(x: cx, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: cy))
        path.closeSubpath()
        return path
    }

    private func subroutinePath(_ rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        let inset: CGFloat = 6
        // Outer rectangle.
        path.addRect(rect)
        // Inner vertical lines on left and right.
        path.move(to: CGPoint(x: rect.minX + inset, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX + inset, y: rect.maxY))
        path.move(to: CGPoint(x: rect.maxX - inset, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - inset, y: rect.maxY))
        return path
    }

    private func asymmetricPath(_ rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        let notch = rect.height * 0.3
        path.move(to: CGPoint(x: rect.minX + notch, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + notch, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.midY))
        path.closeSubpath()
        return path
    }

    private func parallelogramPath(_ rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        let skew = rect.width * 0.15
        path.move(to: CGPoint(x: rect.minX + skew, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - skew, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }

    private func parallelogramAltPath(_ rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        let skew = rect.width * 0.15
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - skew, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + skew, y: rect.maxY))
        path.closeSubpath()
        return path
    }

    private func trapezoidPath(_ rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        let inset = rect.width * 0.15
        path.move(to: CGPoint(x: rect.minX + inset, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - inset, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }

    private func trapezoidAltPath(_ rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        let inset = rect.width * 0.15
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - inset, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + inset, y: rect.maxY))
        path.closeSubpath()
        return path
    }

    private func bangPath(_ rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        let points = 10
        let center = CGPoint(x: rect.midX, y: rect.midY)
        for index in 0 ..< points {
            let angle = CGFloat(index) * 2 * .pi / CGFloat(points) - .pi / 2
            let radius = index.isMultiple(of: 2) ? min(rect.width, rect.height) * 0.5 : min(rect.width, rect.height) * 0.32
            let point = CGPoint(x: center.x + cos(angle) * radius, y: center.y + sin(angle) * radius)
            if index == 0 {
                path.move(to: point)
            } else {
                path.addLine(to: point)
            }
        }
        path.closeSubpath()
        return path
    }

    private func notchedRectanglePath(_ rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        let notch = min(rect.width, rect.height) * 0.18
        path.move(to: CGPoint(x: rect.minX + notch, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + notch))
        path.closeSubpath()
        return path
    }

    private func cloudPath(_ rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.minX + rect.width * 0.25, y: rect.maxY))
        path.addCurve(
            to: CGPoint(x: rect.maxX - rect.width * 0.2, y: rect.maxY),
            control1: CGPoint(x: rect.minX, y: rect.maxY),
            control2: CGPoint(x: rect.maxX - rect.width * 0.1, y: rect.maxY)
        )
        path.addCurve(
            to: CGPoint(x: rect.maxX - rect.width * 0.15, y: rect.minY + rect.height * 0.35),
            control1: CGPoint(x: rect.maxX, y: rect.maxY),
            control2: CGPoint(x: rect.maxX, y: rect.minY + rect.height * 0.45)
        )
        path.addCurve(
            to: CGPoint(x: rect.minX + rect.width * 0.42, y: rect.minY + rect.height * 0.18),
            control1: CGPoint(x: rect.maxX - rect.width * 0.2, y: rect.minY),
            control2: CGPoint(x: rect.minX + rect.width * 0.58, y: rect.minY)
        )
        path.addCurve(
            to: CGPoint(x: rect.minX + rect.width * 0.25, y: rect.maxY),
            control1: CGPoint(x: rect.minX, y: rect.minY + rect.height * 0.15),
            control2: CGPoint(x: rect.minX, y: rect.maxY)
        )
        path.closeSubpath()
        return path
    }

    private func hourglassPath(_ rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.midY))
        path.closeSubpath()
        return path
    }

    private func boltPath(_ rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.minX + rect.width * 0.58, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.28, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.52, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.38, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX - rect.width * 0.18, y: rect.minY + rect.height * 0.38))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.55, y: rect.minY + rect.height * 0.38))
        path.closeSubpath()
        return path
    }

    private func bracePath(_ rect: CGRect, rightSide: Bool) -> CGPath {
        let path = CGMutablePath()
        let x = rightSide ? rect.maxX : rect.minX
        let direction: CGFloat = rightSide ? -1 : 1
        let w = rect.width * 0.18 * direction
        path.move(to: CGPoint(x: x + w, y: rect.minY))
        path.addCurve(to: CGPoint(x: x, y: rect.midY), control1: CGPoint(x: x, y: rect.minY), control2: CGPoint(x: x, y: rect.midY - rect.height * 0.18))
        path.addCurve(to: CGPoint(x: x + w, y: rect.maxY), control1: CGPoint(x: x, y: rect.midY + rect.height * 0.18), control2: CGPoint(x: x, y: rect.maxY))
        return path
    }

    private func bracesPath(_ rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        path.addPath(bracePath(rect, rightSide: false))
        path.addPath(bracePath(rect, rightSide: true))
        return path
    }

    private func datastorePath(_ rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        path.addRect(rect)
        return path
    }

    private func curvedTrapezoidPath(_ rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        let skew = rect.width * 0.16
        path.move(to: CGPoint(x: rect.minX + skew, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addCurve(to: CGPoint(x: rect.maxX - skew, y: rect.maxY), control1: CGPoint(x: rect.maxX - skew * 0.25, y: rect.midY), control2: CGPoint(x: rect.maxX - skew * 0.25, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addCurve(to: CGPoint(x: rect.minX + skew, y: rect.minY), control1: CGPoint(x: rect.minX + skew * 0.25, y: rect.midY), control2: CGPoint(x: rect.minX + skew * 0.25, y: rect.midY))
        path.closeSubpath()
        return path
    }

    private func documentPath(_ rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        path.move(to: rect.origin)
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - rect.height * 0.15))
        path.addCurve(to: CGPoint(x: rect.minX, y: rect.maxY - rect.height * 0.05), control1: CGPoint(x: rect.maxX - rect.width * 0.3, y: rect.maxY), control2: CGPoint(x: rect.minX + rect.width * 0.3, y: rect.maxY - rect.height * 0.2))
        path.closeSubpath()
        return path
    }

    private func trianglePath(_ rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.midX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }

    private func notchedPentagonPath(_ rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        let notch = rect.width * 0.16
        path.move(to: CGPoint(x: rect.minX + notch, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - notch, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.maxX - notch, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + notch, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.midY))
        path.closeSubpath()
        return path
    }

    private func flippedTrianglePath(_ rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        path.closeSubpath()
        return path
    }

    private func stackedDocumentPath(_ rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        path.addRect(rect.offsetBy(dx: 6, dy: -6))
        path.addRect(rect.offsetBy(dx: 3, dy: -3))
        path.addPath(documentPath(rect))
        return path
    }

    private func stackedRectanglePath(_ rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        path.addRect(rect.offsetBy(dx: 6, dy: -6))
        path.addRect(rect.offsetBy(dx: 3, dy: -3))
        path.addRect(rect)
        return path
    }

    private func flagPath(_ rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        path.move(to: rect.origin)
        path.addLine(to: CGPoint(x: rect.maxX - rect.width * 0.12, y: rect.minY))
        path.addCurve(to: CGPoint(x: rect.maxX - rect.width * 0.12, y: rect.maxY), control1: CGPoint(x: rect.maxX, y: rect.midY - rect.height * 0.2), control2: CGPoint(x: rect.maxX - rect.width * 0.24, y: rect.midY + rect.height * 0.2))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }

    private func taggedDocumentPath(_ rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        path.addPath(documentPath(rect))
        let tag = min(rect.width, rect.height) * 0.22
        path.addRect(CGRect(x: rect.maxX - tag, y: rect.minY, width: tag, height: tag))
        return path
    }

    private func taggedRectanglePath(_ rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        path.addRect(rect)
        let tag = min(rect.width, rect.height) * 0.22
        path.addRect(CGRect(x: rect.maxX - tag, y: rect.minY, width: tag, height: tag))
        return path
    }

    // MARK: - Edges

    /// Single edge-ink path shared by drawing, hit testing, and highlighting.
    private func edgeDrawingPath(_ edge: GraphLayoutEdgePath) -> CGPath {
        let path = CGMutablePath()
        let points = edge.points
        guard let first = points.first else { return path }
        path.move(to: first)
        if edge.isCubic, points.count == 4 {
            path.addCurve(to: points[3], control1: points[1], control2: points[2])
        } else {
            for point in points.dropFirst() {
                path.addLine(to: point)
            }
        }
        return path
    }

    /// Filled arrowhead (tip, left, right) for a segment ending at `tip`.
    private func arrowheadTriangle(at tip: CGPoint, from prev: CGPoint, size: CGFloat) -> [CGPoint] {
        let angle = atan2(tip.y - prev.y, tip.x - prev.x)
        let spread: CGFloat = .pi / 6 // 30 degrees

        let left = CGPoint(
            x: tip.x - size * cos(angle - spread),
            y: tip.y - size * sin(angle - spread)
        )
        let right = CGPoint(
            x: tip.x - size * cos(angle + spread),
            y: tip.y - size * sin(angle + spread)
        )
        return [tip, left, right]
    }

    // MARK: - Edge labels

    private struct EdgeLabelLayout {
        let rect: CGRect
        let textSize: CGSize
        let font: CTFont
        let fontSize: CGFloat
    }

    private func edgeLabelLayout(
        _ text: String,
        path: GraphLayoutEdgePath,
        fontSize: CGFloat,
        isMarkdown: Bool = false,
        among others: [GraphLayoutEdgePath],
        clearOf nodes: [CGRect]
    ) -> EdgeLabelLayout? {
        guard path.points.count >= 2 else { return nil }
        let labelFontSize = fontSize * 0.85
        let font = CTFontCreateWithName("Helvetica" as CFString, labelFontSize, nil)
        let textSize = MermaidTextUtils.measureText(
            text,
            font: font,
            fontSize: labelFontSize,
            isMarkdown: isMarkdown
        )
        func rect(at anchor: CGPoint) -> CGRect {
            CGRect(
                x: anchor.x - textSize.width / 2 - 3,
                y: anchor.y - textSize.height / 2 - 2,
                width: textSize.width + 6,
                height: textSize.height + 4
            )
        }
        let anchor = edgeLabelAnchor(
            on: path,
            fontSize: fontSize,
            textSize: textSize,
            among: others
        )
        return EdgeLabelLayout(
            rect: rect(at: slidClear(of: nodes, from: anchor, along: inkPolyline(path), rect: rect(at:))),
            textSize: textSize,
            font: font,
            fontSize: labelFontSize
        )
    }

    /// `anchor` (a point on the drawn edge `ink`), or the nearest point along
    /// the edge, either way, where the label rect clears every node box with
    /// a little room. Stays at `anchor` when no point along the edge does.
    private func slidClear(
        of nodes: [CGRect],
        from anchor: CGPoint,
        along ink: [CGPoint],
        rect: (CGPoint) -> CGRect
    ) -> CGPoint {
        func isClear(_ point: CGPoint) -> Bool {
            let padded = rect(point).insetBy(dx: -2, dy: -2)
            return !nodes.contains { $0.intersects(padded) }
        }
        guard ink.count >= 2, !isClear(anchor) else { return anchor }
        var lengths: [CGFloat] = [0]
        for (first, second) in zip(ink, ink.dropFirst()) {
            lengths.append(lengths[lengths.count - 1] + hypot(second.x - first.x, second.y - first.y))
        }
        let total = lengths[lengths.count - 1]
        func point(at distance: CGFloat) -> CGPoint {
            let segment = min(
                max((lengths.firstIndex { $0 >= distance } ?? 1) - 1, 0),
                ink.count - 2
            )
            let span = lengths[segment + 1] - lengths[segment]
            let t = span > 0 ? (distance - lengths[segment]) / span : 0
            let first = ink[segment], second = ink[segment + 1]
            return CGPoint(x: first.x + (second.x - first.x) * t, y: first.y + (second.y - first.y) * t)
        }
        // Where along the edge the anchor lies: the nearest ink point.
        var start: CGFloat = 0
        var nearest = CGFloat.infinity
        for (first, second) in zip(ink.indices, ink.indices.dropFirst()) {
            let a = ink[first], b = ink[second]
            let dx = b.x - a.x, dy = b.y - a.y
            let squared = dx * dx + dy * dy
            let t = squared > 0
                ? max(0, min(1, ((anchor.x - a.x) * dx + (anchor.y - a.y) * dy) / squared))
                : 0
            let distance = hypot(a.x + dx * t - anchor.x, a.y + dy * t - anchor.y)
            if distance < nearest {
                nearest = distance
                start = lengths[first] + (lengths[second] - lengths[first]) * t
            }
        }
        let step: CGFloat = 2
        var offset = step
        while offset <= total {
            for distance in [start + offset, start - offset] where distance >= 0 && distance <= total {
                let candidate = point(at: distance)
                if isClear(candidate) { return candidate }
            }
            offset += step
        }
        return anchor
    }

    /// A curve's label sits halfway along the drawn curve. On a polyline,
    /// prefer the unique first or last stub so shared trunks do not run
    /// through sibling labels. Fan-out uses the destination stub; fan-in
    /// uses the source stub.
    private func edgeLabelAnchor(
        on path: GraphLayoutEdgePath,
        fontSize: CGFloat,
        textSize: CGSize,
        among others: [GraphLayoutEdgePath]
    ) -> CGPoint {
        if path.isCubic, path.points.count == 4 {
            return cubicPoint(path.points, at: 0.5)
        }
        let points = path.points
        let tip = points[points.count - 1]
        let prev = points[points.count - 2]
        let lastDX = tip.x - prev.x
        let lastDY = tip.y - prev.y
        let lastLen = hypot(lastDX, lastDY)
        // Far enough from the tip that the label, measured along the last
        // segment, clears the arrowhead and the target.
        let alongExtent = abs(lastDX) > abs(lastDY) ? textSize.width : textSize.height
        let inset = max(fontSize * 1.7, 22, alongExtent / 2 + fontSize * 0.6 + 4)
        let peers = others.filter {
            $0.from != path.from || $0.to != path.to || $0.points != path.points
        }
        if points.count >= 3 {
            let firstLen = hypot(points[1].x - points[0].x, points[1].y - points[0].y)
            let firstShared = peers.filter {
                pathSharesSegment($0, from: points[0], to: points[1])
            }.count
            let lastShared = peers.filter {
                pathSharesSegment($0, from: prev, to: tip)
            }.count
            if lastLen > 8, firstShared > lastShared {
                if lastLen > inset + 4 {
                    let t = 1 - inset / lastLen
                    return CGPoint(x: prev.x + lastDX * t, y: prev.y + lastDY * t)
                }
                return CGPoint(x: (prev.x + tip.x) / 2, y: (prev.y + tip.y) / 2)
            }
            if firstLen > 8, lastShared > firstShared {
                return CGPoint(
                    x: (points[0].x + points[1].x) / 2,
                    y: (points[0].y + points[1].y) / 2
                )
            }
            let candidates = zip(points, points.dropFirst()).dropLast()
            if let best = candidates.max(by: {
                hypot($0.1.x - $0.0.x, $0.1.y - $0.0.y) < hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y)
            }) {
                let length = hypot(best.1.x - best.0.x, best.1.y - best.0.y)
                if length > 8 {
                    return CGPoint(x: (best.0.x + best.1.x) / 2, y: (best.0.y + best.1.y) / 2)
                }
            }
        }
        if lastLen > inset + 4 {
            let t = 1 - inset / lastLen
            return CGPoint(x: prev.x + lastDX * t, y: prev.y + lastDY * t)
        }
        return CGPoint(x: (prev.x + tip.x) / 2, y: (prev.y + tip.y) / 2)
    }

    private func pathSharesSegment(
        _ path: GraphLayoutEdgePath,
        from first: CGPoint,
        to second: CGPoint
    ) -> Bool {
        let epsilon: CGFloat = 0.6
        return zip(path.points, path.points.dropFirst()).contains { start, end in
            if abs(first.y - second.y) < epsilon,
               abs(start.y - end.y) < epsilon,
               abs(first.y - start.y) < epsilon {
                return max(first.x, second.x) > min(start.x, end.x) + 1
                    && min(first.x, second.x) < max(start.x, end.x) - 1
            }
            if abs(first.x - second.x) < epsilon,
               abs(start.x - end.x) < epsilon,
               abs(first.x - start.x) < epsilon {
                return max(first.y, second.y) > min(start.y, end.y) + 1
                    && min(first.y, second.y) < max(start.y, end.y) - 1
            }
            return false
        }
    }

    // MARK: - CSS parsing helpers

    private func mergeStyle(_ source: [String: String], into target: inout [String: String]) {
        for (key, value) in source {
            target[key] = value
        }
    }

    /// Parse Mermaid style colors. Hex colors are supported for Mermaid
    /// conformance; `theme.*` values are used by Oppi-owned synthetic nodes so
    /// generated diagram chrome stays aligned with the active app theme.
    private func parseStyleColor(_ value: String?, theme: RenderTheme) -> CGColor? {
        guard let value else { return nil }
        switch value {
        case "theme.foreground": return theme.foreground
        case "theme.foregroundDim": return theme.foregroundDim
        case "theme.background": return theme.background
        case "theme.backgroundDark": return theme.backgroundDark
        case "theme.accentBlue": return theme.accentBlue
        case "theme.accentCyan": return theme.accentCyan
        case "theme.accentGreen": return theme.accentGreen
        case "theme.accentOrange": return theme.accentOrange
        case "theme.accentPurple": return theme.accentPurple
        case "theme.accentRed": return theme.accentRed
        case "theme.accentYellow": return theme.accentYellow
        default: break
        }

        guard value.hasPrefix("#") else { return nil }
        let hex = String(value.dropFirst())
        let expanded: String
        if hex.count == 3 {
            expanded = hex.map { "\($0)\($0)" }.joined()
        } else if hex.count == 6 {
            expanded = hex
        } else {
            return nil
        }

        guard let val = UInt64(expanded, radix: 16) else { return nil }
        let r = CGFloat((val >> 16) & 0xFF) / 255.0
        let g = CGFloat((val >> 8) & 0xFF) / 255.0
        let b = CGFloat(val & 0xFF) / 255.0
        return CGColor(red: r, green: g, blue: b, alpha: 1.0)
    }

    private func blendColor(_ foreground: CGColor, over background: CGColor, amount: CGFloat) -> CGColor? {
        guard let foreground = MermaidShapes.sRGBComponents(foreground),
              let background = MermaidShapes.sRGBComponents(background)
        else { return nil }
        let clampedAmount = min(max(amount, 0), 1)
        let inverse = 1 - clampedAmount
        return CGColor(
            red: background.red * inverse + foreground.red * clampedAmount,
            green: background.green * inverse + foreground.green * clampedAmount,
            blue: background.blue * inverse + foreground.blue * clampedAmount,
            alpha: 1
        )
    }

    /// Parse stroke-width like "2px" or "2" to CGFloat.
    private func parseLineWidth(_ value: String?) -> CGFloat? {
        guard let value else { return nil }
        let numeric = value.replacingOccurrences(of: "px", with: "")
        return Double(numeric).map { CGFloat($0) }
    }

    private func parseDashArray(_ value: String?) -> [CGFloat]? {
        guard let value else { return nil }
        let normalized = value
            .replacingOccurrences(of: #"\,"#, with: ",")
            .replacingOccurrences(of: ",", with: " ")
        let values = normalized
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
            .compactMap { value -> CGFloat? in
                guard let number = Double(value) else { return nil }
                return CGFloat(number)
            }
        return values.isEmpty ? nil : values
    }

}

private extension FlowEdgeStyle {
    /// Styles that end in a filled arrowhead. Circle and cross ends draw the
    /// same head until they get their own markers.
    var hasArrowhead: Bool {
        switch self {
        case .arrow, .dotted, .thick, .biArrow, .cross, .biCross, .circle, .biCircle: true
        case .open, .invisible: false
        }
    }
}
