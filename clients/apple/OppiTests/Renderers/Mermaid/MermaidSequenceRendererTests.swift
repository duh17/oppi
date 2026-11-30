import CoreGraphics
import Testing
@testable import Oppi

/// Tests for the Mermaid sequence diagram renderer.
///
/// Validates layout sizing, participant positioning, message rendering,
/// and arrow style coverage. Drawing tests use a bitmap CGContext to
/// verify no crashes during actual Core Graphics calls.
@Suite("Mermaid Sequence Renderer")
struct MermaidSequenceRendererTests {
    let parser = MermaidParser()
    let renderer = MermaidRenderer()
    let config = RenderConfiguration.default(maxWidth: 600)

    // MARK: - Helpers

    /// Parse a sequence diagram and return its layout.
    private func layoutFor(_ source: String) -> MermaidFlowchartRenderer.FlowchartLayout {
        let diagram = parser.parse(source)
        return renderer.layout(diagram, configuration: config)
    }

    /// Create a bitmap context and draw the layout into it. Returns true if no crash.
    @discardableResult
    private func drawLayout(_ layout: MermaidFlowchartRenderer.FlowchartLayout) throws -> Bool {
        let size = renderer.boundingBox(layout)
        guard size.width > 0, size.height > 0 else { return false }
        let ctx = (try #require(CGContext(
            data: nil,
            width: max(1, Int(size.width)),
            height: max(1, Int(size.height)),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )))
        renderer.draw(layout, in: ctx, at: .zero)
        return true
    }

    // MARK: - Layout sizing

    @Test func nonZeroSizeForBasicDiagram() {
        let layout = layoutFor("sequenceDiagram\n    Alice->>Bob: Hello")
        let size = renderer.boundingBox(layout)
        #expect(size.width > 0)
        #expect(size.height > 0)
    }

    @Test func emptyDiagramDoesNotCrash() throws {
        let layout = layoutFor("sequenceDiagram")
        let size = renderer.boundingBox(layout)
        // Should produce some size (even if small) and not crash.
        #expect(size.width > 0)
        #expect(size.height > 0)
        try drawLayout(layout)
    }

    @Test func customDrawIsSet() {
        let layout = layoutFor("sequenceDiagram\n    Alice->>Bob: Hello")
        #expect(layout.customDraw != nil)
        #expect(layout.customSize != nil)
    }

    // MARK: - Participants

    @Test func multipleParticipantsProduceWiderLayout() {
        let twoParticipants = layoutFor("""
            sequenceDiagram
                Alice->>Bob: Hello
            """)
        let threeParticipants = layoutFor("""
            sequenceDiagram
                participant Alice
                participant Bob
                participant Carol
                Alice->>Bob: Hello
            """)

        let twoSize = renderer.boundingBox(twoParticipants)
        let threeSize = renderer.boundingBox(threeParticipants)
        // Document canvases stay on content width (capped around a chat
        // bubble). More columns stay readable because each head keeps its
        // intrinsic width and the minimum gap.
        #expect(twoSize.width > 0)
        #expect(threeSize.width > 0)
        #expect(twoSize.width <= 600 + 0.5)
        #expect(threeSize.width >= twoSize.width - 0.5)
    }

    @Test func moreMessagesProduceTallerLayout() {
        let oneMessage = layoutFor("""
            sequenceDiagram
                Alice->>Bob: Hello
            """)
        let threeMessages = layoutFor("""
            sequenceDiagram
                Alice->>Bob: Hello
                Bob->>Alice: Hi
                Alice->>Bob: How are you?
            """)

        let oneSize = renderer.boundingBox(oneMessage)
        let threeSize = renderer.boundingBox(threeMessages)
        #expect(threeSize.height > oneSize.height)
    }

    @Test func participantsWithActorFlag() throws {
        // Actors should still produce a valid layout.
        let layout = layoutFor("""
            sequenceDiagram
                actor Alice
                participant Bob
                Alice->>Bob: Hello
            """)
        let size = renderer.boundingBox(layout)
        #expect(size.width > 0)
        #expect(size.height > 0)
        try drawLayout(layout)
    }

    @Test func participantStereotypeMetadataRenders() throws {
        let layout = layoutFor("""
            sequenceDiagram
                participant API@{ "type": "boundary", "alias": "Public API" }
                participant Auth@{ "type": "control", "alias": "Auth Service" }
                participant User@{ "type": "entity", "alias": "User Entity" }
                participant DB@{ "type": "database", "alias": "User Database" }
                participant Cache@{ "type": "collections", "alias": "Cache Cluster" }
                participant Queue@{ "type": "queue", "alias": "Job Queue" }
                API->>Auth: Login
                Auth->>User: Load
                Auth->>DB: Query
                Auth->>Cache: Store
                Auth->>Queue: Enqueue
            """)
        let size = renderer.boundingBox(layout)
        #expect(size.width > 0)
        #expect(size.height > 0)
        #expect(try drawLayout(layout))
    }

    // MARK: - Messages between participants

    @Test func messagesBetweenParticipantsRender() throws {
        let layout = layoutFor("""
            sequenceDiagram
                Alice->>Bob: Request
                Bob-->>Alice: Response
            """)
        #expect(try drawLayout(layout))
    }

    @Test func messageToNonAdjacentParticipant() throws {
        let layout = layoutFor("""
            sequenceDiagram
                participant Alice
                participant Bob
                participant Carol
                Alice->>Carol: Skip Bob
            """)
        let size = renderer.boundingBox(layout)
        #expect(size.width > 0)
        #expect(size.height > 0)
        #expect(try drawLayout(layout))
    }

    // MARK: - Blocks and notes

    @Test func sequenceBlocksAndRectsRender() throws {
        let layout = layoutFor("""
            sequenceDiagram
                participant Alice
                participant Bob
                rect rgb(191, 223, 255)
                    Alice->>Bob: Hello
                    loop Every minute
                        Bob-->>Alice: Ping
                    end
                end
                alt ok
                    Alice->>Bob: Done
                else retry
                    Bob-->>Alice: Again
                end
        """)
        let size = renderer.boundingBox(layout)
        #expect(size.width > 0)
        #expect(size.height > 0)
        #expect(try drawLayout(layout))
    }

    @Test func sequenceBoxesRender() throws {
        let layout = layoutFor("""
            sequenceDiagram
                box Purple Alice and Bob
                    participant Alice
                    participant Bob
                end
                box transparent Carol
                    participant Carol
                end
                box hsl(10, 40%, 90%) Service
                    participant Service
                end
                Alice->>Bob: Hello
                Bob->>Carol: Forward
                Carol->>Service: Render color
        """)
        let size = renderer.boundingBox(layout)
        #expect(size.width > 0)
        #expect(size.height > 0)
        #expect(try drawLayout(layout))
    }

    @Test func sequenceNotesRenderAndAffectHeight() throws {
        let withoutNote = layoutFor("""
            sequenceDiagram
                Alice->>Bob: Hello
            """)
        let withNote = layoutFor("""
            sequenceDiagram
                Alice->>Bob: Hello
                Note right of Bob: A rendered note
                Note over Alice,Bob: A spanning note
                Note left of Alice: A left note
            """)
        let withoutSize = renderer.boundingBox(withoutNote)
        let withSize = renderer.boundingBox(withNote)
        #expect(withSize.height > withoutSize.height)
        #expect(try drawLayout(withNote))
    }

    // MARK: - Self-messages

    @Test func selfMessageRenders() throws {
        let layout = layoutFor("""
            sequenceDiagram
                Alice->>Alice: Think
            """)
        let size = renderer.boundingBox(layout)
        #expect(size.width > 0)
        #expect(size.height > 0)
        #expect(try drawLayout(layout))
    }

    @Test func selfMessageRendersWithNonZeroSize() {
        let withSelf = layoutFor("""
            sequenceDiagram
                Alice->>Alice: Self
            """)
        let selfSize = renderer.boundingBox(withSelf)
        #expect(selfSize.width > 0)
        #expect(selfSize.height > 0)
    }

    // MARK: - Arrow styles

    @Test func solidArrowRenders() throws {
        let layout = layoutFor("sequenceDiagram\n    Alice->>Bob: Solid arrow")
        #expect(try drawLayout(layout))
    }

    @Test func dashedArrowRenders() throws {
        let layout = layoutFor("sequenceDiagram\n    Alice-->>Bob: Dashed arrow")
        #expect(try drawLayout(layout))
    }

    @Test func solidOpenRenders() throws {
        let layout = layoutFor("sequenceDiagram\n    Alice->Bob: Solid open")
        #expect(try drawLayout(layout))
    }

    @Test func dashedOpenRenders() throws {
        let layout = layoutFor("sequenceDiagram\n    Alice-->Bob: Dashed open")
        #expect(try drawLayout(layout))
    }

    @Test func solidCrossRenders() throws {
        let layout = layoutFor("sequenceDiagram\n    Alice-xBob: Solid cross")
        #expect(try drawLayout(layout))
    }

    @Test func dashedCrossRenders() throws {
        let layout = layoutFor("sequenceDiagram\n    Alice--xBob: Dashed cross")
        #expect(try drawLayout(layout))
    }

    @Test func allArrowStylesInOneDiagram() throws {
        let layout = layoutFor("""
            sequenceDiagram
                Alice->>Bob: solid
                Bob-->>Alice: dashed
                Alice->Bob: solidOpen
                Bob-->Alice: dashedOpen
                Alice-xBob: solidCross
                Bob--xAlice: dashedCross
            """)
        let size = renderer.boundingBox(layout)
        #expect(size.width > 0)
        #expect(size.height > 0)
        #expect(try drawLayout(layout))
    }

    @Test func v11ArrowStylesRender() throws {
        let layout = layoutFor(#"""
            sequenceDiagram
                Alice<<->>Bob: bidirectional
                Alice<<-->>Bob: dashed bidirectional
                Alice-\|\Bob: top half
                Alice--\|/Bob: dashed bottom half
                Alice/\|-Bob: reverse top half
                Alice\\--Bob: dashed reverse bottom half
                Alice-\\Bob: top stick
                Alice--//Bob: dashed bottom stick
                Alice//--Bob: dashed reverse top stick
                Alice->>()Bob: central end
                Alice()->>Bob: central start
            """#)
        let size = renderer.boundingBox(layout)
        #expect(size.width > 0)
        #expect(size.height > 0)
        #expect(try drawLayout(layout))
    }

    @Test func autonumberStartAndIncrementRender() throws {
        let layout = layoutFor("""
            sequenceDiagram
                autonumber 10.5 0.25
                Alice->>Bob: One
                Bob-->>Alice: Two
            """)
        let size = renderer.boundingBox(layout)
        #expect(size.width > 0)
        #expect(size.height > 0)
        #expect(try drawLayout(layout))
    }

    // MARK: - Complex diagrams

    @Test func complexDiagramDoesNotCrash() throws {
        let layout = layoutFor("""
            sequenceDiagram
                participant Browser
                participant Server
                participant Database
                Browser->>Server: GET /api/data
                Server->>Database: SELECT * FROM items
                Database-->>Server: rows
                Server-->>Browser: 200 OK
                Browser->>Browser: Render UI
            """)
        let size = renderer.boundingBox(layout)
        #expect(size.width > 0)
        #expect(size.height > 0)
        #expect(try drawLayout(layout))
    }

    @Test func renderOutputIsGraphical() {
        let diagram = parser.parse("sequenceDiagram\n    Alice->>Bob: Hello")
        let output = renderer.render(diagram, configuration: config)
        guard case .graphical(let result) = output else {
            Issue.record("Expected graphical output for sequence diagram")
            return
        }
        #expect(result.boundingBox.width > 0)
        #expect(result.boundingBox.height > 0)
    }

    // MARK: - Layout facts (Phase 1 fidelity)

    @Test func noteAppearsBeforeFollowingMessage() {
        let source = """
            sequenceDiagram
                Alice->>Bob: Hello
                Note over Alice,Bob: in between
                Bob-->>Alice: Hi
            """
        guard case .sequence(let diagram) = parser.parse(source) else {
            Issue.record("Expected sequence")
            return
        }
        let facts = MermaidSequenceRenderer.layoutFacts(diagram, configuration: config)
        let note = facts.notes.first { $0.text == "in between" }
        let hello = facts.messages.first { $0.text == "Hello" }
        let hi = facts.messages.first { $0.text == "Hi" }
        #expect(note != nil)
        #expect(hello != nil)
        #expect(hi != nil)
        guard let note, let hello, let hi else { return }
        #expect(hello.y < note.y, "Note must sit after the preceding message")
        #expect(note.rect.maxY <= hi.y, "Note must sit before the following message")
    }

    @Test func siblingFramesAreDisjoint() {
        let source = """
            sequenceDiagram
                Alice->>Bob: start
                alt first
                    Alice->>Bob: one
                end
                alt second
                    Alice->>Bob: two
                end
            """
        guard case .sequence(let diagram) = parser.parse(source) else {
            Issue.record("Expected sequence")
            return
        }
        let facts = MermaidSequenceRenderer.layoutFacts(diagram, configuration: config)
        let first = facts.frames.first { $0.label == "first" }
        let second = facts.frames.first { $0.label == "second" }
        #expect(first != nil)
        #expect(second != nil)
        guard let first, let second else { return }
        #expect(!first.rect.intersects(second.rect), "Sibling frames must not share a rect")
        #expect(first.rect.maxY <= second.rect.minY + 0.5 || second.rect.maxY <= first.rect.minY + 0.5)
    }

    @Test func nestedFramesAreInset() {
        let source = """
            sequenceDiagram
                alt outer
                    Alice->>Bob: one
                    alt inner
                        Alice->>Bob: two
                    end
                end
            """
        guard case .sequence(let diagram) = parser.parse(source) else {
            Issue.record("Expected sequence")
            return
        }
        let facts = MermaidSequenceRenderer.layoutFacts(diagram, configuration: config)
        let outer = facts.frames.first { $0.label == "outer" }
        let inner = facts.frames.first { $0.label == "inner" }
        #expect(outer != nil)
        #expect(inner != nil)
        guard let outer, let inner else { return }
        #expect(inner.rect.minX > outer.rect.minX, "Nested frames must inset")
        #expect(inner.rect.maxX < outer.rect.maxX)
        #expect(outer.rect.contains(inner.rect.insetBy(dx: 0.5, dy: 0.5)))
    }

    @Test func dividerYIsInsideParentFrame() {
        let source = """
            sequenceDiagram
                alt is sick
                    Bob->>Alice: Not so good
                else is well
                    Bob->>Alice: Feeling fresh
                end
            """
        guard case .sequence(let diagram) = parser.parse(source) else {
            Issue.record("Expected sequence")
            return
        }
        let facts = MermaidSequenceRenderer.layoutFacts(diagram, configuration: config)
        let parent = facts.frames.first { $0.label == "is sick" }
        let divider = facts.dividers.first { $0.label == "is well" }
        #expect(parent != nil)
        #expect(divider != nil)
        guard let parent, let divider else { return }
        #expect(divider.y > parent.rect.minY)
        #expect(divider.y < parent.rect.maxY)
    }

    @Test func activationRectExistsAndHasExtent() {
        let source = """
            sequenceDiagram
                Alice->>+John: Hello John, how are you?
                John-->>-Alice: Great!
            """
        guard case .sequence(let diagram) = parser.parse(source) else {
            Issue.record("Expected sequence")
            return
        }
        let facts = MermaidSequenceRenderer.layoutFacts(diagram, configuration: config)
        let bar = facts.activations.first { $0.participantId == "John" }
        #expect(bar != nil, "Activation shorthand must produce a bar")
        guard let bar else { return }
        #expect(bar.rect.height > 1, "Activation rect must have extent")
        #expect(bar.rect.width > 0)
    }

    @Test func keywordActivationRectExistsAndHasExtent() {
        let source = """
            sequenceDiagram
                Alice->>John: Hello John, how are you?
                activate John
                John-->>Alice: Great!
                deactivate John
            """
        guard case .sequence(let diagram) = parser.parse(source) else {
            Issue.record("Expected sequence")
            return
        }
        let facts = MermaidSequenceRenderer.layoutFacts(diagram, configuration: config)
        let bar = facts.activations.first { $0.participantId == "John" }
        #expect(bar != nil, "activate/deactivate keywords must produce a bar")
        guard let bar else { return }
        #expect(bar.rect.height > 1)
    }

    @Test func inlineModeOmitsBottomParticipantCopies() {
        let source = "sequenceDiagram\n    Alice->>Bob: Hello"
        guard case .sequence(let diagram) = parser.parse(source) else {
            Issue.record("Expected sequence")
            return
        }
        let inline = RenderConfiguration(
            fontSize: config.fontSize,
            maxWidth: config.maxWidth,
            theme: config.theme,
            displayMode: .inline
        )
        let facts = MermaidSequenceRenderer.layoutFacts(diagram, configuration: inline)
        #expect(facts.bottomParticipantCopyCount == 0)
    }

    @Test func documentModeDrawsBottomParticipantCopies() {
        let source = "sequenceDiagram\n    Alice->>Bob: Hello"
        guard case .sequence(let diagram) = parser.parse(source) else {
            Issue.record("Expected sequence")
            return
        }
        let facts = MermaidSequenceRenderer.layoutFacts(diagram, configuration: config)
        #expect(facts.bottomParticipantCopyCount == 2)
    }

    @Test func createDestroyAffectLayoutFacts() {
        let source = """
            sequenceDiagram
                Alice->>Bob: Hello Bob
                create participant Carl
                Alice->>Carl: Hi Carl!
                destroy Carl
                Alice-xCarl: We are too many
            """
        guard case .sequence(let diagram) = parser.parse(source) else {
            Issue.record("Expected sequence")
            return
        }
        let facts = MermaidSequenceRenderer.layoutFacts(diagram, configuration: config)
        #expect(facts.createdParticipantIds.contains("Carl"))
        #expect(facts.destroyedParticipantIds.contains("Carl"))
        let createY = facts.createYByParticipant["Carl"]
        let destroyY = facts.destroyYByParticipant["Carl"]
        #expect(createY != nil)
        #expect(destroyY != nil)
        if let createY, let destroyY {
            #expect(createY < destroyY)
        }
    }

    @Test func destroyMarkerSitsOnDestroyingMessageArrow() {
        let source = """
            sequenceDiagram
                Alice->>Bob: Hello Bob
                create participant Carl
                Alice->>Carl: Hi Carl!
                destroy Carl
                Alice-xCarl: We are too many
            """
        guard case .sequence(let diagram) = parser.parse(source) else {
            Issue.record("Expected sequence")
            return
        }
        let facts = MermaidSequenceRenderer.layoutFacts(diagram, configuration: config)
        let destroyY = facts.destroyYByParticipant["Carl"]
        let destroying = facts.messages.first { $0.text == "We are too many" }
        #expect(destroyY != nil)
        #expect(destroying != nil)
        guard let destroyY, let destroying else { return }
        #expect(
            abs(destroyY - destroying.y) < 0.5,
            "Destroy X must sit on Alice-xCarl arrow Y, not above it. destroyY=\(destroyY) arrowY=\(destroying.y)"
        )
    }

    static let sequenceStressCase = """
        sequenceDiagram
            Alice->>+John: Hello John, how are you?
            Note over Alice,John: A typical interaction
            alt is sick
                John->>Alice: Not so good
                Note right of John: Needs rest
            else is well
                John-->>-Alice: Feeling fresh like a daisy
                Note left of Alice: All good
            end
        """

    @Test(arguments: [5, 6])
    func narrowParticipantHeadsStayDisjoint(count: Int) {
        let names = ["Alice", "Bob", "Carol", "Dave", "Erin", "Frank"]
        let declared = names.prefix(count).map { "    participant \($0)" }.joined(separator: "\n")
        let source = """
            sequenceDiagram
            \(declared)
                Alice->>Bob: Hello
            """
        guard case .sequence(let diagram) = parser.parse(source) else {
            Issue.record("Expected sequence")
            return
        }
        let narrow = RenderConfiguration(
            fontSize: config.fontSize,
            maxWidth: 360,
            theme: config.theme,
            displayMode: .inline
        )
        let facts = MermaidSequenceRenderer.layoutFacts(diagram, configuration: narrow)
        #expect(facts.participants.count == count)
        assertParticipantsReadable(facts, minGap: config.fontSize * 0.5)
    }

    @Test func sequenceUsesAvailableWidthWithoutShrinkingBoxes() {
        guard case .sequence(let diagram) = parser.parse(Self.sequenceStressCase) else {
            Issue.record("Expected sequence")
            return
        }
        let minGap = config.fontSize * 2.2
        let narrow = RenderConfiguration(
            fontSize: config.fontSize,
            maxWidth: 360,
            theme: config.theme,
            displayMode: .inline
        )
        let wide = RenderConfiguration(
            fontSize: config.fontSize,
            maxWidth: 800,
            theme: config.theme,
            displayMode: .document
        )
        let narrowFacts = MermaidSequenceRenderer.layoutFacts(diagram, configuration: narrow)
        let wideFacts = MermaidSequenceRenderer.layoutFacts(diagram, configuration: wide)

        #expect(narrowFacts.participants.count == 2)
        #expect(wideFacts.participants.count == 2)
        assertParticipantsReadable(narrowFacts, minGap: minGap)
        assertParticipantsReadable(wideFacts, minGap: minGap)

        for (narrowHead, wideHead) in zip(narrowFacts.participants, wideFacts.participants) {
            #expect(
                abs(narrowHead.rect.width - wideHead.rect.width) < 0.5,
                "\(narrowHead.id) box width changed from \(narrowHead.rect.width) to \(wideHead.rect.width)"
            )
        }

        let narrowGap = narrowFacts.participants[1].rect.minX - narrowFacts.participants[0].rect.maxX
        let wideGap = wideFacts.participants[1].rect.minX - wideFacts.participants[0].rect.maxX
        #expect(
            wideFacts.size.width < 500,
            "Document 800pt must keep content width, not stretch to the canvas, got \(wideFacts.size.width)"
        )
        #expect(
            abs(wideFacts.size.width - narrowFacts.size.width) < 8,
            "360 vs 800 sequence widths should match, narrow=\(narrowFacts.size.width) wide=\(wideFacts.size.width)"
        )
        #expect(
            abs(wideGap - narrowGap) < 8,
            "Document layout must not stretch participant span past the chat bubble, narrowGap=\(narrowGap) wideGap=\(wideGap)"
        )
    }

    @Test func wideSequenceTightensToFitMaxWidthWithLabelsBetweenLifelines() {
        let source = """
            sequenceDiagram
                autonumber
                participant Client
                participant Server
                participant DB
                participant LLM
                Client->>Server: sendPrompt(text)
                Server->>DB: createSession()
                DB-->>Server: session
                Server->>LLM: messages
                LLM-->>Server: delta
                Server->>DB: saveTranscript()
                Server-->>Client: done
            """
        guard case .sequence(let diagram) = parser.parse(source) else {
            Issue.record("Expected sequence")
            return
        }
        func facts(maxWidth: CGFloat) -> SequenceLayoutFacts {
            MermaidSequenceRenderer.layoutFacts(diagram, configuration: RenderConfiguration(
                fontSize: config.fontSize, maxWidth: maxWidth, theme: config.theme, displayMode: .document
            ))
        }
        let natural = facts(maxWidth: 2000)
        let fitted = facts(maxWidth: 360)
        #expect(natural.size.width > 360, "Fixture must need fitting, natural width \(natural.size.width)")
        #expect(fitted.size.width <= 360.5, "Fitted width \(fitted.size.width)")
        assertParticipantsReadable(fitted, minGap: config.fontSize * 0.5)

        let centers = Dictionary(uniqueKeysWithValues: fitted.participants.map { ($0.id, $0.centerX) })
        #expect(fitted.messages.count == diagram.messages.count)
        for (message, placed) in zip(diagram.messages, fitted.messages) {
            guard let from = centers[message.from], let to = centers[message.to] else { continue }
            #expect(
                placed.rect.width <= abs(to - from),
                "\(message.text) label \(placed.rect.width) wider than its span \(abs(to - from))"
            )
        }
    }

    /// Fitting must not change a diagram that already fits: these fixtures
    /// get the same layout at both widths, one that spreads to the phone
    /// width and one wider than the phone that never spreads. This is not a
    /// claim for every width: self-message and note wrap widths still scale
    /// with maxWidth, so longer labels can lay out differently. The labels
    /// here are short enough that those wrap widths never bind.
    @Test(arguments: [
        (source: """
            sequenceDiagram
                participant A as Alice
                participant B as Bob
                participant C as Carol
                A->>B: Hi
                Note right of B: ok
                B->>B: think
                B->>C: ask
                Note over A,B: sync
                C-->>A: done
            """, narrow: 360, wide: 900),
        (source: """
            sequenceDiagram
                participant Client
                participant Gateway
                participant Service
                participant Database
                Client->>Gateway: request
                Note over Client,Gateway: signed
                Gateway->>Service: forward
                Service->>Service: validate
                Service->>Database: write row
                Note right of Database: stored
                Database-->>Client: done
            """, narrow: 600, wide: 1200),
    ] as [(source: String, narrow: CGFloat, wide: CGFloat)])
    func sequenceThatFitsIsUnchangedByMaxWidth(fixture: (source: String, narrow: CGFloat, wide: CGFloat)) {
        guard case .sequence(let diagram) = parser.parse(fixture.source) else {
            Issue.record("Expected sequence")
            return
        }
        func facts(maxWidth: CGFloat) -> SequenceLayoutFacts {
            MermaidSequenceRenderer.layoutFacts(diagram, configuration: RenderConfiguration(
                fontSize: config.fontSize, maxWidth: maxWidth, theme: config.theme, displayMode: .document
            ))
        }
        let narrow = facts(maxWidth: fixture.narrow)
        #expect(narrow.size.width <= fixture.narrow + 0.5, "Fixture must fit at \(fixture.narrow)")
        if fixture.narrow > 360 {
            #expect(narrow.size.width > 360, "Fixture must be wider than the phone, got \(narrow.size.width)")
        }
        #expect(narrow == facts(maxWidth: fixture.wide))
    }

    @Test func fittedBoxGroupsKeepRoomFromCanvasEdges() throws {
        guard case .sequence(let diagram) = parser.parse("""
            sequenceDiagram
                box Purple Alice & John
                participant A
                participant J
                end
                box Another Group
                participant B
                participant C
                end
                A->>J: Hello John, how are you?
                J->>A: Great!
                A->>B: Hello Bob, how is Charley?
                B->>C: Hello Charley, how are you?
            """) else {
            Issue.record("Expected sequence")
            return
        }
        func facts(maxWidth: CGFloat) -> SequenceLayoutFacts {
            MermaidSequenceRenderer.layoutFacts(diagram, configuration: RenderConfiguration(
                fontSize: config.fontSize, maxWidth: maxWidth, theme: config.theme, displayMode: .document
            ))
        }
        #expect(facts(maxWidth: 2000).size.width > 360, "Fixture must need fitting")
        let fitted = facts(maxWidth: 360)
        #expect(fitted.size.width <= 360.5)
        // A group draws its border 0.9 em outside its participant heads.
        let groupPad = config.fontSize * 0.9
        let leftBorder = try #require(fitted.participants.first).rect.minX - groupPad
        let rightBorder = try #require(fitted.participants.last).rect.maxX + groupPad
        #expect(leftBorder >= config.fontSize * 0.5 - 0.5, "left group border \(leftBorder)pt from the edge")
        #expect(
            fitted.size.width - rightBorder >= config.fontSize * 0.5 - 0.5,
            "right group border \(fitted.size.width - rightBorder)pt from the edge"
        )
    }

    @Test func tooNarrowViewportKeepsHeadsApartInsteadOfOverlapping() {
        let source = """
            sequenceDiagram
                participant Alice
                participant Bob
                participant Carol
                participant Dave
                participant Erin
                participant Frank
                Alice->>Frank: Hello
            """
        guard case .sequence(let diagram) = parser.parse(source) else {
            Issue.record("Expected sequence")
            return
        }
        let narrow = RenderConfiguration(
            fontSize: config.fontSize,
            maxWidth: 200,
            theme: config.theme,
            displayMode: .inline
        )
        let facts = MermaidSequenceRenderer.layoutFacts(diagram, configuration: narrow)
        assertParticipantsReadable(facts, minGap: config.fontSize * 0.5)
        #expect(
            facts.size.width > 200 + 0.5,
            "Too-narrow viewport must keep a wider natural canvas, got \(facts.size.width)"
        )
    }

    @Test func keywordActivationAnchorsToAssociatedMessageRow() {
        let shorthand = """
            sequenceDiagram
                Alice->>+John: Hello John, how are you?
                John-->>-Alice: Great!
            """
        let keywords = """
            sequenceDiagram
                Alice->>John: Hello John, how are you?
                activate John
                John-->>Alice: Great!
                deactivate John
            """
        guard case .sequence(let shorthandDiagram) = parser.parse(shorthand),
              case .sequence(let keywordDiagram) = parser.parse(keywords)
        else {
            Issue.record("Expected sequence")
            return
        }
        let shorthandFacts = MermaidSequenceRenderer.layoutFacts(shorthandDiagram, configuration: config)
        let keywordFacts = MermaidSequenceRenderer.layoutFacts(keywordDiagram, configuration: config)
        let shorthandBar = shorthandFacts.activations.first { $0.participantId == "John" }
        let keywordBar = keywordFacts.activations.first { $0.participantId == "John" }
        let hello = keywordFacts.messages.first { $0.text == "Hello John, how are you?" }
        let great = keywordFacts.messages.first { $0.text == "Great!" }
        #expect(shorthandBar != nil)
        #expect(keywordBar != nil)
        #expect(hello != nil)
        #expect(great != nil)
        guard let shorthandBar, let keywordBar, let hello, let great else { return }
        #expect(
            abs(keywordBar.rect.minY - hello.y) < 0.5,
            "activate must start on the associated message arrow, not after message spacing"
        )
        #expect(
            abs(keywordBar.rect.maxY - great.y) < 0.5,
            "deactivate must end on the associated message arrow"
        )
        #expect(abs(keywordBar.rect.minY - shorthandBar.rect.minY) < 0.5)
        #expect(abs(keywordBar.rect.maxY - shorthandBar.rect.maxY) < 0.5)
    }

    @Test func destroyedParticipantsOmittedFromDocumentBottomCopies() {
        let source = """
            sequenceDiagram
                Alice->>Bob: Hello Bob
                create participant Carl
                Alice->>Carl: Hi Carl!
                destroy Carl
                Alice-xCarl: We are too many
            """
        guard case .sequence(let diagram) = parser.parse(source) else {
            Issue.record("Expected sequence")
            return
        }
        let facts = MermaidSequenceRenderer.layoutFacts(diagram, configuration: config)
        #expect(facts.destroyedParticipantIds.contains("Carl"))
        #expect(
            facts.bottomParticipantCopyCount == 2,
            "Destroyed Carl must not reappear in document-mode bottom copies"
        )
    }

    @Test func destroyClipsActivationBarAtKillingArrow() {
        let source = """
            sequenceDiagram
                Alice->>+Carl: Hi Carl!
                destroy Carl
                Alice-xCarl: We are too many
                Alice->>Bob: still here
            """
        guard case .sequence(let diagram) = parser.parse(source) else {
            Issue.record("Expected sequence")
            return
        }
        let facts = MermaidSequenceRenderer.layoutFacts(diagram, configuration: config)
        let bar = facts.activations.first { $0.participantId == "Carl" }
        let start = facts.messages.first { $0.text == "Hi Carl!" }
        let killing = facts.messages.first { $0.text == "We are too many" }
        let later = facts.messages.first { $0.text == "still here" }
        let destroyY = facts.destroyYByParticipant["Carl"]
        #expect(bar != nil, "Activation on Carl must produce a bar")
        #expect(start != nil)
        #expect(killing != nil)
        #expect(later != nil)
        #expect(destroyY != nil)
        guard let bar, let start, let killing, let later, let destroyY else { return }
        #expect(
            abs(bar.rect.minY - start.y) < 0.5,
            "Bar must start on Hi Carl!, not after message spacing"
        )
        #expect(
            abs(destroyY - killing.y) < 0.5,
            "Destroy X must sit on the killing arrow"
        )
        #expect(
            abs(bar.rect.maxY - destroyY) < 0.5,
            "Destroy must clip Carl's bar at the killing-arrow Y, not contentEndY. maxY=\(bar.rect.maxY) destroyY=\(destroyY)"
        )
        #expect(
            bar.rect.maxY < later.y - 0.5,
            "Bar must not continue past the truncated lifeline onto later messages"
        )
    }

    @Test func unmatchedActivationClosesAtLastArrow() {
        let shorthand = """
            sequenceDiagram
                Alice->>+Bob: Hello
                Bob->>Alice: Hi
            """
        let keywords = """
            sequenceDiagram
                Alice->>Bob: Hello
                activate Bob
                Bob->>Alice: Hi
            """
        guard case .sequence(let shorthandDiagram) = parser.parse(shorthand),
              case .sequence(let keywordDiagram) = parser.parse(keywords)
        else {
            Issue.record("Expected sequence")
            return
        }
        let shorthandFacts = MermaidSequenceRenderer.layoutFacts(shorthandDiagram, configuration: config)
        let keywordFacts = MermaidSequenceRenderer.layoutFacts(keywordDiagram, configuration: config)
        let shorthandBar = shorthandFacts.activations.first { $0.participantId == "Bob" }
        let keywordBar = keywordFacts.activations.first { $0.participantId == "Bob" }
        let last = shorthandFacts.messages.first { $0.text == "Hi" }
        #expect(shorthandBar != nil, "Unmatched +/- must still produce a bar")
        #expect(keywordBar != nil, "Unmatched activate must still produce a bar")
        #expect(last != nil)
        guard let shorthandBar, let keywordBar, let last else { return }
        #expect(
            abs(shorthandBar.rect.maxY - last.y) < 0.5,
            "Unmatched +/- must close at the last arrow, not after post-message spacing. maxY=\(shorthandBar.rect.maxY) lastY=\(last.y)"
        )
        #expect(
            abs(keywordBar.rect.maxY - last.y) < 0.5,
            "Unmatched activate must close at the last arrow, not after post-message spacing"
        )
    }

    @Test func renderDrawDoesNotCrash() throws {
        let diagram = parser.parse("""
            sequenceDiagram
                participant A
                participant B
                A->>B: msg1
                B-->>A: msg2
                A->>A: self
            """)
        let output = renderer.render(diagram, configuration: config)
        guard case .graphical(let result) = output else {
            Issue.record("Expected graphical output")
            return
        }
        let ctx = (try #require(CGContext(
            data: nil,
            width: max(1, Int(result.boundingBox.width)),
            height: max(1, Int(result.boundingBox.height)),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )))
        result.draw(ctx, .zero)
    }

    private func assertParticipantsReadable(_ facts: SequenceLayoutFacts, minGap: CGFloat) {
        for (index, participant) in facts.participants.enumerated() {
            #expect(
                abs(participant.centerX - participant.rect.midX) < 0.5,
                "Lifeline must stay centered under \(participant.id)"
            )
            #expect(participant.rect.minX >= -0.5, "\(participant.id) clips the left edge")
            #expect(
                participant.rect.maxX <= facts.size.width + 0.5,
                "\(participant.id) clips customSize (maxX=\(participant.rect.maxX) width=\(facts.size.width))"
            )
            if index > 0 {
                let previous = facts.participants[index - 1]
                let gap = participant.rect.minX - previous.rect.maxX
                #expect(
                    gap >= minGap - 0.5,
                    "Gap below minimum: \(previous.id) to \(participant.id) gap=\(gap) min=\(minGap)"
                )
            }
        }
    }

    // MARK: - Labels never overlap

    /// The diagram from the report that started this: a wrapped self-message
    /// label (S->>S) was laid out in a narrow column without reserving its
    /// height, so the next message's label was drawn over it.
    static let renderFlow = """
        sequenceDiagram
            participant A as Agent
            participant S as Oppi server
            participant P as Your iPhone / iPad / Mac app
            A->>S: oppi render note.md --width phone
            S->>S: pick a connected app (foreground iPhone/iPad first, else the Mac app)
            S->>P: "render this" over the connection the app already has open
            P->>P: draw it off screen with the real Share → Image code,<br/>reading data sources like a normal open
            P->>S: PNG page(s) + one line per block
            S->>A: picture saved to a file + the report
            A->>A: looks at the picture, fixes, renders again
        """

    static let overlapCases: [String] = [
        renderFlow,
        // Long labels: long names, an unbreakable word, a message across
        // every lifeline, and labels on both sides of one gap.
        """
        sequenceDiagram
            participant C as Mobile client running the latest TestFlight build
            participant G as API gateway
            participant D as Primary database cluster
            C->>D: https://api.example.com/v1/sessions/0123456789abcdef/messages?include=attachments
            C->>G: a request whose description is long enough to wrap onto several lines at any width
            G-->>C: a reply that is just as long and wordy as the request that came before it
            G->>D: write
            D-->>C: done, with a summary of everything that changed in this session
        """,
        // Self-messages back to back on every participant, with activations.
        """
        sequenceDiagram
            participant A
            participant B
            participant C
            A->>+B: start the work
            B->>B: think about it for a while before answering
            B->>B: think some more, and longer this time, before answering anything at all
            B->>C: ask
            C->>C: look it up in the local cache first
            C->>C: then on disk
            C-->>B: answer
            B-->>-A: done
            A->>A: write it all down for later
        """,
        // Notes beside, over, and across participants, at the outer edges too.
        """
        sequenceDiagram
            participant Alice
            participant Bob
            participant Carol
            Note left of Alice: the very first participant has a note on its left side
            Alice->>Bob: Hello
            Note right of Carol: and the last one has a note on its right side that is long
            Note over Alice,Carol: a note across all three participants with enough text to wrap
            Note over Bob: one over Bob alone
            Bob->>Carol: Hi
            Note right of Bob: between Bob and Carol, and long enough to push them apart
            Carol-->>Alice: bye
        """,
        // Frames: nested loop, alt with else, opt, par with and, critical,
        // break, a rect, and long conditions.
        """
        sequenceDiagram
            autonumber
            participant U as User
            participant S as Server
            participant W as Worker
            loop Every 30 seconds until the worker answers or the job times out
                U->>S: poll
                alt the worker accepted the job and is running it right now
                    S->>W: status?
                    W-->>S: running
                    S->>S: record the progress in the job table
                else the worker is gone
                    S->>S: mark the job lost
                    Note right of W: restarts on its own
                end
            end
            opt the user asked for a receipt
                S-->>U: receipt
            end
            par notify the user
                S-->>U: push
            and notify the worker
                S-->>W: ack
            end
            critical write the result
                W->>S: result
            option the write fails
                S->>S: retry later with backoff
            end
            break when the user cancels
                U->>S: cancel
            end
            rect rgb(200, 150, 255)
                S-->>U: final answer
            end
        """,
        // `box` groups with titles, actors, create and destroy.
        """
        sequenceDiagram
            box Purple Client side of the system
            actor U as A user with a long name
            participant App
            end
            box Server side
            participant API
            participant DB
            end
            U->>App: open
            App->>API: fetch everything this user may see
            create participant Cache
            API->>Cache: warm the cache with the first page
            API->>DB: query
            destroy Cache
            API-xCache: drop the cache
            DB-->>API: rows
            API-->>App: page
            App-->>U: show
        """,
    ]

    /// Labels, names, notes, and titles never overlap each other, no arrow
    /// or self-message loop runs through one, and all of it lies on the
    /// canvas, at a phone's width, an iPad's, and with room to spare.
    @Test(arguments: Self.overlapCases, [300, 360, 744, 2_000] as [CGFloat])
    func textNeverOverlapsAndStaysOnTheCanvas(source: String, maxWidth: CGFloat) throws {
        guard case .sequence(let diagram) = parser.parse(source) else {
            Issue.record("Expected sequence")
            return
        }
        let facts = MermaidSequenceRenderer.layoutFacts(diagram, configuration: RenderConfiguration(
            fontSize: config.fontSize, maxWidth: maxWidth, theme: config.theme, displayMode: .document
        ))
        let canvas = CGRect(origin: .zero, size: facts.size)
        let texts = facts.texts
        #expect(texts.count(where: { $0.kind == .message }) == facts.messages.count(where: { $0.rect.width > 0 }))
        for (index, text) in texts.enumerated() {
            #expect(canvas.contains(text.rect), "\(text.kind) \"\(text.text)\" \(text.rect) leaves the \(facts.size) canvas")
            for other in texts[(index + 1)...] {
                #expect(
                    !text.rect.insetBy(dx: 0.5, dy: 0.5).intersects(other.rect.insetBy(dx: 0.5, dy: 0.5)),
                    "\(text.kind) \"\(text.text)\" \(text.rect) overlaps \(other.kind) \"\(other.text)\" \(other.rect)"
                )
            }
        }
        for message in facts.messages {
            #expect(canvas.contains(message.arrowRect), "arrow of \"\(message.text)\" leaves the canvas")
            for text in texts {
                #expect(
                    !message.arrowRect.insetBy(dx: 0.5, dy: 0.5).intersects(text.rect.insetBy(dx: 0.5, dy: 0.5)),
                    "arrow of \"\(message.text)\" \(message.arrowRect) runs through \(text.kind) \"\(text.text)\" \(text.rect)"
                )
            }
        }
    }

    /// Each event takes the height its label needs: a self-message's label
    /// and loop end above the next message's label, however many lines it
    /// wraps to.
    @Test func selfMessageReservesItsLabelAndLoopBeforeTheNextMessage() throws {
        guard case .sequence(let diagram) = parser.parse(Self.renderFlow) else {
            Issue.record("Expected sequence")
            return
        }
        let facts = MermaidSequenceRenderer.layoutFacts(diagram, configuration: RenderConfiguration(
            fontSize: config.fontSize, maxWidth: 360, theme: config.theme, displayMode: .document
        ))
        let messages = facts.messages
        let selfIndex = try #require(messages.firstIndex { $0.text.hasPrefix("pick a connected app") })
        let selfMessage = messages[selfIndex]
        let next = messages[selfIndex + 1]
        #expect(selfMessage.rect.height > config.fontSize * 2, "the self label wraps onto several lines")
        #expect(selfMessage.rect.maxY < selfMessage.y, "the self label sits above its loop")
        #expect(selfMessage.arrowRect.maxY < next.rect.minY, "the loop ends above the next label")
    }

    /// A phone-width layout wraps labels to a readable measure (7 em), never
    /// into a narrow column of one- and two-word lines; what still does not
    /// fit scrolls.
    @Test func narrowScreensKeepAReadableLineLength() throws {
        guard case .sequence(let diagram) = parser.parse(Self.renderFlow) else {
            Issue.record("Expected sequence")
            return
        }
        let facts = MermaidSequenceRenderer.layoutFacts(diagram, configuration: RenderConfiguration(
            fontSize: config.fontSize, maxWidth: 240, theme: config.theme, displayMode: .document
        ))
        for message in facts.messages where message.rect.height > config.fontSize * 1.5 {
            #expect(
                message.rect.width >= config.fontSize * 4.5,
                "\"\(message.text)\" wraps into a \(message.rect.width)pt column"
            )
        }
    }
}
