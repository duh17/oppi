import CoreGraphics
import CoreText
import Foundation

/// Inspectable sequence layout for unit tests. Not a pixel oracle.
struct SequenceLayoutFacts: Equatable, Sendable {
    struct MessageFact: Equatable, Sendable {
        let text: String
        /// The arrow; a self-message's loop starts here.
        let y: CGFloat
        /// Where the label is drawn. Zero for a message with no label.
        let rect: CGRect
        /// The arrow line, or the self-message loop, with its arrowheads.
        let arrowRect: CGRect
    }

    struct NoteFact: Equatable, Sendable {
        let text: String
        /// The note's top edge.
        let y: CGFloat
        let rect: CGRect
    }

    /// A piece of text the diagram draws and the box it takes.
    struct TextFact: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case participant
            case groupTitle
            case message
            case note
            case frameTitle
            case divider
        }

        let kind: Kind
        let text: String
        let rect: CGRect
    }

    struct FrameFact: Equatable, Sendable {
        let kind: SequenceBlockKind
        let label: String
        let rect: CGRect
        let depth: Int
    }

    struct DividerFact: Equatable, Sendable {
        let kind: SequenceBlockDividerKind
        let label: String
        let y: CGFloat
        let parentLabel: String
    }

    struct ActivationFact: Equatable, Sendable {
        let participantId: String
        let rect: CGRect
    }

    struct ParticipantFact: Equatable, Sendable {
        let id: String
        let centerX: CGFloat
        let rect: CGRect
    }

    let size: CGSize
    let participants: [ParticipantFact]
    let messages: [MessageFact]
    let notes: [NoteFact]
    let frames: [FrameFact]
    let dividers: [DividerFact]
    let activations: [ActivationFact]
    /// Every name, label, note, and title the diagram draws: heads (top,
    /// created, and bottom copies), `box` group titles, message labels,
    /// notes, frame titles, and divider labels.
    let texts: [TextFact]
    let bottomParticipantCopyCount: Int
    let createdParticipantIds: [String]
    let destroyedParticipantIds: [String]
    let createYByParticipant: [String: CGFloat]
    let destroyYByParticipant: [String: CGFloat]
}

/// Renderer for Mermaid sequence diagrams.
///
/// Lays a diagram out the way Mermaid's sequence renderer does: participant
/// heads across the top, a label above each arrow, lifelines as far apart as
/// the labels between them need, and every message, note, and frame taking
/// the height its text needs, so nothing is drawn over anything else.
/// Returns a `FlowchartLayout` with `customDraw` and `customSize` set; the
/// flowchart renderer delegates to these when drawing.
///
/// All methods are `nonisolated static`. The draw closure captures only value
/// types and the pre-computed layout, keeping everything `Sendable`.
enum MermaidSequenceRenderer {

    // MARK: - Layout constants

    private struct Constants {
        let fontSize: CGFloat
        /// Narrower whitespace for a diagram that does not fit its width
        /// even with labels wrapped to `minimumMeasure`. Text keeps its size.
        var compact = false
        /// Message, note, and self-message labels.
        var labelFontSize: CGFloat { fontSize * 0.85 }
        /// Frame and `box` group titles.
        var titleFontSize: CGFloat { fontSize * 0.78 }
        /// `else`, `and`, and `option` divider labels.
        var dividerFontSize: CGFloat { fontSize * 0.72 }
        /// Widest a message or note line grows before it wraps, when the
        /// diagram has the room.
        var naturalMeasure: CGFloat { fontSize * 20 }
        /// Narrowest a message or note wraps to fit a narrow screen. Below
        /// this a label turns into a column of two-word lines, so a diagram
        /// that still does not fit is scrolled or zoomed instead.
        var minimumMeasure: CGFloat { fontSize * 7 }
        /// Horizontal padding inside participant boxes.
        var boxPadH: CGFloat { fontSize * (compact ? 0.6 : 1.2) }
        /// Narrowest participant box.
        var minBoxWidth: CGFloat { fontSize * (compact ? 3 : 4) }
        /// Widest a participant box grows before its name wraps.
        var maxBoxWidth: CGFloat { fontSize * 11 }
        /// Vertical padding inside participant boxes.
        var boxPadV: CGFloat { fontSize * 0.6 }
        /// Least gap between neighbouring participant boxes. Labels between
        /// two lifelines widen it as far as they need.
        var participantGap: CGFloat { fontSize * (compact ? 0.8 : 2) }
        /// Room kept between a label and each lifeline beside it.
        var labelSidePad: CGFloat { fontSize * (compact ? 0.45 : 0.6) }
        /// Padding a `box` group draws around its participants.
        var groupPad: CGFloat { fontSize * 0.9 }
        /// Least room between a `box` group's border and the canvas edge.
        var groupEdgeInset: CGFloat { fontSize * 0.5 }
        /// Least room between a label or note and the canvas edge, or the
        /// side of the innermost frame around it.
        var edgeInset: CGFloat { fontSize * 0.5 }
        /// Left/right margin around the participant heads.
        var sideMargin: CGFloat { fontSize * (compact ? 0.75 : 1.5) }
        /// Top margin above participant boxes.
        var topMargin: CGFloat { fontSize }
        /// Space between the heads and the first event.
        var headerGap: CGFloat { fontSize * 0.6 }
        /// Space between the last event and the bottom heads (or the end of
        /// the lifelines).
        var footerGap: CGFloat { fontSize * 1.2 }
        /// Bottom margin below everything.
        var bottomMargin: CGFloat { fontSize }
        /// Space above each message's label, or its arrow when it has none.
        var messageGap: CGFloat { fontSize * 0.9 }
        /// Gap between a label and the arrow under it.
        var labelGap: CGFloat { fontSize * 0.3 }
        /// How far below the event before it an arrow with no label sits.
        var bareArrowLead: CGFloat { fontSize * 0.6 }
        /// Clearance under an arrow for its arrowheads and markers.
        var arrowPad: CGFloat { fontSize * 0.45 }
        /// A self-message's loop, out from its lifeline and back down.
        var selfLoopWidth: CGFloat { fontSize * 2.2 }
        var selfLoopHeight: CGFloat { fontSize * 1.3 }
        /// Space above a note.
        var noteGap: CGFloat { fontSize * 0.7 }
        /// Distance from a lifeline to a note beside it, or how far a note
        /// over several participants reaches past their lifelines.
        var noteOffset: CGFloat { fontSize * 0.8 }
        /// Horizontal padding inside note boxes.
        var notePadH: CGFloat { fontSize * 1.0 }
        /// Vertical padding inside note boxes.
        var notePadV: CGFloat { fontSize * 0.65 }
        /// Space above a frame (loop, alt, opt, par, critical, break, rect).
        var frameGap: CGFloat { fontSize * 0.6 }
        /// Least height of a frame's title band.
        var frameHeaderHeight: CGFloat { fontSize * 1.3 }
        /// Padding below the last item in a frame.
        var frameFooterPad: CGFloat { fontSize * 0.75 }
        /// Nested frames inset from their parent.
        var frameInset: CGFloat { fontSize * 0.9 }
        /// Frame and divider titles sit this far in from the frame's left side.
        var frameTitleInsetX: CGFloat { 8 }
        /// Space above an else/and/option divider.
        var dividerGap: CGFloat { fontSize * 0.6 }
        /// Activation bar width on the lifeline.
        var activationWidth: CGFloat { fontSize * 0.75 }
        /// Lifelines and activation bars stop this far short of a label
        /// drawn across them.
        var knockoutPad: CGFloat { fontSize * 0.2 }
        /// Dash pattern for dashed lines.
        var dashLengths: [CGFloat] { [fontSize * 0.4, fontSize * 0.3] }
        /// Lifeline dash pattern.
        var lifelineDash: [CGFloat] { [fontSize * 0.35, fontSize * 0.25] }
        /// Arrowhead size.
        var arrowSize: CGFloat { fontSize * 0.5 }
        /// Cross marker size.
        var crossSize: CGFloat { fontSize * 0.4 }
    }

    /// Pre-computed positions for a single participant column.
    private struct ParticipantLayout: Sendable {
        let id: String
        let label: String
        let wrappedLabel: String
        let isActor: Bool
        let kind: SequenceParticipantKind
        let centerX: CGFloat
        let boxRect: CGRect
    }

    private struct MessageLayout: Sendable {
        let message: SequenceMessage
        let wrappedText: String
        /// Where the label is drawn: centred above a straight arrow between
        /// its lifelines, or above a self-message's loop on its lifeline.
        /// Zero when the message has no label.
        let labelRect: CGRect
        /// The arrow; a self-message's loop starts here.
        let y: CGFloat
    }

    private struct NoteLayout: Sendable {
        let note: SequenceNote
        let wrappedText: String
        let rect: CGRect
    }

    private struct FrameLayout: Sendable {
        let kind: SequenceBlockKind
        let label: String
        /// Keyword plus label, wrapped to the frame width.
        let title: String
        let rect: CGRect
        let titleRect: CGRect
        let depth: Int
    }

    private struct DividerLayout: Sendable {
        let kind: SequenceBlockDividerKind
        let label: String
        /// Keyword plus label, wrapped to the frame width, drawn under the line.
        let title: String
        let y: CGFloat
        let x: CGFloat
        let width: CGFloat
        let titleRect: CGRect
        let parentLabel: String
    }

    private struct GroupLayout: Sendable {
        let box: SequenceBox
        let title: String
        let rect: CGRect
        /// The title's own text box, centred in the band above the heads.
        let titleRect: CGRect
    }

    private struct ActivationLayout: Sendable {
        let participantId: String
        let rect: CGRect
    }

    private struct PreparedSequenceLayout: Sendable {
        let facts: SequenceLayoutFacts
        let participants: [ParticipantLayout]
        let messages: [MessageLayout]
        let notes: [NoteLayout]
        let frames: [FrameLayout]
        let dividers: [DividerLayout]
        let activations: [ActivationLayout]
        let groups: [GroupLayout]
        let participantIndex: [String: Int]
        let constants: Constants
        let createY: [String: CGFloat]
        let destroyY: [String: CGFloat]
        let createdIds: Set<String>
        let showBottomCopies: Bool
        let bottomCopyY: CGFloat
        let lifelineEndY: CGFloat
        /// Labels and notes drawn across lifelines; lifelines and
        /// activation bars leave a gap behind each.
        let knockouts: [CGRect]
        /// Widest message or note line, or participant box, which says
        /// whether wrapping to a narrower measure would change anything.
        let widestLabel: CGFloat
        let totalWidth: CGFloat
        let totalHeight: CGFloat
        let fontSize: CGFloat
        let theme: RenderTheme
    }

    // MARK: - Public entry point

    nonisolated static func layoutFacts(
        _ diagram: SequenceDiagram,
        configuration: RenderConfiguration
    ) -> SequenceLayoutFacts {
        prepare(diagram, configuration: configuration).facts
    }

    nonisolated static func layout(
        _ diagram: SequenceDiagram,
        configuration: RenderConfiguration
    ) -> MermaidFlowchartRenderer.FlowchartLayout {
        if diagram.participants.isEmpty {
            return emptyLayout(configuration: configuration)
        }
        let prepared = prepare(diagram, configuration: configuration)
        let captured = prepared
        var layout = MermaidFlowchartRenderer.FlowchartLayout.custom(
            size: prepared.facts.size,
            configuration: configuration
        ) { ctx, origin in
            drawDiagram(ctx: ctx, origin: origin, prepared: captured)
        }
        layout.semanticRegions = semanticRegions(prepared: prepared)
        return layout
    }

    private static func semanticRegions(prepared: PreparedSequenceLayout) -> [SemanticRegion] {
        let c = prepared.constants
        var regions: [SemanticRegion] = []
        for participant in prepared.participants {
            if !prepared.createdIds.contains(participant.id) {
                appendParticipantRegions(
                    participant,
                    yOffset: 0,
                    constants: c,
                    fontSize: c.fontSize,
                    precedence: 80,
                    into: &regions
                )
            }
            if let createY = prepared.createY[participant.id] {
                appendParticipantRegions(
                    participant,
                    yOffset: createY - participant.boxRect.minY,
                    constants: c,
                    fontSize: c.fontSize,
                    precedence: 80,
                    into: &regions
                )
            }
            if prepared.showBottomCopies, prepared.destroyY[participant.id] == nil {
                appendParticipantRegions(
                    participant,
                    yOffset: prepared.bottomCopyY - participant.boxRect.minY,
                    constants: c,
                    fontSize: c.fontSize,
                    precedence: 70,
                    into: &regions
                )
            }
        }

        for (index, message) in prepared.messages.enumerated() {
            guard let fromIndex = prepared.participantIndex[message.message.from],
                  let toIndex = prepared.participantIndex[message.message.to] else { continue }
            let targetID = MermaidSemanticID.message(index + 1)
            let from = prepared.participants[fromIndex]
            let to = prepared.participants[toIndex]
            if fromIndex == toIndex {
                let loop = selfLoopPoints(
                    message: message, participant: from, activations: prepared.activations, constants: c
                )
                regions.append(SemanticRegion(
                    targetID: targetID,
                    geometry: .polyline(points: loop, strokeWidth: 1.5),
                    precedence: 60
                ))
            } else {
                let ends = straightMessageEndpoints(
                    message: message,
                    from: from,
                    to: to,
                    activations: prepared.activations,
                    constants: c
                )
                regions.append(SemanticRegion(
                    targetID: targetID,
                    geometry: .polyline(points: [ends.from, ends.to], strokeWidth: 1.5),
                    precedence: 60
                ))
            }
            if message.labelRect.width > 0 {
                regions.append(SemanticRegion(
                    targetID: targetID,
                    geometry: .rectangle(message.labelRect),
                    precedence: 65
                ))
            }
        }
        return regions
    }

    /// Lays the diagram out with lines wrapping at `naturalMeasure`. Only
    /// when that is wider than `configuration.maxWidth` does it lay out
    /// again, with narrower lines down to `minimumMeasure` and then with
    /// narrower whitespace, keeping the first that fits. One that still does
    /// not fit keeps the narrowest; the surface scrolls or zooms it rather
    /// than wrap labels into columns of single words. Text stays at
    /// `configuration.fontSize` throughout.
    private static func prepare(
        _ diagram: SequenceDiagram,
        configuration: RenderConfiguration
    ) -> PreparedSequenceLayout {
        let base = Constants(fontSize: configuration.fontSize)
        let measures = [base.naturalMeasure, base.fontSize * 14, base.fontSize * 10, base.minimumMeasure]
        let passes = [false, true].flatMap { compact in measures.map { (compact: compact, measure: $0) } }
        let limit = configuration.maxWidth + 0.5
        var best = prepare(diagram, configuration: configuration, measure: base.naturalMeasure, compact: false)
        for pass in passes.dropFirst() where best.totalWidth > limit {
            // Lines no wider than this measure would wrap the same.
            if best.constants.compact == pass.compact, best.widestLabel <= pass.measure + 0.5 { continue }
            best = prepare(diagram, configuration: configuration, measure: pass.measure, compact: pass.compact)
        }
        return best
    }

    /// One layout pass: message and note lines wrap at `measure`, and
    /// `compact` selects the narrower whitespace.
    private static func prepare(
        _ diagram: SequenceDiagram,
        configuration: RenderConfiguration,
        measure: CGFloat,
        compact: Bool
    ) -> PreparedSequenceLayout {
        var c = Constants(fontSize: configuration.fontSize)
        c.compact = compact
        let font = CTFontCreateWithName("Helvetica" as CFString, c.fontSize, nil)
        let labelFont = CTFontCreateWithName("Helvetica" as CFString, c.labelFontSize, nil)
        let titleFont = CTFontCreateWithName("Helvetica-Bold" as CFString, c.titleFontSize, nil)
        let dividerFont = CTFontCreateWithName("Helvetica" as CFString, c.dividerFontSize, nil)
        let showBottomCopies = configuration.displayMode != .inline
        let count = diagram.participants.count

        var participantIndex: [String: Int] = [:]
        for (i, p) in diagram.participants.enumerated() {
            participantIndex[p.id] = i
        }

        func labelSize(_ text: String) -> CGSize {
            text.isEmpty ? .zero : MermaidTextUtils.measureText(text, font: labelFont, fontSize: c.labelFontSize)
        }
        func messageLabel(_ text: String, number: String?, width: CGFloat) -> String {
            wrapMessageLabel(
                text, sequenceNumber: number, maxWidth: width, keepWords: true,
                font: labelFont, fontSize: c.labelFontSize
            )
        }

        // Heads. Names wrap between words, never inside one, at the box cap,
        // which narrows with the measure. An actor's head is its figure with
        // the name under it; every head in the row is as tall as the tallest.
        let boxCap = min(c.maxBoxWidth, max(measure, c.fontSize * 8))
        var heads: [(wrapped: String, width: CGFloat, height: CGFloat)] = []
        for p in diagram.participants {
            let wrapLimit = max(
                boxCap - c.boxPadH * 2,
                MermaidTextUtils.widestWord(p.label, font: font, fontSize: c.fontSize)
            )
            let wrapped = MermaidTextUtils.wrapText(p.label, maxWidth: wrapLimit, font: font, fontSize: c.fontSize)
            let size = MermaidTextUtils.measureText(wrapped, font: font, fontSize: c.fontSize)
            var height = size.height + c.boxPadV * 2
            if p.isActor || p.kind == .actor {
                let ink = actorInkLayout(centerX: 0, topY: 0, label: wrapped, constants: c, fontSize: c.fontSize)
                height = max(height, ink.labelRect.maxY)
            }
            heads.append((wrapped, max(size.width + c.boxPadH * 2, c.minBoxWidth), height))
        }
        let headHeight = heads.map(\.height).max() ?? c.fontSize * 2

        // Labels say how far apart the lifelines they touch must be:
        // center-to-center distances, measured before placement and keyed by
        // lo * count + hi.
        var needs: [Int: CGFloat] = [:]
        func need(_ lo: Int, _ hi: Int, _ width: CGFloat) {
            guard lo >= 0, hi < count, lo < hi else { return }
            let key = lo * count + hi
            needs[key] = max(needs[key] ?? 0, width)
        }

        let sequenceNumbers = sequenceNumberLabels(for: diagram)
        var numbers: [Int: String] = [:]
        var labels: [Int: (wrapped: String, size: CGSize)] = [:]
        var noteTexts: [Int: (wrapped: String, size: CGSize)] = [:]
        // Heads narrow with the measure too (`boxCap`).
        var widestLabel = heads.map(\.width).max() ?? 0
        var messageIndex = 0
        for (eventIndex, event) in diagram.events.enumerated() {
            switch event {
            case .message(let message):
                let number = messageIndex < sequenceNumbers.count ? sequenceNumbers[messageIndex] : nil
                messageIndex += 1
                numbers[eventIndex] = number
                let wrapped = messageLabel(message.text, number: number, width: measure)
                let size = labelSize(wrapped)
                labels[eventIndex] = (wrapped, size)
                widestLabel = max(widestLabel, size.width)
                guard let a = participantIndex[message.from], let b = participantIndex[message.to] else { continue }
                if a == b {
                    // Centred on its lifeline above the loop, as in Mermaid:
                    // half the label reaches into each neighbouring gap.
                    need(a - 1, a, size.width / 2 + c.labelSidePad)
                    need(a, a + 1, max(size.width / 2, c.selfLoopWidth + c.activationWidth) + c.labelSidePad)
                } else if size.width > 0 {
                    need(min(a, b), max(a, b), size.width + c.labelSidePad * 2)
                }
            case .note(let note):
                let wrapLimit = max(
                    measure,
                    MermaidTextUtils.widestWord(note.text, font: labelFont, fontSize: c.labelFontSize)
                )
                let wrapped = MermaidTextUtils.wrapText(
                    note.text, maxWidth: wrapLimit, font: labelFont, fontSize: c.labelFontSize
                )
                let text = MermaidTextUtils.measureText(wrapped, font: labelFont, fontSize: c.labelFontSize)
                let size = CGSize(width: text.width + c.notePadH * 2, height: text.height + c.notePadV * 2)
                noteTexts[eventIndex] = (wrapped, size)
                widestLabel = max(widestLabel, text.width)
                let indices = note.actors.compactMap { participantIndex[$0] }
                guard let a = indices.first else { continue }
                switch note.position {
                case .rightOf: need(a, a + 1, size.width + c.noteOffset * 2)
                case .leftOf: need(a - 1, a, size.width + c.noteOffset * 2)
                case .over where Set(indices).count == 1:
                    need(a - 1, a, size.width / 2 + c.noteOffset)
                    need(a, a + 1, size.width / 2 + c.noteOffset)
                case .over: break
                }
            default:
                continue
            }
        }

        // `box` groups draw padding around their participants; neighbours in
        // different groups keep room for both paddings plus a gap.
        var groupOf: [String: Int] = [:]
        for (index, box) in diagram.boxes.enumerated() {
            for id in box.participantIds { groupOf[id] = index }
        }
        var gaps: [CGFloat] = (0..<max(count - 1, 0)).map { i in
            let left = diagram.participants[i].id
            let right = diagram.participants[i + 1].id
            let halves = (heads[i].width + heads[i + 1].width) / 2
            var grouping: CGFloat = 0
            if groupOf[left] != groupOf[right] {
                grouping = (groupOf[left] == nil ? 0 : c.groupPad) + (groupOf[right] == nil ? 0 : c.groupPad)
            }
            return max(halves + c.participantGap + grouping, needs[i * count + i + 1] ?? 0)
        }
        // A label across several lifelines widens each gap it crosses by an
        // equal share of what is missing, shortest spans first.
        let spans = needs
            .map { (lo: $0.key / count, hi: $0.key % count, width: $0.value) }
            .filter { $0.hi - $0.lo > 1 }
            .sorted { ($0.hi - $0.lo, $0.lo) < ($1.hi - $1.lo, $1.lo) }
        for span in spans {
            let total = gaps[span.lo..<span.hi].reduce(0, +)
            guard total < span.width else { continue }
            let share = (span.width - total) / CGFloat(span.hi - span.lo)
            for i in span.lo..<span.hi { gaps[i] += share }
        }

        var centers: [CGFloat] = []
        var x = c.sideMargin
        for i in 0..<count {
            x += i == 0 ? heads[0].width / 2 : gaps[i - 1]
            centers.append(x)
        }
        var totalWidth = (centers.last ?? c.sideMargin) + (heads.last?.width ?? 0) / 2 + c.sideMargin

        // Self-message labels and notes beside or over the outer
        // participants, and `box` group padding, may reach past the heads;
        // widen the canvas on that side so nothing is clipped. Inside a frame
        // they also keep clear of the frame's sides.
        var leftOverhang: CGFloat = 0
        var rightOverhang: CGFloat = 0
        func keepInside(minX: CGFloat, maxX: CGFloat, inset: CGFloat) {
            leftOverhang = max(leftOverhang, inset - minX)
            rightOverhang = max(rightOverhang, maxX + inset - totalWidth)
        }
        func contentInset(depth: Int) -> CGFloat {
            depth == 0 ? c.edgeInset : frameSideInset(depth: depth - 1, constants: c) + c.edgeInset
        }
        var frameDepth = 0
        for (eventIndex, event) in diagram.events.enumerated() {
            switch event {
            case .blockOpen: frameDepth += 1
            case .blockClose: frameDepth = max(frameDepth - 1, 0)
            case .message(let message):
                guard message.from == message.to, let i = participantIndex[message.from] else { continue }
                let half = (labels[eventIndex]?.size.width ?? 0) / 2
                keepInside(
                    minX: centers[i] - half,
                    maxX: centers[i] + max(half, c.selfLoopWidth + c.activationWidth),
                    inset: contentInset(depth: frameDepth)
                )
            case .note(let note):
                guard let size = noteTexts[eventIndex]?.size,
                      let frame = noteFrame(note, size: size, centers: centers, participantIndex: participantIndex, constants: c)
                else { continue }
                keepInside(minX: frame.minX, maxX: frame.maxX, inset: contentInset(depth: frameDepth))
            default:
                continue
            }
        }
        func groupExtent(_ box: SequenceBox) -> (minX: CGFloat, maxX: CGFloat)? {
            let indices = box.participantIds.compactMap { participantIndex[$0] }
            guard let minX = indices.map({ centers[$0] - heads[$0].width / 2 }).min(),
                  let maxX = indices.map({ centers[$0] + heads[$0].width / 2 }).max() else { return nil }
            return (minX - c.groupPad, maxX + c.groupPad)
        }
        for box in diagram.boxes {
            guard let extent = groupExtent(box) else { continue }
            keepInside(minX: extent.minX, maxX: extent.maxX, inset: c.groupEdgeInset)
        }
        if leftOverhang > 0 {
            centers = centers.map { $0 + leftOverhang }
        }
        totalWidth += leftOverhang + rightOverhang

        // Spread to fill a ~360 chat bubble. Do not stretch participant
        // span across an 800pt document canvas — that flattens the ratio.
        let spreadTarget = min(max(configuration.maxWidth, c.fontSize * 12), 360)
        if totalWidth < spreadTarget, count > 1 {
            // Spread intrinsic boxes across useful available width without
            // shrinking heads or any label-driven gap.
            let newFirst = c.sideMargin + heads[0].width / 2 + leftOverhang
            let newLast = spreadTarget - c.sideMargin - heads[count - 1].width / 2 - rightOverhang
            let oldSpan = centers[count - 1] - centers[0]
            let newSpan = newLast - newFirst
            if newSpan > oldSpan, oldSpan > 0 {
                let origin = centers[0]
                centers = centers.map { newFirst + ($0 - origin) / oldSpan * newSpan }
                totalWidth = spreadTarget
            }
        }

        // A label between two lifelines takes the room its final span
        // leaves it, up to the natural measure, so a narrow measure does not
        // stack a label that has the room for longer lines.
        for (eventIndex, event) in diagram.events.enumerated() {
            guard case .message(let message) = event, message.from != message.to,
                  let label = labels[eventIndex], label.size.width > 0,
                  let a = participantIndex[message.from], let b = participantIndex[message.to] else { continue }
            let room = min(abs(centers[b] - centers[a]) - c.labelSidePad * 2, c.naturalMeasure)
            guard room > measure + 0.5 else { continue }
            let wrapped = messageLabel(message.text, number: numbers[eventIndex], width: room)
            labels[eventIndex] = (wrapped, labelSize(wrapped))
        }

        // `box` group titles sit in a band above the heads.
        let groupTop = c.topMargin * 0.45
        let groupTitles: [(title: String, size: CGSize)] = diagram.boxes.map { box in
            guard let label = box.label, !label.isEmpty, let extent = groupExtent(box) else { return ("", .zero) }
            let title = MermaidTextUtils.wrapText(
                label, maxWidth: extent.maxX - extent.minX - 16, font: titleFont, fontSize: c.titleFontSize
            )
            return (title, MermaidTextUtils.measureText(title, font: titleFont, fontSize: c.titleFontSize))
        }
        let groupTitleHeight = groupTitles.map(\.size.height).max() ?? 0
        let headTop = groupTitleHeight > 0
            ? max(c.topMargin, groupTop + 3 + groupTitleHeight + c.fontSize * 0.4)
            : c.topMargin

        let participants = diagram.participants.enumerated().map { i, p in
            ParticipantLayout(
                id: p.id,
                label: p.label,
                wrappedLabel: heads[i].wrapped,
                isActor: p.isActor,
                kind: p.kind,
                centerX: centers[i],
                boxRect: CGRect(
                    x: centers[i] - heads[i].width / 2,
                    y: headTop,
                    width: heads[i].width,
                    height: headHeight
                )
            )
        }

        func frameX(depth: Int) -> (x: CGFloat, width: CGFloat) {
            let inset = frameSideInset(depth: depth, constants: c)
            return (inset, max(1, totalWidth - inset * 2))
        }

        struct OpenFrame {
            let kind: SequenceBlockKind
            let label: String
            let title: String
            let titleSize: CGSize
            let startY: CGFloat
            let depth: Int
            var dividers: [DividerLayout]
        }

        var currentY = headTop + headHeight + c.headerGap
        var openFrames: [OpenFrame] = []
        var frames: [FrameLayout] = []
        var dividers: [DividerLayout] = []
        var messageLayouts: [MessageLayout] = []
        var noteLayouts: [NoteLayout] = []
        var activationStacks: [String: [CGFloat]] = [:]
        var activations: [ActivationLayout] = []
        var createY: [String: CGFloat] = [:]
        var destroyY: [String: CGFloat] = [:]
        var createdIds: Set<String> = []
        var destroyedIds: Set<String> = []
        var pendingDestroy: [String] = []
        // Keyword activate/deactivate attach to the last message arrow, matching +/-.
        var lastMessageY: CGFloat?

        func closeActivation(participantId: String, at y: CGFloat) {
            guard var stack = activationStacks[participantId], let start = stack.popLast() else { return }
            activationStacks[participantId] = stack
            guard let index = participantIndex[participantId] else { return }
            let height = max(y - start, c.fontSize * 0.9)
            let width = c.activationWidth
            activations.append(ActivationLayout(
                participantId: participantId,
                rect: CGRect(x: centers[index] - width / 2, y: start, width: width, height: height)
            ))
        }

        func closeRemainingActivations(participantId: String, at y: CGFloat) {
            while activationStacks[participantId]?.isEmpty == false {
                closeActivation(participantId: participantId, at: y)
            }
        }

        func closeFrame(at y: CGFloat) {
            guard let open = openFrames.popLast() else { return }
            dividers.append(contentsOf: open.dividers)
            if open.kind == .rect, open.label.isEmpty { return }
            let pair = frameX(depth: open.depth)
            let rect = CGRect(x: pair.x, y: open.startY, width: pair.width, height: max(c.fontSize, y - open.startY))
            frames.append(FrameLayout(
                kind: open.kind,
                label: open.label,
                title: open.title,
                rect: rect,
                titleRect: CGRect(
                    origin: CGPoint(x: rect.minX + c.frameTitleInsetX, y: rect.minY + 4),
                    size: open.titleSize
                ),
                depth: open.depth
            ))
        }

        for (eventIndex, event) in diagram.events.enumerated() {
            switch event {
            case .blockOpen(let kind, let label):
                currentY += c.frameGap
                let depth = openFrames.count
                // Long frame titles wrap inside the frame and grow its header.
                let title = MermaidTextUtils.wrapText(
                    sequenceBlockTitle(SequenceBlock(kind: kind, label: label, elseBlocks: nil)),
                    maxWidth: frameX(depth: depth).width - c.frameTitleInsetX * 2,
                    font: titleFont,
                    fontSize: c.titleFontSize
                )
                let titleSize = title.isEmpty
                    ? .zero
                    : MermaidTextUtils.measureText(title, font: titleFont, fontSize: c.titleFontSize)
                openFrames.append(OpenFrame(
                    kind: kind, label: label, title: title, titleSize: titleSize,
                    startY: currentY, depth: depth, dividers: []
                ))
                currentY += title.isEmpty ? c.frameFooterPad : max(c.frameHeaderHeight, titleSize.height + 8)

            case .blockDivider(let kind, let label):
                currentY += c.dividerGap
                let pair = frameX(depth: max(openFrames.count - 1, 0))
                let title = MermaidTextUtils.wrapText(
                    sequenceDividerTitle(kind: kind, label: label),
                    maxWidth: pair.width - c.frameTitleInsetX * 2,
                    font: dividerFont,
                    fontSize: c.dividerFontSize
                )
                let titleSize = MermaidTextUtils.measureText(title, font: dividerFont, fontSize: c.dividerFontSize)
                let divider = DividerLayout(
                    kind: kind,
                    label: label,
                    title: title,
                    y: currentY,
                    x: pair.x,
                    width: pair.width,
                    titleRect: CGRect(
                        origin: CGPoint(x: pair.x + c.frameTitleInsetX, y: currentY + 3),
                        size: titleSize
                    ),
                    parentLabel: openFrames.last?.label ?? ""
                )
                if openFrames.isEmpty {
                    dividers.append(divider)
                } else {
                    openFrames[openFrames.count - 1].dividers.append(divider)
                }
                currentY = divider.titleRect.maxY

            case .blockClose:
                currentY += c.frameFooterPad
                closeFrame(at: currentY)

            case .note(let note):
                guard let text = noteTexts[eventIndex],
                      let frame = noteFrame(note, size: text.size, centers: centers, participantIndex: participantIndex, constants: c)
                else { continue }
                currentY += c.noteGap
                let rect = CGRect(x: frame.minX, y: currentY, width: frame.width, height: text.size.height)
                noteLayouts.append(NoteLayout(note: note, wrappedText: text.wrapped, rect: rect))
                currentY = rect.maxY

            case .message(let message):
                let label = labels[eventIndex] ?? ("", .zero)
                let fromX = participantIndex[message.from].map { centers[$0] } ?? c.sideMargin
                let toX = participantIndex[message.to].map { centers[$0] } ?? c.sideMargin
                let isSelf = message.from == message.to
                currentY += c.messageGap
                let labelRect: CGRect
                if label.size.width > 0 {
                    let midX = isSelf ? fromX : (fromX + toX) / 2
                    labelRect = CGRect(
                        x: midX - label.size.width / 2,
                        y: currentY,
                        width: label.size.width,
                        height: label.size.height
                    )
                    currentY = labelRect.maxY + c.labelGap
                } else {
                    labelRect = .zero
                    currentY += c.bareArrowLead
                }
                messageLayouts.append(MessageLayout(
                    message: message,
                    wrappedText: label.wrapped,
                    labelRect: labelRect,
                    y: currentY
                ))
                lastMessageY = currentY
                // destroy associates with the following message; X and lifeline end sit on that arrow.
                // Clip that participant's activation bars at the killing-arrow Y so they do not run past the X.
                for id in pendingDestroy {
                    destroyedIds.insert(id)
                    destroyY[id] = currentY
                    closeRemainingActivations(participantId: id, at: currentY)
                }
                pendingDestroy.removeAll()
                if message.activationModifier == .activate {
                    activationStacks[message.to, default: []].append(currentY)
                } else if message.activationModifier == .deactivate {
                    closeActivation(participantId: message.from, at: currentY)
                }
                currentY += (isSelf ? c.selfLoopHeight : 0) + c.arrowPad

            case .activate(let actorId):
                activationStacks[actorId, default: []].append(lastMessageY ?? currentY)

            case .deactivate(let actorId):
                closeActivation(participantId: actorId, at: lastMessageY ?? currentY)

            case .create(let participant):
                createdIds.insert(participant.id)
                currentY += c.messageGap
                createY[participant.id] = currentY
                currentY += headHeight

            case .destroy(let actorId):
                pendingDestroy.append(actorId)
            }
        }

        for id in pendingDestroy {
            destroyedIds.insert(id)
            destroyY[id] = currentY
            // No killing arrow: clip leftover bars at the last message, not after post-message spacing.
            closeRemainingActivations(participantId: id, at: lastMessageY ?? currentY)
            currentY += c.crossSize * 3
        }

        // Unmatched +/- or activate must end on the last arrow, not after the spacing below it.
        let leftoverCloseY = lastMessageY ?? currentY
        let leftoverActivations = activationStacks
        for (id, stack) in leftoverActivations {
            for _ in stack {
                closeActivation(participantId: id, at: leftoverCloseY)
            }
        }
        // With every activation bar known, a label between two lifelines
        // centres on its arrow as drawn, which starts and ends at the side of
        // a bar. The shift is under half a bar, well inside `labelSidePad`.
        messageLayouts = messageLayouts.map { message in
            guard message.labelRect.width > 0,
                  let from = participantIndex[message.message.from],
                  let to = participantIndex[message.message.to], from != to else { return message }
            let ends = straightMessageEndpoints(
                message: message, from: participants[from], to: participants[to],
                activations: activations, constants: c
            )
            var labelRect = message.labelRect
            labelRect.origin.x = (ends.from.x + ends.to.x) / 2 - labelRect.width / 2
            return MessageLayout(message: message.message, wrappedText: message.wrappedText, labelRect: labelRect, y: message.y)
        }
        while !openFrames.isEmpty {
            currentY += c.frameFooterPad
            closeFrame(at: currentY)
        }

        currentY += c.footerGap
        let lifelineEndY = currentY
        let bottomCopyY = currentY
        var bottomCopyCount = 0
        if showBottomCopies {
            bottomCopyCount = participants.filter { !destroyedIds.contains($0.id) }.count
            if bottomCopyCount > 0 {
                currentY += headHeight
            }
        }

        let totalHeight = currentY + c.bottomMargin
        let size = CGSize(width: max(totalWidth, 40), height: max(totalHeight, 40))

        var groups: [GroupLayout] = []
        for (box, title) in zip(diagram.boxes, groupTitles) {
            guard let extent = groupExtent(box) else { continue }
            let rect = CGRect(
                x: extent.minX,
                y: groupTop,
                width: extent.maxX - extent.minX,
                height: max(1, totalHeight - groupTop - c.bottomMargin * 0.5)
            )
            groups.append(GroupLayout(
                box: box,
                title: title.title,
                rect: rect,
                titleRect: CGRect(
                    x: rect.midX - title.size.width / 2,
                    y: rect.minY + 3,
                    width: title.size.width,
                    height: title.size.height
                )
            ))
        }

        // A note's fill is translucent, so the lifelines it covers stop at
        // its border instead of running through its text.
        let pad = c.knockoutPad
        let knockouts = (messageLayouts.map(\.labelRect) + frames.map(\.titleRect) + dividers.map(\.titleRect))
            .filter { $0.width > 0 && $0.height > 0 }
            .map { $0.insetBy(dx: -pad, dy: -pad) }
            + noteLayouts.map(\.rect)

        var texts: [SequenceLayoutFacts.TextFact] = []
        for group in groups where !group.title.isEmpty {
            texts.append(.init(kind: .groupTitle, text: group.title, rect: group.titleRect))
        }
        for p in participants {
            if !createdIds.contains(p.id) {
                texts.append(.init(kind: .participant, text: p.label, rect: p.boxRect))
            }
            if let y = createY[p.id] {
                texts.append(.init(kind: .participant, text: p.label, rect: p.boxRect.offsetBy(dx: 0, dy: y - p.boxRect.minY)))
            }
            if bottomCopyCount > 0, !destroyedIds.contains(p.id) {
                texts.append(.init(
                    kind: .participant, text: p.label, rect: p.boxRect.offsetBy(dx: 0, dy: bottomCopyY - p.boxRect.minY)
                ))
            }
        }
        for message in messageLayouts where message.labelRect.width > 0 {
            texts.append(.init(kind: .message, text: message.wrappedText, rect: message.labelRect))
        }
        for note in noteLayouts {
            texts.append(.init(kind: .note, text: note.wrappedText, rect: note.rect))
        }
        for frame in frames where !frame.title.isEmpty {
            texts.append(.init(kind: .frameTitle, text: frame.title, rect: frame.titleRect))
        }
        for divider in dividers {
            texts.append(.init(kind: .divider, text: divider.title, rect: divider.titleRect))
        }

        let facts = SequenceLayoutFacts(
            size: size,
            participants: participants.map {
                SequenceLayoutFacts.ParticipantFact(id: $0.id, centerX: $0.centerX, rect: $0.boxRect)
            },
            messages: messageLayouts.map { message in
                SequenceLayoutFacts.MessageFact(
                    text: message.message.text,
                    y: message.y,
                    rect: message.labelRect,
                    arrowRect: arrowBounds(
                        message, participants: participants, participantIndex: participantIndex,
                        activations: activations, constants: c
                    )
                )
            },
            notes: noteLayouts.map {
                SequenceLayoutFacts.NoteFact(text: $0.note.text, y: $0.rect.minY, rect: $0.rect)
            },
            frames: frames.map {
                SequenceLayoutFacts.FrameFact(kind: $0.kind, label: $0.label, rect: $0.rect, depth: $0.depth)
            },
            dividers: dividers.map {
                SequenceLayoutFacts.DividerFact(kind: $0.kind, label: $0.label, y: $0.y, parentLabel: $0.parentLabel)
            },
            activations: activations.map {
                SequenceLayoutFacts.ActivationFact(participantId: $0.participantId, rect: $0.rect)
            },
            texts: texts,
            bottomParticipantCopyCount: bottomCopyCount,
            createdParticipantIds: createdIds.sorted(),
            destroyedParticipantIds: destroyedIds.sorted(),
            createYByParticipant: createY,
            destroyYByParticipant: destroyY
        )

        return PreparedSequenceLayout(
            facts: facts,
            participants: participants,
            messages: messageLayouts,
            notes: noteLayouts,
            frames: frames,
            dividers: dividers,
            activations: activations,
            groups: groups,
            participantIndex: participantIndex,
            constants: c,
            createY: createY,
            destroyY: destroyY,
            createdIds: createdIds,
            showBottomCopies: showBottomCopies,
            bottomCopyY: bottomCopyY,
            lifelineEndY: lifelineEndY,
            knockouts: knockouts,
            widestLabel: widestLabel,
            totalWidth: size.width,
            totalHeight: size.height,
            fontSize: configuration.fontSize,
            theme: configuration.theme
        )
    }

    /// The box a message's arrow line, or self-message loop, and its
    /// arrowheads cover.
    private static func arrowBounds(
        _ message: MessageLayout,
        participants: [ParticipantLayout],
        participantIndex: [String: Int],
        activations: [ActivationLayout],
        constants c: Constants
    ) -> CGRect {
        guard let fromIndex = participantIndex[message.message.from],
              let toIndex = participantIndex[message.message.to] else { return .zero }
        let points: [CGPoint]
        if fromIndex == toIndex {
            points = selfLoopPoints(
                message: message, participant: participants[fromIndex], activations: activations, constants: c
            )
        } else {
            let ends = straightMessageEndpoints(
                message: message, from: participants[fromIndex], to: participants[toIndex],
                activations: activations, constants: c
            )
            points = [ends.from, ends.to]
        }
        let xs = points.map(\.x)
        let ys = points.map(\.y)
        let head = c.arrowSize / 2
        return CGRect(
            x: xs.min() ?? 0,
            y: (ys.min() ?? 0) - head,
            width: (xs.max() ?? 0) - (xs.min() ?? 0),
            height: (ys.max() ?? 0) - (ys.min() ?? 0) + head * 2
        )
    }

    /// How far a frame at `depth` sits in from each side of the canvas.
    private static func frameSideInset(depth: Int, constants c: Constants) -> CGFloat {
        c.sideMargin * 0.35 + c.frameInset * CGFloat(depth)
    }

    private static func sequenceDividerTitle(kind: SequenceBlockDividerKind, label: String) -> String {
        let keyword: String
        switch kind {
        case .else: keyword = "else"
        case .and: keyword = "and"
        case .option: keyword = "option"
        }
        return label.isEmpty ? keyword : "\(keyword) \(label)"
    }

    /// A note's horizontal extent: beside its participant, centred over one,
    /// or spanning several from just outside the first lifeline to just
    /// outside the last (wider when its text needs it). Nil when none of its
    /// participants exist.
    private static func noteFrame(
        _ note: SequenceNote,
        size: CGSize,
        centers: [CGFloat],
        participantIndex: [String: Int],
        constants c: Constants
    ) -> (minX: CGFloat, width: CGFloat, maxX: CGFloat)? {
        let indices = note.actors.compactMap { participantIndex[$0] }
        guard let first = indices.first else { return nil }
        let minX: CGFloat
        var width = size.width
        switch note.position {
        case .rightOf:
            minX = centers[first] + c.noteOffset
        case .leftOf:
            minX = centers[first] - c.noteOffset - width
        case .over:
            let lo = indices.map { centers[$0] }.min() ?? centers[first]
            let hi = indices.map { centers[$0] }.max() ?? centers[first]
            if hi > lo {
                width = max(width, hi - lo + c.noteOffset * 2)
            }
            minX = (lo + hi) / 2 - width / 2
        }
        return (minX, width, minX + width)
    }

    // MARK: - Empty layout

    private static func emptyLayout(
        configuration: RenderConfiguration
    ) -> MermaidFlowchartRenderer.FlowchartLayout {
        let size = CGSize(width: 100, height: 40)
        let theme = configuration.theme
        let fontSize = configuration.fontSize
        return .custom(size: size, configuration: configuration) { ctx, origin in
            let font = CTFontCreateWithName("Helvetica" as CFString, fontSize, nil)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: theme.foregroundDim,
            ]
            let line = CTLineCreateWithAttributedString(
                NSAttributedString(string: "(empty sequence diagram)", attributes: attrs)
            )
            MermaidTextUtils.drawCTLine(line, at: CGPoint(x: origin.x + 8, y: origin.y + 8), fontSize: fontSize, in: ctx)
        }
    }

    // MARK: - Drawing

    private static func drawDiagram(
        ctx: CGContext,
        origin: CGPoint,
        prepared: PreparedSequenceLayout
    ) {
        let ox = origin.x
        let oy = origin.y
        let participants = prepared.participants
        let participantIndex = prepared.participantIndex
        let c = prepared.constants
        let fontSize = prepared.fontSize
        let theme = prepared.theme

        for group in prepared.groups {
            drawSequenceBox(ctx: ctx, ox: ox, oy: oy, group: group, constants: c, theme: theme)
        }

        for frame in prepared.frames.sorted(by: { $0.depth < $1.depth }) {
            drawFrame(ctx: ctx, ox: ox, oy: oy, frame: frame, constants: c, theme: theme)
        }

        // Lifelines and activation bars leave a gap behind every label drawn
        // across them, so text never sits on a dashed line.
        ctx.saveGState()
        if !prepared.knockouts.isEmpty {
            ctx.addRect(CGRect(x: ox, y: oy, width: prepared.totalWidth, height: prepared.totalHeight))
            for rect in prepared.knockouts {
                ctx.addRect(rect.offsetBy(dx: ox, dy: oy))
            }
            ctx.clip(using: .evenOdd)
        }
        drawLifelines(ctx: ctx, ox: ox, oy: oy, prepared: prepared)
        drawActivationBars(ctx: ctx, ox: ox, oy: oy, prepared: prepared)
        ctx.restoreGState()

        for p in participants where !prepared.createdIds.contains(p.id) {
            drawParticipantBox(
                ctx: ctx, ox: ox, oy: oy,
                participant: p,
                yOffset: 0,
                constants: c,
                fontSize: fontSize,
                theme: theme
            )
        }

        for p in participants {
            if let createY = prepared.createY[p.id] {
                drawParticipantBox(
                    ctx: ctx, ox: ox, oy: oy,
                    participant: p,
                    yOffset: createY - p.boxRect.minY,
                    constants: c,
                    fontSize: fontSize,
                    theme: theme
                )
            }
        }

        if prepared.facts.bottomParticipantCopyCount > 0 {
            for p in participants where prepared.destroyY[p.id] == nil {
                drawParticipantBox(
                    ctx: ctx, ox: ox, oy: oy,
                    participant: p,
                    yOffset: prepared.bottomCopyY - p.boxRect.minY,
                    constants: c,
                    fontSize: fontSize,
                    theme: theme
                )
            }
        }

        for divider in prepared.dividers {
            drawDivider(ctx: ctx, ox: ox, oy: oy, divider: divider, theme: theme, constants: c)
        }

        for (id, y) in prepared.destroyY {
            guard let index = participantIndex[id] else { continue }
            drawCrossMarker(
                ctx: ctx,
                at: CGPoint(x: ox + participants[index].centerX, y: oy + y),
                size: c.crossSize * 1.4,
                theme: theme
            )
        }

        for message in prepared.messages {
            drawMessage(ctx: ctx, ox: ox, oy: oy, message: message, prepared: prepared)
        }

        // Draw notes after messages so note boxes stay readable.
        for note in prepared.notes {
            drawNote(ctx: ctx, ox: ox, oy: oy, note: note, constants: c, theme: theme)
        }
    }

    // MARK: - Participant grouping boxes

    private static func drawSequenceBox(
        ctx: CGContext,
        ox: CGFloat,
        oy: CGFloat,
        group: GroupLayout,
        constants c: Constants,
        theme: RenderTheme
    ) {
        let rect = group.rect.offsetBy(dx: ox, dy: oy)
        ctx.saveGState()
        let fillColor = group.box.color.flatMap { parseSequenceColor($0, theme: theme) }
            ?? theme.foregroundDim.copy(alpha: 0.06)
            ?? theme.background
        ctx.setFillColor(fillColor)
        ctx.setStrokeColor(theme.foregroundDim.copy(alpha: 0.25) ?? theme.foregroundDim)
        ctx.setLineWidth(1.0)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 6, cornerHeight: 6, transform: nil))
        ctx.drawPath(using: .fillStroke)
        ctx.restoreGState()

        guard !group.title.isEmpty else { return }
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, c.titleFontSize, nil)
        MermaidTextUtils.drawText(
            group.title,
            at: CGPoint(x: ox + group.titleRect.minX, y: oy + group.titleRect.minY),
            width: group.titleRect.width,
            font: font,
            fontSize: c.titleFontSize,
            foregroundColor: theme.foreground,
            alignment: .center,
            in: ctx
        )
    }

    // MARK: - Lifelines

    private static func drawLifelines(
        ctx: CGContext,
        ox: CGFloat, oy: CGFloat,
        prepared: PreparedSequenceLayout
    ) {
        let c = prepared.constants
        ctx.saveGState()
        ctx.setStrokeColor(prepared.theme.foregroundDim)
        ctx.setLineWidth(1.0)
        ctx.setLineDash(phase: 0, lengths: c.lifelineDash)

        for p in prepared.participants {
            let x = ox + p.centerX
            let startY: CGFloat
            if let createY = prepared.createY[p.id] {
                startY = oy + createY + p.boxRect.height
            } else {
                startY = oy + p.boxRect.maxY
            }
            let endY = oy + (prepared.destroyY[p.id] ?? prepared.lifelineEndY)
            // One stroke per lifeline: Core Graphics rasterizes a path over
            // its whole bounding box, and one path holding every lifeline
            // spans the full canvas.
            ctx.move(to: CGPoint(x: x, y: startY))
            ctx.addLine(to: CGPoint(x: x, y: max(endY, startY)))
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    private static func drawActivationBars(
        ctx: CGContext,
        ox: CGFloat,
        oy: CGFloat,
        prepared: PreparedSequenceLayout
    ) {
        ctx.saveGState()
        ctx.setFillColor(prepared.theme.background)
        ctx.setStrokeColor(prepared.theme.foreground)
        ctx.setLineWidth(1.2)
        for bar in prepared.activations {
            let rect = bar.rect.offsetBy(dx: ox, dy: oy)
            ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 2, cornerHeight: 2, transform: nil))
            ctx.drawPath(using: .fillStroke)
        }
        ctx.restoreGState()
    }

    private static func drawFrame(
        ctx: CGContext,
        ox: CGFloat,
        oy: CGFloat,
        frame: FrameLayout,
        constants c: Constants,
        theme: RenderTheme
    ) {
        let rect = frame.rect.offsetBy(dx: ox, dy: oy)
        let fakeBlock = SequenceBlock(kind: frame.kind, label: frame.label, elseBlocks: nil)
        ctx.saveGState()
        ctx.setLineWidth(1.1)
        ctx.setStrokeColor(sequenceBlockStrokeColor(frame.kind, theme: theme))
        ctx.setFillColor(sequenceBlockFillColor(fakeBlock, theme: theme))
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 7, cornerHeight: 7, transform: nil))
        ctx.drawPath(using: .fillStroke)
        ctx.restoreGState()

        guard !frame.title.isEmpty else { return }
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, c.titleFontSize, nil)
        MermaidTextUtils.drawText(
            frame.title,
            at: CGPoint(x: ox + frame.titleRect.minX, y: oy + frame.titleRect.minY),
            font: font,
            fontSize: c.titleFontSize,
            foregroundColor: theme.foreground,
            in: ctx
        )
    }

    /// An else/and/option divider: a dashed line across its frame with the
    /// keyword and condition under it.
    private static func drawDivider(
        ctx: CGContext,
        ox: CGFloat,
        oy: CGFloat,
        divider: DividerLayout,
        theme: RenderTheme,
        constants c: Constants
    ) {
        let y = oy + divider.y
        let x = ox + divider.x
        ctx.saveGState()
        ctx.setStrokeColor(theme.foregroundDim.copy(alpha: 0.55) ?? theme.foregroundDim)
        ctx.setLineWidth(1.0)
        ctx.setLineDash(phase: 0, lengths: c.dashLengths)
        ctx.move(to: CGPoint(x: x + 4, y: y))
        ctx.addLine(to: CGPoint(x: x + divider.width - 4, y: y))
        ctx.strokePath()
        ctx.restoreGState()

        let font = CTFontCreateWithName("Helvetica" as CFString, c.dividerFontSize, nil)
        MermaidTextUtils.drawText(
            divider.title,
            at: CGPoint(x: ox + divider.titleRect.minX, y: oy + divider.titleRect.minY),
            font: font,
            fontSize: c.dividerFontSize,
            foregroundColor: theme.foreground,
            in: ctx
        )
    }

    // MARK: - Participant boxes

    private static func drawParticipantBox(
        ctx: CGContext,
        ox: CGFloat, oy: CGFloat,
        participant p: ParticipantLayout,
        yOffset: CGFloat,
        constants c: Constants,
        fontSize: CGFloat,
        theme: RenderTheme
    ) {
        let rect = p.boxRect.offsetBy(dx: ox, dy: oy + yOffset)
        let label = p.wrappedLabel.isEmpty ? p.label : p.wrappedLabel

        if p.isActor || p.kind == .actor {
            drawActorStickFigure(
                ctx: ctx,
                centerX: rect.midX,
                topY: rect.minY,
                constants: c,
                fontSize: fontSize,
                theme: theme,
                label: label
            )
        } else {
            drawParticipantSymbol(
                kind: p.kind,
                rect: rect,
                fontSize: fontSize,
                theme: theme,
                in: ctx
            )

            let font = CTFontCreateWithName("Helvetica" as CFString, fontSize, nil)
            MermaidTextUtils.drawText(
                label,
                centeredIn: rect.insetBy(dx: c.boxPadH * 0.25, dy: 0),
                font: font,
                fontSize: fontSize,
                foregroundColor: theme.foreground,
                in: ctx
            )
        }
    }

    private static func drawParticipantSymbol(
        kind: SequenceParticipantKind,
        rect: CGRect,
        fontSize: CGFloat,
        theme: RenderTheme,
        in ctx: CGContext
    ) {
        ctx.saveGState()
        ctx.setFillColor(theme.background)
        ctx.setStrokeColor(theme.foreground)
        ctx.setLineWidth(1.5)

        switch kind {
        case .database:
            drawDatabaseParticipant(rect: rect, theme: theme, in: ctx)
        case .collections:
            drawStackedParticipant(rect: rect, theme: theme, in: ctx)
        case .queue:
            drawQueueParticipant(rect: rect, theme: theme, in: ctx)
        case .boundary:
            drawBoundaryParticipant(rect: rect, fontSize: fontSize, theme: theme, in: ctx)
        case .control:
            drawControlParticipant(rect: rect, fontSize: fontSize, theme: theme, in: ctx)
        case .entity:
            drawEntityParticipant(rect: rect, fontSize: fontSize, theme: theme, in: ctx)
        case .participant, .actor:
            let path = CGPath(
                roundedRect: rect,
                cornerWidth: 4,
                cornerHeight: 4,
                transform: nil
            )
            ctx.addPath(path)
            ctx.drawPath(using: .fillStroke)
        }

        ctx.restoreGState()
    }

    private static func drawDatabaseParticipant(
        rect: CGRect,
        theme: RenderTheme,
        in ctx: CGContext
    ) {
        let ellipseHeight = min(rect.height * 0.32, 16)
        let bodyRect = rect.insetBy(dx: 0, dy: ellipseHeight / 2)
        ctx.fill(bodyRect)
        ctx.stroke(bodyRect)
        ctx.fillEllipse(in: CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: ellipseHeight))
        ctx.strokeEllipse(in: CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: ellipseHeight))
        ctx.strokeEllipse(in: CGRect(x: rect.minX, y: rect.maxY - ellipseHeight, width: rect.width, height: ellipseHeight))
        ctx.setStrokeColor(theme.foregroundDim)
        ctx.move(to: CGPoint(x: rect.minX, y: rect.minY + ellipseHeight / 2))
        ctx.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - ellipseHeight / 2))
        ctx.move(to: CGPoint(x: rect.maxX, y: rect.minY + ellipseHeight / 2))
        ctx.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - ellipseHeight / 2))
        ctx.strokePath()
    }

    private static func drawStackedParticipant(
        rect: CGRect,
        theme: RenderTheme,
        in ctx: CGContext
    ) {
        let offset = min(rect.height * 0.16, 8)
        let back = rect.offsetBy(dx: offset, dy: -offset).insetBy(dx: 0, dy: offset)
        let front = rect.insetBy(dx: offset, dy: 0)
        ctx.addPath(CGPath(roundedRect: back, cornerWidth: 4, cornerHeight: 4, transform: nil))
        ctx.drawPath(using: .fillStroke)
        ctx.setFillColor(theme.background)
        ctx.addPath(CGPath(roundedRect: front, cornerWidth: 4, cornerHeight: 4, transform: nil))
        ctx.drawPath(using: .fillStroke)
    }

    private static func drawQueueParticipant(
        rect: CGRect,
        theme: RenderTheme,
        in ctx: CGContext
    ) {
        let radius = rect.height / 2
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
        ctx.drawPath(using: .fillStroke)
        ctx.setStrokeColor(theme.foregroundDim)
        let inset = rect.width * 0.12
        for fraction in [0.33, 0.66] {
            let x = rect.minX + rect.width * fraction
            ctx.move(to: CGPoint(x: x, y: rect.minY + inset * 0.25))
            ctx.addLine(to: CGPoint(x: x, y: rect.maxY - inset * 0.25))
        }
        ctx.strokePath()
    }

    private static func drawBoundaryParticipant(
        rect: CGRect,
        fontSize: CGFloat,
        theme: RenderTheme,
        in ctx: CGContext
    ) {
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 4, cornerHeight: 4, transform: nil))
        ctx.drawPath(using: .fillStroke)
        ctx.setStrokeColor(theme.foregroundDim)
        ctx.setLineWidth(2)
        let x = rect.minX + fontSize * 0.65
        ctx.move(to: CGPoint(x: x, y: rect.minY + 4))
        ctx.addLine(to: CGPoint(x: x, y: rect.maxY - 4))
        ctx.strokePath()
    }

    private static func drawControlParticipant(
        rect: CGRect,
        fontSize: CGFloat,
        theme: RenderTheme,
        in ctx: CGContext
    ) {
        let radius = min(rect.height * 0.35, fontSize)
        let box = rect.insetBy(dx: radius * 0.25, dy: 0)
        ctx.addPath(CGPath(roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil))
        ctx.drawPath(using: .fillStroke)
        ctx.setStrokeColor(theme.foregroundDim)
        ctx.move(to: CGPoint(x: box.midX - radius * 0.5, y: box.minY + radius * 0.7))
        ctx.addLine(to: CGPoint(x: box.midX, y: box.minY + radius * 0.25))
        ctx.addLine(to: CGPoint(x: box.midX + radius * 0.5, y: box.minY + radius * 0.7))
        ctx.strokePath()
    }

    private static func drawEntityParticipant(
        rect: CGRect,
        fontSize: CGFloat,
        theme: RenderTheme,
        in ctx: CGContext
    ) {
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 4, cornerHeight: 4, transform: nil))
        ctx.drawPath(using: .fillStroke)
        ctx.setStrokeColor(theme.foregroundDim)
        let underlineY = rect.maxY - max(5, fontSize * 0.35)
        ctx.move(to: CGPoint(x: rect.minX + 8, y: underlineY))
        ctx.addLine(to: CGPoint(x: rect.maxX - 8, y: underlineY))
        ctx.strokePath()
    }

    private static func appendParticipantRegions(
        _ participant: ParticipantLayout,
        yOffset: CGFloat,
        constants c: Constants,
        fontSize: CGFloat,
        precedence: Int,
        into regions: inout [SemanticRegion]
    ) {
        let targetID = MermaidSemanticID.participant(participant.id)
        if participant.isActor || participant.kind == .actor {
            let label = participant.wrappedLabel.isEmpty ? participant.label : participant.wrappedLabel
            let ink = actorInkLayout(
                centerX: participant.centerX,
                topY: participant.boxRect.minY + yOffset,
                label: label,
                constants: c,
                fontSize: fontSize
            )
            regions.append(SemanticRegion(
                targetID: targetID,
                geometry: .rectangle(ink.figureRect),
                precedence: precedence
            ))
            if ink.labelRect.width > 0, ink.labelRect.height > 0 {
                regions.append(SemanticRegion(
                    targetID: targetID,
                    geometry: .rectangle(ink.labelRect),
                    precedence: precedence
                ))
            }
        } else {
            regions.append(SemanticRegion(
                targetID: targetID,
                geometry: .rectangle(participant.boxRect.offsetBy(dx: 0, dy: yOffset)),
                precedence: precedence
            ))
        }
    }

    private struct ActorInkLayout {
        var headRect: CGRect
        var neck: CGPoint
        var bodyEnd: CGPoint
        var armSpan: CGFloat
        var armY: CGFloat
        var legLen: CGFloat
        var figureRect: CGRect
        var labelOrigin: CGPoint
        var labelSize: CGSize
        var labelRect: CGRect
        var font: CTFont
    }

    private static func actorInkLayout(
        centerX: CGFloat,
        topY: CGFloat,
        label: String,
        constants c: Constants,
        fontSize: CGFloat
    ) -> ActorInkLayout {
        let headRadius = c.fontSize * 0.4
        let bodyLen = c.fontSize * 0.6
        let armSpan = c.fontSize * 0.5
        let legLen = c.fontSize * 0.5
        let headCenterY = topY + headRadius
        let neckY = headCenterY + headRadius
        let bodyEndY = neckY + bodyLen
        let feetY = bodyEndY + legLen
        let font = CTFontCreateWithName("Helvetica" as CFString, fontSize, nil)
        let textSize = MermaidTextUtils.measureText(label, font: font, fontSize: fontSize)
        let labelOrigin = CGPoint(x: centerX - textSize.width / 2, y: feetY + c.fontSize * 0.3)
        let labelRect = CGRect(origin: labelOrigin, size: CGSize(width: max(textSize.width, 1), height: max(textSize.height, 1)))
        return ActorInkLayout(
            headRect: CGRect(
                x: centerX - headRadius,
                y: headCenterY - headRadius,
                width: headRadius * 2,
                height: headRadius * 2
            ),
            neck: CGPoint(x: centerX, y: neckY),
            bodyEnd: CGPoint(x: centerX, y: bodyEndY),
            armSpan: armSpan,
            armY: neckY + bodyLen * 0.3,
            legLen: legLen,
            figureRect: CGRect(x: centerX - armSpan, y: topY, width: armSpan * 2, height: feetY - topY),
            labelOrigin: labelOrigin,
            labelSize: textSize,
            labelRect: labelRect,
            font: font
        )
    }

    private static func straightMessageEndpoints(
        message: MessageLayout,
        from: ParticipantLayout,
        to: ParticipantLayout,
        activations: [ActivationLayout],
        constants c: Constants
    ) -> (from: CGPoint, to: CGPoint) {
        func inset(for participantId: String) -> CGFloat {
            activationInset(participantId: participantId, y: message.y, activations: activations, constants: c)
        }

        var fromX = from.centerX
        var toX = to.centerX
        if from.id != to.id {
            let goingRight = toX > fromX
            fromX += goingRight ? inset(for: message.message.from) : -inset(for: message.message.from)
            toX += goingRight ? -inset(for: message.message.to) : inset(for: message.message.to)
        }
        return (CGPoint(x: fromX, y: message.y), CGPoint(x: toX, y: message.y))
    }

    // MARK: - Actor stick figure

    private static func drawActorStickFigure(
        ctx: CGContext,
        centerX: CGFloat,
        topY: CGFloat,
        constants c: Constants,
        fontSize: CGFloat,
        theme: RenderTheme,
        label: String
    ) {
        let ink = actorInkLayout(
            centerX: centerX,
            topY: topY,
            label: label,
            constants: c,
            fontSize: fontSize
        )

        ctx.saveGState()
        ctx.setStrokeColor(theme.foreground)
        ctx.setLineWidth(1.5)
        ctx.strokeEllipse(in: ink.headRect)
        ctx.move(to: ink.neck)
        ctx.addLine(to: ink.bodyEnd)
        ctx.move(to: CGPoint(x: centerX - ink.armSpan, y: ink.armY))
        ctx.addLine(to: CGPoint(x: centerX + ink.armSpan, y: ink.armY))
        ctx.move(to: ink.bodyEnd)
        ctx.addLine(to: CGPoint(x: centerX - ink.armSpan * 0.7, y: ink.bodyEnd.y + ink.legLen))
        ctx.move(to: ink.bodyEnd)
        ctx.addLine(to: CGPoint(x: centerX + ink.armSpan * 0.7, y: ink.bodyEnd.y + ink.legLen))
        ctx.strokePath()
        ctx.restoreGState()

        MermaidTextUtils.drawText(
            label,
            at: ink.labelOrigin,
            width: ink.labelSize.width,
            font: ink.font,
            fontSize: fontSize,
            foregroundColor: theme.foreground,
            alignment: .center,
            in: ctx
        )
    }

    // MARK: - Blocks and background rects

    private static func sequenceBlockTitle(_ block: SequenceBlock) -> String {
        switch block.kind {
        case .rect:
            return ""
        case .loop:
            return block.label.isEmpty ? "loop" : "loop \(block.label)"
        case .alt:
            return block.label.isEmpty ? "alt" : "alt \(block.label)"
        case .opt:
            return block.label.isEmpty ? "opt" : "opt \(block.label)"
        case .par:
            return block.label.isEmpty ? "par" : "par \(block.label)"
        case .critical:
            return block.label.isEmpty ? "critical" : "critical \(block.label)"
        case .break:
            return block.label.isEmpty ? "break" : "break \(block.label)"
        }
    }

    private static func sequenceBlockFillColor(_ block: SequenceBlock, theme: RenderTheme) -> CGColor {
        if block.kind == .rect {
            return parseSequenceColor(block.label, theme: theme)
                ?? theme.accentBlue.copy(alpha: 0.12)
                ?? theme.background
        }
        return theme.foregroundDim.copy(alpha: 0.06) ?? theme.background
    }

    private static func sequenceBlockStrokeColor(_ kind: SequenceBlockKind, theme: RenderTheme) -> CGColor {
        if kind == .rect {
            return theme.accentBlue.copy(alpha: 0.25) ?? theme.foregroundDim
        }
        return theme.foregroundDim.copy(alpha: 0.35) ?? theme.foregroundDim
    }

    private static func parseSequenceColor(_ raw: String, theme: RenderTheme) -> CGColor? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if value.lowercased() == "transparent" {
            return theme.background.copy(alpha: 0.0)
        }
        if value.lowercased().hasPrefix("rgb") {
            return parseRGBColor(value)
        }
        if value.lowercased().hasPrefix("hsl") {
            return parseHSLColor(value)
        }
        if let named = namedSequenceColor(value.lowercased()) {
            return named
        }
        return nil
    }

    private static func namedSequenceColor(_ name: String) -> CGColor? {
        let alpha: CGFloat = 0.16
        switch name {
        case "aqua", "cyan":
            return CGColor(srgbRed: 0, green: 1, blue: 1, alpha: alpha)
        case "black":
            return CGColor(srgbRed: 0, green: 0, blue: 0, alpha: alpha)
        case "blue":
            return CGColor(srgbRed: 0, green: 0.2, blue: 1, alpha: alpha)
        case "brown":
            return CGColor(srgbRed: 0.6, green: 0.3, blue: 0.1, alpha: alpha)
        case "gray", "grey":
            return CGColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: alpha)
        case "green", "lime":
            return CGColor(srgbRed: 0, green: 0.75, blue: 0.2, alpha: alpha)
        case "magenta", "purple", "violet":
            return CGColor(srgbRed: 0.55, green: 0.25, blue: 0.9, alpha: alpha)
        case "orange":
            return CGColor(srgbRed: 1, green: 0.55, blue: 0, alpha: alpha)
        case "pink":
            return CGColor(srgbRed: 1, green: 0.45, blue: 0.75, alpha: alpha)
        case "red":
            return CGColor(srgbRed: 1, green: 0.1, blue: 0.1, alpha: alpha)
        case "white":
            return CGColor(srgbRed: 1, green: 1, blue: 1, alpha: alpha)
        case "yellow":
            return CGColor(srgbRed: 1, green: 0.9, blue: 0, alpha: alpha)
        default:
            return nil
        }
    }

    private static func parseRGBColor(_ value: String) -> CGColor? {
        guard let colorParts = functionalColorParts(value),
              colorParts.count == 3 || colorParts.count == 4,
              let red = Double(colorParts[0]),
              let green = Double(colorParts[1]),
              let blue = Double(colorParts[2])
        else { return nil }
        let alpha = colorParts.count == 4 ? (Double(colorParts[3]) ?? 1.0) : 1.0
        return CGColor(
            srgbRed: CGFloat(red / 255.0),
            green: CGFloat(green / 255.0),
            blue: CGFloat(blue / 255.0),
            alpha: CGFloat(alpha) * 0.22
        )
    }

    private static func parseHSLColor(_ value: String) -> CGColor? {
        guard let colorParts = functionalColorParts(value),
              colorParts.count == 3 || colorParts.count == 4,
              let hueValue = Double(colorParts[0]),
              let saturation = percentageValue(colorParts[1]),
              let lightness = percentageValue(colorParts[2])
        else { return nil }
        let alpha = colorParts.count == 4 ? alphaValue(colorParts[3]) : 1.0
        let chroma = (1 - abs(2 * lightness - 1)) * saturation
        let hue = (hueValue.truncatingRemainder(dividingBy: 360) + 360)
            .truncatingRemainder(dividingBy: 360) / 60
        let x = chroma * (1 - abs(hue.truncatingRemainder(dividingBy: 2) - 1))
        let match = lightness - chroma / 2
        let rgbPrime: [Double]
        switch hue {
        case 0..<1:
            rgbPrime = [chroma, x, 0]
        case 1..<2:
            rgbPrime = [x, chroma, 0]
        case 2..<3:
            rgbPrime = [0, chroma, x]
        case 3..<4:
            rgbPrime = [0, x, chroma]
        case 4..<5:
            rgbPrime = [x, 0, chroma]
        default:
            rgbPrime = [chroma, 0, x]
        }
        return CGColor(
            srgbRed: CGFloat(rgbPrime[0] + match),
            green: CGFloat(rgbPrime[1] + match),
            blue: CGFloat(rgbPrime[2] + match),
            alpha: CGFloat(alpha) * 0.22
        )
    }

    private static func functionalColorParts(_ value: String) -> [String]? {
        guard let open = value.firstIndex(of: "("),
              let close = value.lastIndex(of: ")"),
              open < close
        else { return nil }
        let bodyStart = value.index(after: open)
        return value[bodyStart..<close]
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func percentageValue(_ value: String) -> Double? {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if trimmed.hasSuffix("%") {
            return Double(trimmed.dropLast()).map { min(max($0 / 100.0, 0), 1) }
        }
        return Double(trimmed).map { min(max($0, 0), 1) }
    }

    private static func alphaValue(_ value: String) -> Double {
        percentageValue(value) ?? Double(value.trimmingCharacters(in: .whitespaces)) ?? 1.0
    }

    // MARK: - Notes

    private static func drawNote(
        ctx: CGContext,
        ox: CGFloat, oy: CGFloat,
        note: NoteLayout,
        constants c: Constants,
        theme: RenderTheme
    ) {
        let rect = note.rect.offsetBy(dx: ox, dy: oy)
        ctx.saveGState()
        ctx.setFillColor(theme.accentYellow.copy(alpha: 0.22) ?? theme.background)
        ctx.setStrokeColor(theme.accentOrange.copy(alpha: 0.78) ?? theme.foregroundDim)
        ctx.setLineWidth(1.2)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 6, cornerHeight: 6, transform: nil))
        ctx.drawPath(using: .fillStroke)
        ctx.restoreGState()

        let font = CTFontCreateWithName("Helvetica" as CFString, c.labelFontSize, nil)
        MermaidTextUtils.drawText(
            note.wrappedText,
            centeredIn: rect.insetBy(dx: c.notePadH * 0.5, dy: c.notePadV * 0.35),
            font: font,
            fontSize: c.labelFontSize,
            foregroundColor: theme.foreground,
            in: ctx
        )
    }

    // MARK: - Messages

    private static func drawMessage(
        ctx: CGContext,
        ox: CGFloat, oy: CGFloat,
        message ml: MessageLayout,
        prepared: PreparedSequenceLayout
    ) {
        guard let fromIndex = prepared.participantIndex[ml.message.from],
              let toIndex = prepared.participantIndex[ml.message.to] else { return }
        let c = prepared.constants
        let theme = prepared.theme
        let from = prepared.participants[fromIndex]
        let to = prepared.participants[toIndex]
        let style = ml.message.arrowStyle

        ctx.saveGState()
        ctx.setStrokeColor(theme.foreground)
        ctx.setLineWidth(1.5)
        if isDashedStyle(style) {
            ctx.setLineDash(phase: 0, lengths: c.dashLengths)
        }
        let start: CGPoint
        let end: CGPoint
        let pointsRight: Bool
        if fromIndex == toIndex {
            // Out from the lifeline, down, and back: right, down, left.
            let loop = selfLoopPoints(
                message: ml, participant: from, activations: prepared.activations, constants: c
            ).map { CGPoint(x: ox + $0.x, y: oy + $0.y) }
            ctx.addLines(between: loop)
            start = loop[0]
            end = loop[loop.count - 1]
            pointsRight = false
        } else {
            let ends = straightMessageEndpoints(
                message: ml, from: from, to: to, activations: prepared.activations, constants: c
            )
            start = CGPoint(x: ox + ends.from.x, y: oy + ends.from.y)
            end = CGPoint(x: ox + ends.to.x, y: oy + ends.to.y)
            ctx.move(to: start)
            ctx.addLine(to: end)
            pointsRight = end.x > start.x
        }
        ctx.strokePath()
        ctx.restoreGState()

        drawEndMarker(ctx: ctx, at: end, pointingRight: pointsRight, style: style, constants: c, theme: theme)
        drawStartMarker(
            ctx: ctx,
            at: start,
            pointingRight: fromIndex == toIndex ? false : !pointsRight,
            style: style,
            constants: c,
            theme: theme
        )
        drawCentralConnectionMarkers(ctx: ctx, from: start, to: end, message: ml.message, constants: c, theme: theme)

        guard ml.labelRect.width > 0 else { return }
        let font = CTFontCreateWithName("Helvetica" as CFString, c.labelFontSize, nil)
        MermaidTextUtils.drawText(
            ml.wrappedText,
            at: CGPoint(x: ox + ml.labelRect.minX, y: oy + ml.labelRect.minY),
            width: ml.labelRect.width,
            font: font,
            fontSize: c.labelFontSize,
            foregroundColor: theme.foreground,
            alignment: .center,
            in: ctx
        )
    }

    /// A self-message's loop in layout space: from its lifeline (or the
    /// right side of an activation bar there) out, down, and back.
    private static func selfLoopPoints(
        message: MessageLayout,
        participant: ParticipantLayout,
        activations: [ActivationLayout],
        constants c: Constants
    ) -> [CGPoint] {
        let x = participant.centerX
            + activationInset(participantId: participant.id, y: message.y, activations: activations, constants: c)
        let y = message.y
        return [
            CGPoint(x: x, y: y),
            CGPoint(x: x + c.selfLoopWidth, y: y),
            CGPoint(x: x + c.selfLoopWidth, y: y + c.selfLoopHeight),
            CGPoint(x: x, y: y + c.selfLoopHeight),
        ]
    }

    /// How far an arrow at `y` starts or ends off a lifeline: half an
    /// activation bar when one is open there, else nothing.
    private static func activationInset(
        participantId: String,
        y: CGFloat,
        activations: [ActivationLayout],
        constants c: Constants
    ) -> CGFloat {
        let active = activations.contains {
            $0.participantId == participantId && $0.rect.minY - 0.5 <= y && y <= $0.rect.maxY + 0.5
        }
        return active ? c.activationWidth / 2 + 1 : 0
    }

    // MARK: - Markers (arrowhead, open, cross)

    private enum HalfMarkerSide {
        case top
        case bottom
    }

    private static func drawEndMarker(
        ctx: CGContext,
        at tip: CGPoint,
        pointingRight: Bool,
        style: SequenceArrowStyle,
        constants c: Constants,
        theme: RenderTheme
    ) {
        switch style {
        case .solid, .dashed, .solidBidirectional, .dashedBidirectional:
            drawFilledArrowhead(ctx: ctx, at: tip, pointingRight: pointingRight, size: c.arrowSize, theme: theme)
        case .solidTopHalfArrow, .dashedTopHalfArrow:
            drawHalfArrowhead(ctx: ctx, at: tip, pointingRight: pointingRight, side: .top, filled: true, size: c.arrowSize, theme: theme)
        case .solidBottomHalfArrow, .dashedBottomHalfArrow:
            drawHalfArrowhead(ctx: ctx, at: tip, pointingRight: pointingRight, side: .bottom, filled: true, size: c.arrowSize, theme: theme)
        case .solidTopStickHalfArrow, .dashedTopStickHalfArrow:
            drawHalfArrowhead(ctx: ctx, at: tip, pointingRight: pointingRight, side: .top, filled: false, size: c.arrowSize, theme: theme)
        case .solidBottomStickHalfArrow, .dashedBottomStickHalfArrow:
            drawHalfArrowhead(ctx: ctx, at: tip, pointingRight: pointingRight, side: .bottom, filled: false, size: c.arrowSize, theme: theme)
        case .solidOpen, .dashedOpen, .solidAsync, .dashedAsync,
             .solidReverseTopHalfArrow, .dashedReverseTopHalfArrow,
             .solidReverseBottomHalfArrow, .dashedReverseBottomHalfArrow,
             .solidReverseTopStickHalfArrow, .dashedReverseTopStickHalfArrow:
            // No end marker — open or reverse-only end.
            break
        case .solidCross, .dashedCross:
            drawCrossMarker(ctx: ctx, at: tip, size: c.crossSize, theme: theme)
        }
    }

    private static func drawStartMarker(
        ctx: CGContext,
        at tip: CGPoint,
        pointingRight: Bool,
        style: SequenceArrowStyle,
        constants c: Constants,
        theme: RenderTheme
    ) {
        switch style {
        case .solidBidirectional, .dashedBidirectional:
            drawFilledArrowhead(ctx: ctx, at: tip, pointingRight: pointingRight, size: c.arrowSize, theme: theme)
        case .solidReverseTopHalfArrow, .dashedReverseTopHalfArrow:
            drawHalfArrowhead(ctx: ctx, at: tip, pointingRight: pointingRight, side: .top, filled: true, size: c.arrowSize, theme: theme)
        case .solidReverseBottomHalfArrow, .dashedReverseBottomHalfArrow:
            drawHalfArrowhead(ctx: ctx, at: tip, pointingRight: pointingRight, side: .bottom, filled: true, size: c.arrowSize, theme: theme)
        case .solidReverseTopStickHalfArrow, .dashedReverseTopStickHalfArrow:
            drawHalfArrowhead(ctx: ctx, at: tip, pointingRight: pointingRight, side: .top, filled: false, size: c.arrowSize, theme: theme)
        case .solid, .dashed, .solidOpen, .dashedOpen,
             .solidCross, .dashedCross, .solidAsync, .dashedAsync,
             .solidTopHalfArrow, .dashedTopHalfArrow,
             .solidBottomHalfArrow, .dashedBottomHalfArrow,
             .solidTopStickHalfArrow, .dashedTopStickHalfArrow,
             .solidBottomStickHalfArrow, .dashedBottomStickHalfArrow:
            break
        }
    }

    private static func drawFilledArrowhead(
        ctx: CGContext,
        at tip: CGPoint,
        pointingRight: Bool,
        size: CGFloat,
        theme: RenderTheme
    ) {
        let direction: CGFloat = pointingRight ? -1 : 1
        let spread: CGFloat = .pi / 6

        let left = CGPoint(
            x: tip.x + direction * size * cos(spread),
            y: tip.y - size * sin(spread)
        )
        let right = CGPoint(
            x: tip.x + direction * size * cos(spread),
            y: tip.y + size * sin(spread)
        )

        ctx.saveGState()
        ctx.setFillColor(theme.foreground)
        ctx.move(to: tip)
        ctx.addLine(to: left)
        ctx.addLine(to: right)
        ctx.closePath()
        ctx.fillPath()
        ctx.restoreGState()
    }

    private static func drawHalfArrowhead(
        ctx: CGContext,
        at tip: CGPoint,
        pointingRight: Bool,
        side: HalfMarkerSide,
        filled: Bool,
        size: CGFloat,
        theme: RenderTheme
    ) {
        let direction: CGFloat = pointingRight ? -1 : 1
        let vertical: CGFloat = side == .top ? -1 : 1
        let spread: CGFloat = .pi / 6
        let wing = CGPoint(
            x: tip.x + direction * size * cos(spread),
            y: tip.y + vertical * size * sin(spread)
        )

        ctx.saveGState()
        if filled {
            let base = CGPoint(x: tip.x + direction * size * 0.55, y: tip.y)
            ctx.setFillColor(theme.foreground)
            ctx.move(to: tip)
            ctx.addLine(to: wing)
            ctx.addLine(to: base)
            ctx.closePath()
            ctx.fillPath()
        } else {
            ctx.setStrokeColor(theme.foreground)
            ctx.setLineWidth(1.5)
            ctx.move(to: tip)
            ctx.addLine(to: wing)
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    private static func drawCentralConnectionMarkers(
        ctx: CGContext,
        from: CGPoint,
        to: CGPoint,
        message: SequenceMessage,
        constants c: Constants,
        theme: RenderTheme
    ) {
        guard message.fromCentral || message.toCentral else { return }
        let radius = c.arrowSize * 0.45
        ctx.saveGState()
        ctx.setFillColor(theme.background)
        ctx.setStrokeColor(theme.foreground)
        ctx.setLineWidth(1.5)
        if message.fromCentral {
            ctx.fillEllipse(in: CGRect(x: from.x - radius, y: from.y - radius, width: radius * 2, height: radius * 2))
            ctx.strokeEllipse(in: CGRect(x: from.x - radius, y: from.y - radius, width: radius * 2, height: radius * 2))
        }
        if message.toCentral {
            ctx.fillEllipse(in: CGRect(x: to.x - radius, y: to.y - radius, width: radius * 2, height: radius * 2))
            ctx.strokeEllipse(in: CGRect(x: to.x - radius, y: to.y - radius, width: radius * 2, height: radius * 2))
        }
        ctx.restoreGState()
    }

    private static func drawCrossMarker(
        ctx: CGContext,
        at center: CGPoint,
        size: CGFloat,
        theme: RenderTheme
    ) {
        ctx.saveGState()
        ctx.setStrokeColor(theme.foreground)
        ctx.setLineWidth(2.0)
        ctx.move(to: CGPoint(x: center.x - size, y: center.y - size))
        ctx.addLine(to: CGPoint(x: center.x + size, y: center.y + size))
        ctx.move(to: CGPoint(x: center.x + size, y: center.y - size))
        ctx.addLine(to: CGPoint(x: center.x - size, y: center.y + size))
        ctx.strokePath()
        ctx.restoreGState()
    }

    // MARK: - Helpers

    private static func sequenceNumberLabels(for diagram: SequenceDiagram) -> [String?] {
        guard diagram.autonumber else {
            return Array(repeating: nil, count: diagram.messages.count)
        }

        var labels: [String?] = []
        var value = diagram.autonumberStart
        for _ in diagram.messages {
            labels.append(formatSequenceNumber(value))
            value += diagram.autonumberIncrement
        }
        return labels
    }

    /// Wraps a message label to `maxWidth`, keeping an autonumber prefix
    /// on the first line with the start of the text. With `keepWords` the
    /// width never drops below the widest word, so words never split.
    private static func wrapMessageLabel(
        _ text: String,
        sequenceNumber: String?,
        maxWidth: CGFloat,
        keepWords: Bool,
        font: CTFont,
        fontSize: CGFloat
    ) -> String {
        let prefix = sequenceNumber.map { text.isEmpty ? "\($0)." : "\($0). " } ?? ""
        guard !text.isEmpty else { return prefix }
        let prefixWidth = prefix.isEmpty ? 0 : MermaidTextUtils.lineWidth(prefix, font: font, fontSize: fontSize)
        var width = maxWidth - prefixWidth
        if keepWords {
            width = max(width, MermaidTextUtils.widestWord(text, font: font, fontSize: fontSize))
        }
        return prefix + MermaidTextUtils.wrapText(text, maxWidth: width, font: font, fontSize: fontSize)
    }

    private static func formatSequenceNumber(_ value: Double) -> String {
        let rounded = (value * 100).rounded() / 100
        if rounded.rounded(.towardZero) == rounded {
            return String(Int(rounded))
        }

        var text = String(format: "%.2f", rounded)
        while text.last == "0" {
            text.removeLast()
        }
        if text.last == "." {
            text.removeLast()
        }
        return text
    }

    private static func isDashedStyle(_ style: SequenceArrowStyle) -> Bool {
        switch style {
        case .dashed, .dashedOpen, .dashedCross, .dashedAsync,
             .dashedBidirectional,
             .dashedTopHalfArrow, .dashedBottomHalfArrow,
             .dashedReverseTopHalfArrow, .dashedReverseBottomHalfArrow,
             .dashedTopStickHalfArrow, .dashedBottomStickHalfArrow,
             .dashedReverseTopStickHalfArrow:
            true
        case .solid, .solidOpen, .solidCross, .solidAsync,
             .solidBidirectional,
             .solidTopHalfArrow, .solidBottomHalfArrow,
             .solidReverseTopHalfArrow, .solidReverseBottomHalfArrow,
             .solidTopStickHalfArrow, .solidBottomStickHalfArrow,
             .solidReverseTopStickHalfArrow:
            false
        }
    }
}
