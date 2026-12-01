import CoreGraphics
import CoreText
import Testing
@testable import Oppi

/// Tests for the Mermaid flowchart renderer.
///
/// Validates layout integration with Sugiyama and drawing correctness.
@Suite("Mermaid Renderer")
struct MermaidRendererTests {
    let parser = MermaidParser()
    let renderer = MermaidRenderer()
    let config = RenderConfiguration.default(maxWidth: 600)

    /// Real session diagram: both titles start with "Server". Mermaid treats a
    /// bare multi-word header as a title, so these are two clusters, and
    /// layout used to trap on a duplicate cluster id.
    @Test func subgraphTitlesSharingFirstWordStayDistinctClusters() {
        let diagram = parser.parse("""
            graph TD
              subgraph Server session metadata
                S1[SessionStore]
              end
              subgraph Server trace readers
                T1[trace.ts]
              end
              S1 --> T1
            """)
        guard case .flowchart(let flow) = diagram else {
            Issue.record("Expected flowchart")
            return
        }
        #expect(flow.subgraphs.map(\.title) == ["Server session metadata", "Server trace readers"])
        #expect(Set(flow.subgraphs.map(\.id)).count == 2)

        let layout = renderer.layout(diagram, configuration: config)
        let frames = flow.subgraphs.compactMap { layout.subgraphFrames[$0.id] }
        #expect(frames.count == 2)
        if frames.count == 2 {
            #expect(!frames[0].intersects(frames[1]))
        }
    }

    /// A renamed duplicate must not land on an id another cluster already
    /// owns, or that cluster's nodes lose their positions.
    @Test func repeatedSubgraphIdsKeepEveryClusterAndNode() {
        let diagram = parser.parse("""
            flowchart TD
              subgraph foo__3
                A[A]
              end
              subgraph foo
                B[B]
              end
              subgraph foo
                C[C]
              end
            """)
        guard case .flowchart(let flow) = diagram else {
            Issue.record("Expected flowchart")
            return
        }
        #expect(Set(flow.subgraphs.map(\.id)).count == 3)
        let layout = renderer.layout(diagram, configuration: config)
        #expect(Set(layout.graphResult.nodePositions.keys) == ["A", "B", "C"])
    }

    /// An authored retry loop reads top-down from its real entry: the step
    /// declared first starts the flow, and the fix branch sits below the
    /// decision that leads to it instead of looking like a second entry.
    @Test func authoredLoopKeepsSourceEntryOnTop() throws {
        let layout = renderer.layout(parser.parse("""
            flowchart TD
              Start([Start]) --> Plan[Plan]
              Plan --> Impl[Implement]
              Impl --> Test{Tests pass?}
              Test -->|No| Fix[Fix]
              Fix --> Impl
              Test -->|Yes| Done([Done])
            """), configuration: config)
        let rects = layout.graphResult.nodePositions
        let start = (try #require(rects["Start"]))
        #expect(rects.values.allSatisfy { $0.minY >= start.minY })
        #expect((try #require(rects["Fix"])).minY > (try #require(rects["Test"])).minY)
        #expect((try #require(rects["Impl"])).minY > (try #require(rects["Plan"])).minY)
    }

    // MARK: - Layout integration

    @Test func twoNodeGraph() throws {
        let diagram = parser.parse("flowchart TD\n    A --> B")
        let layout = renderer.layout(diagram, configuration: config)
        #expect(!layout.isPlaceholder)
        #expect(layout.graphResult.nodePositions.count == 2)

        let a = (try #require(layout.graphResult.nodePositions["A"]))
        let b = (try #require(layout.graphResult.nodePositions["B"]))
        #expect(a.midY < b.midY) // A above B
        #expect(!a.intersects(b)) // No overlap
    }

    @Test func threeNodeChainLayering() throws {
        let diagram = parser.parse("flowchart TD\n    A --> B\n    B --> C")
        let layout = renderer.layout(diagram, configuration: config)
        let positions = layout.graphResult.nodePositions
        #expect(positions.count == 3)

        let a = (try #require(positions["A"]))
        let b = (try #require(positions["B"]))
        let c = (try #require(positions["C"]))
        #expect(a.midY < b.midY)
        #expect(b.midY < c.midY)
    }

    @Test func diamondPatternLayers() throws {
        let source = """
            flowchart TD
                A --> B
                A --> C
                B --> D
                C --> D
            """
        let diagram = parser.parse(source)
        let layout = renderer.layout(diagram, configuration: config)
        let positions = layout.graphResult.nodePositions
        #expect(positions.count == 4)

        let a = (try #require(positions["A"]))
        let b = (try #require(positions["B"]))
        let c = (try #require(positions["C"]))
        let d = (try #require(positions["D"]))

        #expect(a.midY < b.midY)
        #expect(abs(b.midY - c.midY) < 1) // Same layer
        #expect(b.midY < d.midY)
    }

    @Test func leftToRightDirection() throws {
        let diagram = parser.parse("flowchart LR\n    A --> B")
        let layout = renderer.layout(diagram, configuration: config)
        let positions = layout.graphResult.nodePositions

        let a = (try #require(positions["A"]))
        let b = (try #require(positions["B"]))
        #expect(a.midX < b.midX) // A left of B
    }

    @Test func edgePathsPresent() {
        let diagram = parser.parse("flowchart TD\n    A --> B")
        let layout = renderer.layout(diagram, configuration: config)
        #expect(layout.graphResult.edgePaths.count == 1)
        #expect(layout.graphResult.edgePaths[0].from == "A")
        #expect(layout.graphResult.edgePaths[0].to == "B")
        #expect(layout.graphResult.edgePaths[0].points.count >= 2)
    }

    @Test func cycleDoesNotCrash() {
        let diagram = parser.parse("flowchart TD\n    A --> B\n    B --> A")
        let layout = renderer.layout(diagram, configuration: config)
        #expect(layout.graphResult.nodePositions.count == 2)
    }

    @Test func emptyFlowchart() {
        let diagram = parser.parse("flowchart TD")
        let layout = renderer.layout(diagram, configuration: config)
        #expect(layout.graphResult.totalSize == .zero)
    }

    @Test func singleNode() throws {
        let diagram = parser.parse("flowchart TD\n    A[Hello]")
        let layout = renderer.layout(diagram, configuration: config)
        #expect(layout.graphResult.nodePositions.count == 1)
        let a = (try #require(layout.graphResult.nodePositions["A"]))
        #expect(a.width > 0)
        #expect(a.height > 0)
    }

    @Test func markdownNodeBoxUsesFormattedWidth() {
        let markdown = parser.parse("""
        flowchart TD
          M["`**bold** and _italic_`"]
        """)
        let formatted = parser.parse("""
        flowchart TD
          M[bold and italic]
        """)
        let rawMarkers = parser.parse("""
        flowchart TD
          M["**bold** and _italic_"]
        """)
        let markdownWidth = renderer.layout(markdown, configuration: config).graphResult.nodePositions["M"]?.width ?? 0
        let formattedWidth = renderer.layout(formatted, configuration: config).graphResult.nodePositions["M"]?.width ?? 0
        let rawWidth = renderer.layout(rawMarkers, configuration: config).graphResult.nodePositions["M"]?.width ?? 0
        #expect(
            abs(markdownWidth - formattedWidth) < abs(markdownWidth - rawWidth),
            "Markdown box \(markdownWidth) should be closer to formatted \(formattedWidth) than raw markers \(rawWidth)"
        )
    }

    @Test func subgraphBoundingBoxIncludesContainerMargins() {
        let diagram = parser.parse("""
            flowchart TD
                subgraph group [Group]
                    A[Alpha] --> B[Beta]
                end
            """)
        let layout = renderer.layout(diagram, configuration: config)
        let box = renderer.boundingBox(layout)
        let frame = layout.subgraphFrames["group"]

        #expect(frame != nil)
        #expect(box.width > (frame?.width ?? 0))
        #expect(box.height > (frame?.height ?? 0))
    }

    @Test func nestedSubgraphsStayDisjointAndRouteUsingChildDirection() throws {
        let diagram = parser.parse("""
            flowchart TB
                subgraph outer [Outer]
                    subgraph left [Left]
                        direction LR
                        A[Alpha] --> B[Beta]
                    end
                    subgraph right [Right]
                        C[Gamma] --> D[Delta]
                    end
                end
            """)
        let layout = renderer.layout(diagram, configuration: config)
        let positions = layout.graphResult.nodePositions

        #expect(layout.subgraphFrames["left"] != nil)
        #expect(layout.subgraphFrames["right"] != nil)
        #expect(layout.subgraphFrames["left"]?.intersects((try #require(layout.subgraphFrames["right"]))) == false)
        #expect((try #require(positions["A"])).midX < (try #require(positions["B"])).midX)

        let path = layout.graphResult.edgePaths.first { $0.from == "A" && $0.to == "B" }
        #expect(path?.points.first?.x == positions["A"]?.maxX)
        #expect(path?.points.last?.x == positions["B"]?.minX)
        #expect(path?.points.first?.y == positions["A"]?.midY)
        #expect(path?.points.last?.y == positions["B"]?.midY)
    }

    @Test func nestedChildDirectionIsIgnoredWhenMemberLinksOutside() throws {
        let diagram = parser.parse("""
            flowchart TB
                outside[Outside] --> A
                subgraph outer [Outer]
                    subgraph child [Child]
                        direction LR
                        A[Alpha] --> B[Beta]
                    end
                end
            """)
        let layout = renderer.layout(diagram, configuration: config)
        let positions = layout.graphResult.nodePositions

        #expect((try #require(positions["A"])).midY < (try #require(positions["B"])).midY)
        let path = layout.graphResult.edgePaths.first { $0.from == "A" && $0.to == "B" }
        #expect(path?.points.first?.x == positions["A"]?.midX)
        #expect(path?.points.last?.x == positions["B"]?.midX)
        #expect(path?.points.first?.y == positions["A"]?.maxY)
        #expect(path?.points.last?.y == positions["B"]?.minY)
    }

    @Test func architectureGraphKeepsTopLevelSubgraphsDisjoint() {
        let diagram = parser.parse("""
            graph TD
              Client[Apple clients]
              Terminal[Terminal Pi extension]
              CLI[Local oppi CLI]

              subgraph Entry[Server entry]
                Root[server.ts<br/>composition root]
              end

              subgraph Boundaries[Boundary adapters]
                LocalHTTP[HTTP over Unix socket<br/>owner-only local control plane]
                REST[Network REST routes<br/>routes/*]
                AppEvents[Global app event stream<br/>app-event-stream.ts]
                Live[Focused session and audio streams<br/>stream.ts + ws-message-handler.ts]
                MirrorWS[Mirror bridge WS<br/>/mirror/v1/bridge]
              end

              subgraph Services[Application services]
                Lifecycle[SessionLifecycleService]
                Lists[SessionListService]
                Trace[SessionTraceService]
                PiModel[PiModelAuthService]
                AgentLaunch[AgentLaunchService]
                ScheduleRunner[AgentScheduleRunner]
              end

              subgraph Runtime[Session runtime]
                Router[SessionRuntimes<br/>runtime-router.ts]
                Sessions[SessionManager<br/>sessions.ts]
                Mirror[PiTuiMirrorRuntime<br/>pi-tui-mirror-runtime.ts]
                Flow[session-* coordinators]
                Project[Shared Pi session projection<br/>session-events.ts + session-agent-events.ts<br/>+ session-protocol.ts]
                Pi[Pi SDK bridge<br/>sdk-backend.ts]
              end

              subgraph ReadModel[Read models and catalogs]
                Sqlite[session-sqlite-store.ts]
                LocalCatalog[local-sessions.ts]
              end

              subgraph Infrastructure[Shared infrastructure]
                ExtensionRelay[Extension UI relay<br/>sdk-ui-bridge.ts]
                Ops[Search, metrics,<br/>push, live activity]
              end

              Client --> Root
              Terminal --> Root
              CLI --> LocalHTTP
              LocalHTTP --> Root
              Root --> REST
              Root --> AppEvents
              Root --> Live
              Root --> MirrorWS
              REST --> Lifecycle
              REST --> Lists
              REST --> Trace
              REST --> AppEvents
              REST --> AgentLaunch
              ScheduleRunner --> AgentLaunch
              Live --> Lifecycle
              Lifecycle --> Router
              Lifecycle --> Sessions
              Lists --> Sqlite
              Lists --> LocalCatalog
              Trace --> Sqlite
              Trace --> LocalCatalog
              Project --> PiModel
              Live --> Router
              MirrorWS --> Mirror
              Router --> Sessions
              Router --> Mirror
              Sessions --> Flow
              Flow --> Project
              Mirror --> Project
              Flow --> Pi
              AgentLaunch --> Sessions
              AgentLaunch --> AppEvents
              Sessions --> AppEvents
              Mirror --> AppEvents
              Sessions --> ExtensionRelay
              Sessions --> Ops
            """)
        let layout = renderer.layout(diagram, configuration: config)
        let expectedSubgraphs = [
            "Entry", "Boundaries", "Services", "Runtime", "ReadModel", "Infrastructure",
        ]
        let frames = expectedSubgraphs.compactMap { layout.subgraphFrames[$0] }

        #expect(frames.count == expectedSubgraphs.count)
        for firstIndex in frames.indices {
            for secondIndex in frames.indices where secondIndex > firstIndex {
                #expect(
                    !frames[firstIndex].intersects(frames[secondIndex]),
                    "Top-level Mermaid subgraphs must not overlap: \(expectedSubgraphs[firstIndex]) and \(expectedSubgraphs[secondIndex])"
                )
            }
        }

        func segmentIntersectsInterior(_ first: CGPoint, _ second: CGPoint, rect: CGRect) -> Bool {
            let epsilon: CGFloat = 0.1
            if abs(first.y - second.y) < epsilon {
                return first.y > rect.minY + epsilon && first.y < rect.maxY - epsilon
                    && max(first.x, second.x) > rect.minX + epsilon
                    && min(first.x, second.x) < rect.maxX - epsilon
            }
            if abs(first.x - second.x) < epsilon {
                return first.x > rect.minX + epsilon && first.x < rect.maxX - epsilon
                    && max(first.y, second.y) > rect.minY + epsilon
                    && min(first.y, second.y) < rect.maxY - epsilon
            }
            return true
        }

        for path in layout.graphResult.edgePaths {
            #expect(path.points.count >= 2, "Architecture edge \(path.from)->\(path.to) must remain visible")
            let unrelatedNodes = layout.graphResult.nodePositions.filter {
                $0.key != path.from && $0.key != path.to
            }
            if path.points.count >= 2,
               let sourceRect = layout.graphResult.nodePositions[path.from],
               let targetRect = layout.graphResult.nodePositions[path.to] {
                #expect(
                    !segmentIntersectsInterior(path.points[0], path.points[1], rect: sourceRect),
                    "Edge \(path.from)->\(path.to) reverses through its source"
                )
                #expect(
                    !segmentIntersectsInterior(
                        path.points[path.points.count - 2],
                        path.points[path.points.count - 1],
                        rect: targetRect
                    ),
                    "Edge \(path.from)->\(path.to) reverses through its target"
                )
            }
            for (first, second) in zip(path.points, path.points.dropFirst()) {
                for (nodeId, rect) in unrelatedNodes {
                    #expect(
                        !segmentIntersectsInterior(first, second, rect: rect),
                        "Edge \(path.from)->\(path.to) crosses unrelated node \(nodeId)"
                    )
                }
                for (subgraphId, frame) in layout.subgraphFrames {
                    let titleBand = CGRect(
                        x: frame.minX,
                        y: frame.minY,
                        width: frame.width,
                        height: min(config.fontSize * 1.7 + 4, frame.height)
                    )
                    if edgeEntersOrLeaves(path, subgraph: frame, positions: layout.graphResult.nodePositions) {
                        continue
                    }
                    #expect(
                        !segmentIntersectsInterior(first, second, rect: titleBand),
                        "Edge \(path.from)->\(path.to) crosses unrelated subgraph title \(subgraphId)"
                    )
                }
            }
        }

        let box = renderer.boundingBox(layout)
        #expect(box.width > 0)
        #expect(box.height > 0)
        #expect(box.width <= config.maxWidth * 2)

        let phoneInlineConfig = RenderConfiguration(
            fontSize: 13,
            maxWidth: 390,
            theme: config.theme,
            displayMode: .inline
        )
        let phoneInlineLayout = renderer.layout(diagram, configuration: phoneInlineConfig)
        let phoneInlineBox = renderer.boundingBox(phoneInlineLayout)
        let inlinePixelCountAt2x = phoneInlineBox.width * phoneInlineBox.height * 4
        #expect(phoneInlineBox.width <= phoneInlineConfig.maxWidth * 2.5)
        #expect(inlinePixelCountAt2x <= 8_000_000)
    }

    @Test func subgraphEndpointClippingStaysOrthogonal() throws {
        let diagram = parser.parse("""
            flowchart LR
                before[Before] --> group
                group --> after[After]
                subgraph group [Asymmetric group title]
                    direction TB
                    A[Alpha] --> B[Beta with a longer label]
                end
            """)
        let layout = renderer.layout(diagram, configuration: config)
        let frame = (try #require(layout.subgraphFrames["group"]))
        let incoming = (try #require(layout.graphResult.edgePaths.first { $0.from == "before" }))
        let outgoing = (try #require(layout.graphResult.edgePaths.first { $0.to == "after" }))

        func liesOnBoundary(_ point: CGPoint, of rect: CGRect) -> Bool {
            abs(point.x - rect.minX) < 0.1 || abs(point.x - rect.maxX) < 0.1
                || abs(point.y - rect.minY) < 0.1 || abs(point.y - rect.maxY) < 0.1
        }
        func isOrthogonal(_ path: GraphLayoutEdgePath) -> Bool {
            zip(path.points, path.points.dropFirst()).allSatisfy {
                abs($0.0.x - $0.1.x) < 0.1 || abs($0.0.y - $0.1.y) < 0.1
            }
        }

        #expect(liesOnBoundary((try #require(incoming.points.last)), of: frame))
        #expect(liesOnBoundary((try #require(outgoing.points.first)), of: frame))
        #expect(isOrthogonal(incoming))
        #expect(isOrthogonal(outgoing))
    }

    @Test func directionalPortsDoNotReverseThroughEndpointNodes() throws {
        for direction in ["TB", "BT", "LR", "RL"] {
            let diagram = parser.parse("flowchart \(direction)\n A[Alpha] --> B[Beta]")
            let layout = renderer.layout(diagram, configuration: config)
            let path = layout.graphResult.edgePaths[0]
            let source = (try #require(layout.graphResult.nodePositions["A"]))
            let target = (try #require(layout.graphResult.nodePositions["B"]))

            func midpoint(_ first: CGPoint, _ second: CGPoint) -> CGPoint {
                CGPoint(x: (first.x + second.x) / 2, y: (first.y + second.y) / 2)
            }
            #expect(!source.contains(midpoint(path.points[0], path.points[1])))
            #expect(!target.contains(midpoint(
                path.points[path.points.count - 2],
                path.points[path.points.count - 1]
            )))
        }

        let cycle = renderer.layout(
            parser.parse("flowchart TB\n A[Alpha] --> B[Beta]\n B --> A"),
            configuration: config
        )
        let backedge = (try #require(cycle.graphResult.edgePaths.first { $0.from == "B" && $0.to == "A" }))
        let forward = (try #require(cycle.graphResult.edgePaths.first { $0.from == "A" && $0.to == "B" }))
        let alpha = (try #require(cycle.graphResult.nodePositions["A"])).insetBy(dx: 1, dy: 1)
        let beta = (try #require(cycle.graphResult.nodePositions["B"])).insetBy(dx: 1, dy: 1)
        // The loop back must not cut through either node or ride on top of
        // the forward edge, or the cycle reads as one line.
        #expect(backedge.points.count >= 2)
        for (first, second) in zip(backedge.points, backedge.points.dropFirst()) {
            let mid = CGPoint(x: (first.x + second.x) / 2, y: (first.y + second.y) / 2)
            #expect(!alpha.contains(mid) && !beta.contains(mid), "backedge=\(backedge.points)")
            let isVertical = abs(first.x - second.x) < 0.5
            #expect(!(isVertical && abs(first.x - forward.points[0].x) < 0.5), "backedge=\(backedge.points)")
        }
    }

    @Test func parallelEdgesUseSeparateRoutes() {
        let diagram = parser.parse("""
            flowchart TB
                A[Alpha] e1@--> B[Beta]
                A e2@--> B
                A e3@--> B
            """)
        let layout = renderer.layout(diagram, configuration: config)
        let paths = layout.graphResult.edgePaths

        #expect(paths.count == 3)
        #expect(Set(paths.map { $0.points.description }).count == 3)
        #expect(paths.allSatisfy { $0.points.first == paths[0].points.first })
        #expect(paths.allSatisfy { $0.points.last == paths[0].points.last })
    }

    // MARK: - Shared trunks and subgraph entry

    static let denseFanOutFanIn = """
        flowchart TD
            Root[Session event stream] --> Decode[Decode protocol envelope]
            Decode --> Type{Event type}

            Type --> Message[Message delta]
            Type --> Tool[Tool lifecycle]
            Type --> Ask[Ask request]
            Type --> Goal[Goal update]
            Type --> Metrics[Usage metrics]
            Type --> Files[Changed files]
            Type --> Status[Session status]
            Type --> Error[Recoverable error]

            Message --> Reduce[Timeline reducer]
            Tool --> Reduce
            Ask --> Reduce
            Goal --> Reduce
            Metrics --> Reduce
            Files --> Reduce
            Status --> Reduce
            Error --> Reduce

            Reduce --> Snapshot[Observable session snapshot]
            Snapshot --> Chat[Chat timeline]
            Snapshot --> Dock[Extension dock]
            Snapshot --> Sidebar[Workspace sidebar]
            Snapshot --> Activity[Live Activity]
        """

    static let subgraphEntryFlowchart = """
        flowchart TD
            Start([Incoming request]) --> Validate{Payload valid?}

            subgraph Gateway [API Gateway]
                Validate -->|yes| Authenticate[Authenticate token]
                Validate -->|no| Reject[Return 400 with validation details]
                Authenticate --> Authorized{Authorized?}
                Authorized -->|no| Deny[Return 403]
            end

            subgraph Processing [Background processing]
                Authorized -->|yes| Queue[Enqueue durable job]
                Queue --> WorkerA[Worker A]
                Queue --> WorkerB[Worker B]
                WorkerA --> Merge[Combine partial results]
                WorkerB --> Merge
                Merge --> Success{Persisted successfully?}
                Success -->|no — retry with exponential backoff| Queue
            end

            Success -->|yes| Notify[Send notification 🔔]
            Notify --> Done([Complete])
            Reject --> Done
            Deny --> Done
        """

    /// Eight branches off one diamond each leave its bottom side at a point
    /// of their own, in the order of their targets, within the middle 60%
    /// of that side.
    @Test func denseDiamondFanOutSpreadsAcrossItsFlowSide() throws {
        let layout = renderer.layout(parser.parse(Self.denseFanOutFanIn), configuration: config)
        let fanIds = ["Message", "Tool", "Ask", "Goal", "Metrics", "Files", "Status", "Error"]
        let paths = layout.graphResult.edgePaths.filter { $0.from == "Type" && fanIds.contains($0.to) }
        #expect(paths.count == 8)
        #expect(paths.allSatisfy { $0.points.count >= 2 })

        let diamond = try #require(layout.graphResult.nodePositions["Type"])
        let byTarget = paths.sorted {
            (layout.graphResult.nodePositions[$0.to]?.midX ?? 0) < (layout.graphResult.nodePositions[$1.to]?.midX ?? 0)
        }
        let starts = byTarget.map(\.points[0])
        for start in starts {
            #expect(start.y > diamond.midY + 1, "branch should leave the bottom side: \(start)")
            #expect(abs(start.x - diamond.midX) <= diamond.width * 0.3 + 0.5, "\(start) diamond=\(diamond)")
        }
        for (left, right) in zip(starts, starts.dropFirst()) {
            #expect(left.x < right.x - 1, "branch starts must be distinct and ordered: \(starts)")
        }

        for path in paths {
            guard let target = layout.graphResult.nodePositions[path.to] else { continue }
            #expect(abs((path.points.last?.x ?? 0) - target.midX) < 1.2)
            #expect(abs((path.points.last?.y ?? 0) - target.minY) < 1.2)
        }
    }

    @Test func denseFanInSharesTrunkNearDestination() {
        let layout = renderer.layout(parser.parse(Self.denseFanOutFanIn), configuration: config)
        let fanIds = ["Message", "Tool", "Ask", "Goal", "Metrics", "Files", "Status", "Error"]
        let paths = layout.graphResult.edgePaths.filter { fanIds.contains($0.from) && $0.to == "Reduce" }
        #expect(paths.count == 8)

        guard let dest = layout.graphResult.nodePositions["Reduce"],
              let trunk = sharedOverlappingTrunk(of: paths, horizontal: true)
        else {
            Issue.record("Expected a shared overlapping horizontal trunk into Timeline reducer")
            return
        }
        let busY = trunk.coord
        let sourceBottom = fanIds.compactMap { layout.graphResult.nodePositions[$0]?.maxY }.max() ?? dest.minY
        #expect(busY > sourceBottom + 2, "Fan-in trunk must leave sources before merging, busY=\(busY)")
        #expect(busY < dest.minY - 2, "Fan-in trunk must merge near the destination, busY=\(busY) dest=\(dest)")
        #expect(paths.allSatisfy { abs(($0.points.last?.x ?? 0) - dest.midX) < 1.2 })
    }

    @Test func unrelatedEdgesStayIndependentlyRouted() {
        let diagram = parser.parse("""
            flowchart TD
                Source[Source] --> One[One]
                Source --> Two[Two]
                Other[Other] --> Lonely[Lonely]
            """)
        let layout = renderer.layout(diagram, configuration: config)
        let related = layout.graphResult.edgePaths.filter { $0.from == "Source" }
        let unrelated = layout.graphResult.edgePaths.first { $0.from == "Other" && $0.to == "Lonely" }
        #expect(related.count == 2)
        #expect(unrelated != nil)
        guard let unrelated, let trunk = sharedOverlappingTrunk(of: related, horizontal: true) else {
            Issue.record("Expected related overlapping trunk and unrelated edge")
            return
        }
        let busY = trunk.coord
        let relatedXs = related.flatMap { horizontalSegmentXs(at: busY, path: $0) }
        let unrelatedXs = horizontalSegmentXs(at: busY, path: unrelated)
        let relatedSpan = (relatedXs.min() ?? 0)...(relatedXs.max() ?? 0)
        let overlapsTrunk = unrelatedXs.contains { relatedSpan.contains($0) }
        #expect(
            !overlapsTrunk,
            "Unrelated Other->Lonely must not ride Source's shared trunk at y=\(busY)"
        )
        #expect(Set(related.map { $0.points.description }).count == 2)
        #expect(unrelated.points != related[0].points)
    }

    @Test func subgraphEntryDoesNotDetourAroundTitle() {
        let layout = renderer.layout(parser.parse(Self.subgraphEntryFlowchart), configuration: config)
        guard let gateway = layout.subgraphFrames["Gateway"],
              let start = layout.graphResult.nodePositions["Start"],
              let validate = layout.graphResult.nodePositions["Validate"],
              let path = layout.graphResult.edgePaths.first(where: { $0.from == "Start" && $0.to == "Validate" })
        else {
            Issue.record("Expected Gateway entry edge")
            return
        }
        #expect(path.points.count >= 2, "Entry edge must remain visible")
        let pathMinX = path.points.map(\.x).min() ?? 0
        let pathMaxX = path.points.map(\.x).max() ?? 0
        #expect(
            pathMinX > gateway.minX - 8 && pathMaxX < gateway.maxX + 8,
            "Start->Validate detoured around Gateway (path x=\(pathMinX)...\(pathMaxX), frame=\(gateway))"
        )
        let manhattan = abs(validate.midX - start.midX) + abs(validate.minY - start.maxY)
        #expect(
            pathLength(path) < manhattan * 2.2 + gateway.width * 0.35,
            "Entry edge took a perimeter route, length=\(pathLength(path)) manhattan=\(manhattan)"
        )
        let titleBand = CGRect(
            x: gateway.minX,
            y: gateway.minY,
            width: gateway.width,
            height: min(config.fontSize * 1.7 + 4, gateway.height)
        )
        let crossesTitle = zip(path.points, path.points.dropFirst()).contains { first, second in
            segmentCrossesBand(first, second, rect: titleBand)
        }
        #expect(
            crossesTitle || path.points.contains { titleBand.insetBy(dx: 1, dy: 1).contains($0) },
            "Direct subgraph entry should cross the title band instead of skirting it"
        )
    }

    @Test func mixedRankFanOutDoesNotShareATrunk() {
        let layout = renderer.layout(
            parser.parse("""
                flowchart TD
                    A[Source] --> NearL[Near left]
                    A --> NearR[Near right]
                    NearL --> Far[Far]
                    A --> Far
            """),
            configuration: config
        )
        let near = layout.graphResult.edgePaths.filter {
            $0.from == "A" && ($0.to == "NearL" || $0.to == "NearR")
        }
        let far = layout.graphResult.edgePaths.first { $0.from == "A" && $0.to == "Far" }
        #expect(near.count == 2)
        guard let far, let trunk = sharedOverlappingTrunk(of: near, horizontal: true) else {
            Issue.record("Expected same-rank fan-out trunk")
            return
        }
        let farAtBus = axisSegmentRange(far, horizontal: true, coord: trunk.coord)
        let overlaps = farAtBus.map { rangesOverlap($0, trunk.overlap) } ?? false
        #expect(
            !overlaps,
            "Mixed-rank A->Far must not ride the near-rank trunk at y=\(trunk.coord) overlap=\(trunk.overlap)"
        )
    }

    @Test func mixedRankFanInDoesNotShareATrunk() {
        let layout = renderer.layout(
            parser.parse("""
                flowchart TD
                    Far[Far] --> MidL[Mid left]
                    Far --> MidR[Mid right]
                    MidL --> Sink[Sink]
                    MidR --> Sink
                    Far --> Sink
            """),
            configuration: config
        )
        let near = layout.graphResult.edgePaths.filter {
            ($0.from == "MidL" || $0.from == "MidR") && $0.to == "Sink"
        }
        let far = layout.graphResult.edgePaths.first { $0.from == "Far" && $0.to == "Sink" }
        #expect(near.count == 2)
        guard let far, let trunk = sharedOverlappingTrunk(of: near, horizontal: true) else {
            Issue.record("Expected same-rank fan-in trunk")
            return
        }
        let farAtBus = axisSegmentRange(far, horizontal: true, coord: trunk.coord)
        let overlaps = farAtBus.map { rangesOverlap($0, trunk.overlap) } ?? false
        #expect(
            !overlaps,
            "Mixed-rank Far->Sink must not ride the mid-rank fan-in trunk at y=\(trunk.coord)"
        )
    }

    @Test func nestedSubgraphDirectionUsesLocalTrunkAxis() {
        let layout = renderer.layout(
            parser.parse("""
                flowchart TD
                    subgraph cluster [Cluster]
                        direction LR
                        B[Begin] --> C[Child C]
                        B --> D[Child D]
                        C --> E[End]
                        D --> E
                    end
            """),
            configuration: config
        )
        let fanOut = layout.graphResult.edgePaths.filter {
            $0.from == "B" && ($0.to == "C" || $0.to == "D")
        }
        let fanIn = layout.graphResult.edgePaths.filter {
            ($0.from == "C" || $0.from == "D") && $0.to == "E"
        }
        #expect(fanOut.count == 2)
        #expect(fanIn.count == 2)
        let verticalOut = sharedOverlappingTrunk(of: fanOut, horizontal: false)
        let verticalIn = sharedOverlappingTrunk(of: fanIn, horizontal: false)
        #expect(verticalOut != nil, "LR nested fan-out should share a vertical trunk, paths=\(fanOut.map(\.points))")
        #expect(verticalIn != nil, "LR nested fan-in should share a vertical trunk, paths=\(fanIn.map(\.points))")
        if let verticalOut {
            #expect(
                verticalOut.overlap.upperBound - verticalOut.overlap.lowerBound > 8,
                "LR nested fan-out trunk must have a real vertical overlap, overlap=\(verticalOut.overlap)"
            )
        }
    }

    @Test func labeledFanOutAndFanInKeepLabelAndArrowheadClearance() {
        let layout = renderer.layout(
            parser.parse("""
                flowchart TD
                    A[Source] -->|left| L[Left]
                    A -->|center| C[Center]
                    A -->|right| R[Right]
                    L -->|in-L| Z[Sink]
                    C -->|in-C| Z
                    R -->|in-R| Z
            """),
            configuration: config
        )
        let fanOut = layout.graphResult.edgePaths.filter { $0.from == "A" }
        let fanIn = layout.graphResult.edgePaths.filter { $0.to == "Z" }
        #expect(fanOut.count == 3)
        #expect(fanIn.count == 3)
        expectOneBus(fanOut)
        expectOneBus(fanIn)

        assertEveryPathClearsOtherLabelsAndArrowheads(layout, among: fanOut, expectedLabelCount: 3)
        assertEveryPathClearsOtherLabelsAndArrowheads(layout, among: fanIn, expectedLabelCount: 3)
        assertEveryPathClearsOtherLabelsAndArrowheads(layout)
    }

    @Test func liveSessionFanOutKeepsEveryBranchVisibleAndDecorationsClear() {
        let diagram = parser.parse("""
            flowchart LR
                stream[Live events] --> reducer{Session reducer}
                reducer -->|timeline| list[Timeline]
                reducer -->|tool output| document[Document]
                document --> verified[Visual gate]
            """)
        guard case .flowchart(let flowchart) = diagram else {
            Issue.record("Canonical flowchart fixture must parse as a flowchart")
            return
        }
        #expect(flowchart.edges.count == 4)
        #expect(flowchart.edges.map(\.label) == [nil, "timeline", "tool output", nil])

        // Natural left-to-right routing; a phone width would turn it.
        let layout = renderer.layout(diagram, configuration: .default(maxWidth: 2_000))
        #expect(layout.graphResult.edgePaths.count == flowchart.edges.count)
        guard let reducer = layout.graphResult.nodePositions["reducer"] else {
            Issue.record("Expected reducer diamond position")
            return
        }
        let branches = layout.graphResult.edgePaths.filter { $0.from == "reducer" }
        #expect(branches.count == 2)
        #expect(
            branches.allSatisfy { $0.points.count >= 2 },
            "Both reducer branches must render connected; paths=\(branches.map(\.points))"
        )
        // Both branches leave the side facing the flow (right), on the
        // outline, at different points, in the order of their targets.
        let starts = branches.compactMap(\.points.first)
        for start in starts {
            let onOutline = abs(start.x - reducer.midX) / (reducer.width / 2)
                + abs(start.y - reducer.midY) / (reducer.height / 2)
            #expect(start.x > reducer.midX + 1, "branch should leave the right side: \(start)")
            #expect(abs(start.y - reducer.midY) <= reducer.height * 0.3 + 0.5, "\(start)")
            #expect(abs(onOutline - 1) < 0.01, "branch should start on the diamond outline: \(start)")
        }
        #expect(Set(starts.map { Int($0.y.rounded()) }).count == 2, "branches share one point: \(starts)")
        assertEveryPathClearsOtherLabelsAndArrowheads(layout, expectedLabelCount: 2)
    }

    /// A decision with three labelled branches to long-text boxes (the
    /// label once sat on the diamond's tip), and a labelled edge that skips
    /// a rank past a box (the label once sat under that box).
    static let labelsNearBoxes = [
        """
        flowchart LR
            A[Lattice result published] --> B{Your key exchange}
            B -->|ML-KEM only| C[Weaker long-term protection, once large quantum computers exist]
            B -->|X25519 + ML-KEM hybrid| D[Classical half still holds]
            B -->|Classical only| E[Same as before: open to future quantum attack]
        """,
        """
        flowchart TD
            Start[Agent turn starts] --> Plan[Plan the change]
            Plan -->|needs context| Read[Read files]
            Plan -->|ready| Edit[Edit code]
            Read --> Edit
            Edit -->|tests fail| Fix[Fix failures]
            Fix --> Edit
            Edit -->|tests pass| Commit[Commit]
        """,
    ]

    @Test(arguments: Self.labelsNearBoxes, [360, 1_200] as [CGFloat])
    func edgeLabelsNeverCoverANodeBox(source: String, maxWidth: CGFloat) {
        let layout = renderer.layout(parser.parse(source), configuration: .default(maxWidth: maxWidth))
        let labels = drawnLabelRects(layout)
        #expect(labels.count == layout.flowchart.edges.count(where: { $0.label != nil }))
        for (index, rect) in labels {
            for (id, box) in layout.graphResult.nodePositions {
                #expect(
                    !rect.intersects(box),
                    "label of edge \(index) at \(rect) covers node \(id) at \(box)"
                )
            }
        }
    }

    @Test func laterUnlabeledSharedRoutesClearEarlierLabelsAndArrowheads() {
        let layout = renderer.layout(
            parser.parse("""
                flowchart TD
                    A[Source] -->|one| T1[One]
                    A -->|two| T2[Two]
                    A --> T3[Three]
                    A --> T4[Four]
                    T1 -->|in-1| Z[Sink]
                    T2 -->|in-2| Z
                    T3 --> Z
                    T4 --> Z
            """),
            configuration: config
        )
        let fanOut = layout.graphResult.edgePaths.filter { $0.from == "A" }
        let fanIn = layout.graphResult.edgePaths.filter { $0.to == "Z" }
        #expect(fanOut.count == 4)
        #expect(fanIn.count == 4)
        let unlabeledFanOut = fanOut.filter { $0.to == "T3" || $0.to == "T4" }
        let unlabeledFanIn = fanIn.filter { $0.from == "T3" || $0.from == "T4" }
        #expect(unlabeledFanOut.count == 2)
        #expect(unlabeledFanIn.count == 2)
        #expect(
            sharedOverlappingTrunk(of: unlabeledFanOut, horizontal: true) != nil,
            "Unlabeled same-rank fan-out must still share a trunk"
        )
        #expect(
            sharedOverlappingTrunk(of: unlabeledFanIn, horizontal: true) != nil,
            "Unlabeled same-rank fan-in must still share a trunk"
        )
        assertEveryPathClearsOtherLabelsAndArrowheads(layout, expectedLabelCount: 4)
    }

    @Test func emptySubgraphEdgePreservesFollowingMetadataAlignment() {
        let diagram = parser.parse("""
            flowchart TB
                empty --> A[Alpha]
                subgraph empty [Empty]
                end
                A e1@-->|one| B[Beta]
                A e2@==>|two| B
            """)
        let layout = renderer.layout(diagram, configuration: config)

        #expect(layout.graphResult.edgePaths.count == 3)
        #expect(layout.edgeKeys.count == layout.graphResult.edgePaths.count)
        #expect(layout.graphResult.edgePaths[0].points.isEmpty)
        #expect(layout.edgeKeys == ["empty->A#0", "A->B#1", "A->B#2"])
        #expect(layout.edgeLabels[layout.edgeKeys[1]] == "one")
        #expect(layout.edgeLabels[layout.edgeKeys[2]] == "two")
        #expect(layout.edgeStyles[layout.edgeKeys[1]] == .arrow)
        #expect(layout.edgeStyles[layout.edgeKeys[2]] == .thick)
    }

    @Test func longOuterEdgeLabelWrapsAndGrowsRankGap() throws {
        let rawLabel = "This is a deliberately very long outer edge label that must not clip"
        let unlabeled = renderer.layout(
            parser.parse("""
                flowchart TB
                    A[Alpha] --> B[Beta]
            """),
            configuration: config
        )
        let layout = renderer.layout(
            parser.parse("""
                flowchart TB
                    A[Alpha] -->|This is a deliberately very long outer edge label that must not clip| B[Beta]
            """),
            configuration: config
        )
        let stored = layout.edgeLabels["A->B"] ?? ""
        let unlabeledA = (try #require(unlabeled.graphResult.nodePositions["A"]))
        let unlabeledB = (try #require(unlabeled.graphResult.nodePositions["B"]))
        let labeledA = (try #require(layout.graphResult.nodePositions["A"]))
        let labeledB = (try #require(layout.graphResult.nodePositions["B"]))
        let unlabeledGap = unlabeledB.minY - unlabeledA.maxY
        let labeledGap = labeledB.minY - labeledA.maxY
        let wrappedSize = measuredEdgeLabel(stored, fontSize: config.fontSize)
        let rawSize = measuredEdgeLabel(rawLabel, fontSize: config.fontSize)
        let nodeWidth = layout.graphResult.nodePositions.values
            .reduce(CGRect.null) { $0.union($1) }
            .width
        let unlabeledBox = renderer.boundingBox(unlabeled)
        let box = renderer.boundingBox(layout)

        #expect(stored.contains("\n"), "Long edge labels should wrap, stored=\(stored)")
        #expect(wrappedSize.width < rawSize.width)
        #expect(wrappedSize.height > rawSize.height)
        #expect(labeledGap > unlabeledGap)
        #expect(labeledGap + 0.5 >= wrappedSize.height)
        #expect(box.height > unlabeledBox.height)
        #expect(box.width < nodeWidth + 200)
        assertEveryPathClearsOtherLabelsAndArrowheads(layout, expectedLabelCount: 1)
    }

    @Test func labeledFanOutWrapsAndReservesCorridor() throws {
        let unlabeled = renderer.layout(
            parser.parse("""
                flowchart TD
                    Unset[Unset] --> ModuleReady[ModuleReady]
                    Unset --> HttpReady[HttpReady]
                    Unset --> ModuleMissing[ModuleMissing]
            """),
            configuration: config
        )
        let layout = renderer.layout(
            parser.parse("""
                flowchart TD
                    Unset[Unset] -->|backend=module and model on disk| ModuleReady[ModuleReady]
                    Unset -->|backend=http and endpoint null or /transcribe| HttpReady[HttpReady]
                    Unset -->|backend=module, no model| ModuleMissing[ModuleMissing]
            """),
            configuration: config
        )
        let readyLabel = layout.edgeLabels["Unset->ModuleReady"] ?? ""
        let httpLabel = layout.edgeLabels["Unset->HttpReady"] ?? ""
        #expect(readyLabel.contains("\n"), "Fan-out labels should wrap, stored=\(readyLabel)")
        #expect(httpLabel.contains("\n"), "Fan-out labels should wrap, stored=\(httpLabel)")

        let unlabeledSource = (try #require(unlabeled.graphResult.nodePositions["Unset"]))
        let unlabeledReady = (try #require(unlabeled.graphResult.nodePositions["ModuleReady"]))
        let unlabeledHttp = (try #require(unlabeled.graphResult.nodePositions["HttpReady"]))
        let unlabeledMissing = (try #require(unlabeled.graphResult.nodePositions["ModuleMissing"]))
        let source = (try #require(layout.graphResult.nodePositions["Unset"]))
        let ready = (try #require(layout.graphResult.nodePositions["ModuleReady"]))
        let http = (try #require(layout.graphResult.nodePositions["HttpReady"]))
        let missing = (try #require(layout.graphResult.nodePositions["ModuleMissing"]))

        let unlabeledRankGap = min(unlabeledReady.minY, unlabeledHttp.minY, unlabeledMissing.minY)
            - unlabeledSource.maxY
        let labeledRankGap = min(ready.minY, http.minY, missing.minY) - source.maxY
        #expect(labeledRankGap > unlabeledRankGap)

        let unlabeledSiblingGap = siblingGap(unlabeledReady, unlabeledHttp, unlabeledMissing)
        let labeledSiblingGap = siblingGap(ready, http, missing)
        #expect(labeledSiblingGap > unlabeledSiblingGap)

        let children = [ready, http, missing]
        for child in children {
            #expect(source.maxY < child.minY)
        }
        assertEveryPathClearsOtherLabelsAndArrowheads(layout, expectedLabelCount: 3)
    }

    @Test func stateFanOutLongLabelsWrapAndClearNodes() {
        let layout = renderer.layout(
            parser.parse("""
                stateDiagram-v2
                    [*] --> Unset : no asr.backend
                    Unset --> ModuleReady : backend=module and model on disk
                    Unset --> HttpReady : backend=http and endpoint null or /transcribe
                    Unset --> ModuleMissing : backend=module, no model
                    HttpReady --> PhoneOn : identity.dictationStream
                    ModuleReady --> PhoneOn : identity.dictationStream
                    ModuleMissing --> PhoneOff : iOS on-device only
            """),
            // Natural wrapping; fitting a narrow width wraps labels tighter.
            configuration: .default(maxWidth: 2_000)
        )
        let labels = Set(layout.edgeLabels.values)
        #expect(labels.contains { $0.contains("backend=module and model") && $0.contains("\n") })
        #expect(labels.contains { $0.contains("backend=http") && $0.contains("\n") })
        #expect(layout.graphResult.nodePositions["Unset"] != nil)
        #expect(layout.graphResult.nodePositions["ModuleReady"] != nil)
        assertEveryPathClearsOtherLabelsAndArrowheads(layout)
    }

    // MARK: - Render output

    @Test func renderProducesNonZeroSize() {
        let diagram = parser.parse("flowchart TD\n    A --> B")
        let output = renderer.render(diagram, configuration: config)
        guard case .graphical(let result) = output else {
            Issue.record("Expected graphical output")
            return
        }
        #expect(result.boundingBox.width > 0)
        #expect(result.boundingBox.height > 0)
    }

    @Test func drawDoesNotCrash() throws {
        let diagram = parser.parse("""
            flowchart TD
                A[Rectangle] --> B(Rounded)
                B --> C([Stadium])
                C --> D{Diamond}
                D --> E{{Hexagon}}
                E --> F((Circle))
            """)
        let layout = renderer.layout(diagram, configuration: config)
        let box = renderer.boundingBox(layout)

        // Create a bitmap context and draw into it.
        let ctx = (try #require(CGContext(
            data: nil,
            width: Int(box.width),
            height: Int(box.height),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )))

        // Should not crash.
        renderer.draw(layout, in: ctx, at: .zero)
    }

    // MARK: - All node shapes

    @Test func allShapesRender() {
        let shapes: [(String, String)] = [
            ("A[Rectangle]", "rectangle"),
            ("B(Rounded)", "rounded"),
            ("C([Stadium])", "stadium"),
            ("D{Diamond}", "diamond"),
            ("E{{Hexagon}}", "hexagon"),
            ("F((Circle))", "circle"),
            ("G[(Cylindrical)]", "cylindrical"),
            ("H[[Subroutine]]", "subroutine"),
            ("I>Asymmetric]", "asymmetric"),
        ]

        for (node, shapeName) in shapes {
            let diagram = parser.parse("flowchart TD\n    \(node)")
            let layout = renderer.layout(diagram, configuration: config)
            #expect(!layout.isPlaceholder, "Shape \(shapeName) should not produce placeholder")
            #expect(layout.graphResult.nodePositions.count == 1,
                    "Shape \(shapeName) should have one positioned node")
        }
    }

    // MARK: - Edge styles

    @Test func allEdgeStylesRender() {
        let source = """
            flowchart TD
                A -->|arrow| B
                B --- C
                C -.-> D
                D ==> E
            """
        let diagram = parser.parse(source)
        let layout = renderer.layout(diagram, configuration: config)

        // All edges should be present.
        #expect(layout.graphResult.edgePaths.count == 4)

        // Arrow edge label should be captured.
        #expect(layout.edgeLabels["A->B"] == "arrow")
    }

    // MARK: - Style directives

    @Test func styleDirectivesCaptured() {
        let source = """
            flowchart TD
                A[Node] --> B[Other]
                style A fill:#f9f,stroke:#333
            """
        let diagram = parser.parse(source)
        let layout = renderer.layout(diagram, configuration: config)
        #expect(layout.styleDirectives["A"]?["fill"] == "#f9f")
        #expect(layout.styleDirectives["A"]?["stroke"] == "#333")
    }

    @Test func classDefCaptured() {
        let source = """
            flowchart TD
                A[Node]:::highlight --> B[Other]
                classDef highlight fill:#ff0,stroke:#000
            """
        let diagram = parser.parse(source)
        let layout = renderer.layout(diagram, configuration: config)
        #expect(layout.classDefs["highlight"]?["fill"] == "#ff0")
    }

    // MARK: - Sequence diagram placeholder

    @Test func sequenceDiagramRendersWithoutCrash() {
        let diagram = parser.parse("sequenceDiagram\n    A->>B: Hello")
        let layout = renderer.layout(diagram, configuration: config)
        let size = renderer.boundingBox(layout)
        #expect(size.width > 0)
        #expect(size.height > 0)
    }

    @Test func unsupportedDiagramPlaceholder() {
        let diagram = parser.parse("requirementDiagram\n    requirement login_req {\n        id: 1\n    }")
        let layout = renderer.layout(diagram, configuration: config)
        #expect(layout.isPlaceholder)
        #expect(layout.placeholderText?.contains("requirementDiagram") == true)
    }

    // MARK: - Timeline / class / ER dispatch

    @Test func timelineDiagramRendersThroughSharedDispatcher() {
        let source = """
            timeline
            title History of Social Media Platform
            2002 : LinkedIn
            2004 : Facebook
                 : Google
            2005 : YouTube
            2006 : Twitter
            """
        let diagram = parser.parse(source)
        guard case .timeline = diagram else {
            Issue.record("Expected timeline diagram, got \(diagram)")
            return
        }
        let layout = renderer.layout(diagram, configuration: config)
        #expect(!layout.isPlaceholder)
        let size = renderer.boundingBox(layout)
        #expect(size.width > 0)
        #expect(size.height > 0)
    }

    @Test func classDiagramRendersThroughSharedDispatcher() {
        let source = """
            classDiagram
                class Animal
                Vehicle <|-- Car
            """
        let diagram = parser.parse(source)
        guard case .classDiagram = diagram else {
            Issue.record("Expected classDiagram, got \(diagram)")
            return
        }
        let layout = renderer.layout(diagram, configuration: config)
        #expect(!layout.isPlaceholder)
        let size = renderer.boundingBox(layout)
        #expect(size.width > 0)
        #expect(size.height > 0)
    }

    @Test func erDiagramRendersThroughSharedDispatcher() {
        let source = """
            erDiagram
                CUSTOMER ||--o{ ORDER : places
                ORDER ||--|{ LINE-ITEM : contains
                CUSTOMER }|..|{ DELIVERY-ADDRESS : uses
            """
        let diagram = parser.parse(source)
        guard case .erDiagram = diagram else {
            Issue.record("Expected erDiagram, got \(diagram)")
            return
        }
        let layout = renderer.layout(diagram, configuration: config)
        #expect(!layout.isPlaceholder)
        let size = renderer.boundingBox(layout)
        #expect(size.width > 0)
        #expect(size.height > 0)
    }

    // MARK: - Render with complex diagram

    @Test func complexDiagramDoesNotCrash() throws {
        let source = """
            flowchart TD
                Start[Start] --> Decision{Is it?}
                Decision -->|Yes| Action1([Do thing])
                Decision -->|No| Action2([Do other])
                Action1 --> End((End))
                Action2 --> End
                style Start fill:#0f0,stroke:#000
                style End fill:#f00,stroke:#000
            """
        let diagram = parser.parse(source)
        let output = renderer.render(diagram, configuration: config)
        guard case .graphical(let result) = output else {
            Issue.record("Expected graphical output")
            return
        }
        #expect(result.boundingBox.width > 0)
        #expect(result.boundingBox.height > 0)

        // Draw it.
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

    // MARK: - Fit to width

    private static let wideLeftToRight = """
        flowchart LR
            A[Receive webhook] --> B[Validate signature] --> C{Known event?}
            C -->|yes| D[Enqueue job] --> E[Worker picks up] --> F[Write to database]
            C -->|no| G[Log and drop]
            F --> H[Notify subscribers]
        """

    private func fitLayout(_ source: String, maxWidth: CGFloat) -> MermaidFlowchartRenderer.FlowchartLayout {
        renderer.layout(parser.parse(source), configuration: .default(maxWidth: maxWidth))
    }

    @Test func wideLeftToRightFlowchartTurnsTopDownToFitPhoneWidth() throws {
        let layout = fitLayout(Self.wideLeftToRight, maxWidth: 360)
        let size = renderer.boundingBox(layout)
        #expect(size.width <= 360, "size=\(size)")
        let positions = layout.graphResult.nodePositions
        let a = try #require(positions["A"])
        let b = try #require(positions["B"])
        #expect(b.minY >= a.maxY, "A=\(a) B=\(b) should stack top to bottom")
    }

    /// Fitting a chart to a phone may wrap node text a little tighter, but
    /// not into a tall box of a few words per line: each label gains at most
    /// one line over its natural wrap.
    @Test func phoneFitKeepsNodeTextFromNarrowingIntoTallBoxes() throws {
        let source = Self.labelsNearBoxes[0]
        let phone = fitLayout(source, maxWidth: 360)
        let natural = fitLayout(source, maxWidth: 2_000)
        func lines(_ label: String?) -> Int { (label ?? "").split(separator: "\n").count }
        for (id, label) in phone.nodeLabels {
            #expect(
                lines(label) <= lines(natural.nodeLabels[id]) + 1,
                "\(id) wraps to \(lines(label)) lines at 360pt: \(label)"
            )
        }
    }

    /// On a phone a left-to-right chart turns top down only when it would
    /// otherwise show below reading size. One that reads in place, shrunk at
    /// most to `minimumReadingScale`, keeps the author's direction even
    /// though the turn would show it larger; one too wide for that turns even
    /// when the turned chart still overflows the width.
    @Test func phoneTurnsLeftToRightOnlyWhenItWouldShowBelowReadingSize() throws {
        let bubble: CGFloat = 360
        let turned = fitLayout(Self.labelsNearBoxes[0], maxWidth: bubble)
        let diamond = try #require(turned.graphResult.nodePositions["B"])
        for id in ["C", "D", "E"] {
            let branch = try #require(turned.graphResult.nodePositions[id])
            #expect(branch.minY >= diamond.maxY, "\(id)=\(branch) should sit below B=\(diamond)")
        }

        let chain = """
            flowchart LR
                A[Receive the signed webhook] --> B[Validate its signature] --> C[Enqueue the job]
            """
        let naturalWidth = renderer.boundingBox(fitLayout(chain, maxWidth: 2_000)).width
        // Too narrow for tighter spacing to fit at full size, wide enough to
        // read in place.
        let limit = (naturalWidth * 0.92).rounded()
        try #require(limit < MermaidFlowchartRenderer.directionBreakpoint)
        let kept = fitLayout(chain, maxWidth: limit)
        let positions = kept.graphResult.nodePositions
        let a = try #require(positions["A"])
        let b = try #require(positions["B"])
        #expect(b.minX >= a.maxX, "A=\(a) B=\(b) should stay left to right at \(limit)pt")
        #expect(renderer.boundingBox(kept).width * RenderConfiguration.minimumReadingScale <= limit)
    }

    /// A fan-out into boxes of different sizes stays symmetric, either way
    /// it runs: the boxes line up on the side the branches enter, and the
    /// branch labels share one line across the flow.
    @Test(arguments: ["LR", "TD"])
    func fanOutBranchesAndLabelsLineUp(direction: String) throws {
        let source = Self.labelsNearBoxes[0].replacingOccurrences(of: "flowchart LR", with: "flowchart \(direction)")
        let layout = fitLayout(source, maxWidth: 2_000)
        let across = direction == "LR"
        let boxes = try ["C", "D", "E"].map { try #require(layout.graphResult.nodePositions[$0]) }
        let entries = boxes.map { across ? $0.minX : $0.minY }
        #expect(entries.max()! - entries.min()! < 0.5, "branch boxes enter at \(entries)")
        let labels = drawnLabelRects(layout).values.map { across ? $0.midX : $0.midY }
        #expect(labels.count == 3)
        #expect(labels.max()! - labels.min()! < 0.5, "branch labels sit at \(labels)")
    }

    @Test func wideLeftToRightFlowchartKeepsDirectionOnWideSurface() throws {
        let layout = fitLayout(Self.wideLeftToRight, maxWidth: 900)
        let positions = layout.graphResult.nodePositions
        let a = try #require(positions["A"])
        let b = try #require(positions["B"])
        #expect(b.minX >= a.maxX, "A=\(a) B=\(b) should stay left to right at 900pt")
    }

    @Test func diagramThatFitsIsLaidOutTheSameAtAnyWidth() {
        let source = """
            flowchart TD
                A[User Request] --> B{Auth?}
                B -->|Yes| C[Process]
                B -->|No| D[Reject]
                C --> E[Response]
            """
        let narrow = fitLayout(source, maxWidth: 360)
        let wide = fitLayout(source, maxWidth: 900)
        #expect(renderer.boundingBox(narrow) == renderer.boundingBox(wide))
        #expect(narrow.graphResult.nodePositions == wide.graphResult.nodePositions)
        #expect(narrow.subgraphFrames == wide.subgraphFrames)
    }

    @Test func turningTheRootKeepsSubgraphDirectionThatFits() throws {
        let source = """
            flowchart LR
                subgraph Pair
                    direction LR
                    P1[Left] --> P2[Right]
                end
                A[Receive webhook] --> B[Validate signature] --> C[Enqueue job]
                C --> D[Worker picks up] --> E[Write to database] --> Pair
            """
        let layout = fitLayout(source, maxWidth: 360)
        #expect(renderer.boundingBox(layout).width <= 360)
        let positions = layout.graphResult.nodePositions
        let a = try #require(positions["A"])
        let b = try #require(positions["B"])
        #expect(b.minY >= a.maxY, "root should run top to bottom")
        let left = try #require(positions["P1"])
        let right = try #require(positions["P2"])
        #expect(right.minX >= left.maxX, "the subgraph's own LR direction fits and stays")
    }

    @Test func topDownDiagramTightensSpacingBeforeOverflowing() {
        let source = """
            flowchart TD
                R[Root] --> A[Alpha] & B[Bravo] & C[Charlie] & D[Delta] & E[Echo]
            """
        let natural = fitLayout(source, maxWidth: 2_000)
        let limit = renderer.boundingBox(natural).width - 20
        let fitted = fitLayout(source, maxWidth: limit)
        #expect(renderer.boundingBox(fitted).width <= limit)
        // Spacing gives way; boxes (and the text in them) keep their size.
        for id in ["R", "A", "B", "C", "D", "E"] {
            #expect(natural.graphResult.nodePositions[id]?.size == fitted.graphResult.nodePositions[id]?.size)
        }
    }

    @Test func tinyOverflowTightensSpacingInsteadOfTurning() throws {
        // A few points too wide at its natural spacing.
        let source = """
            flowchart LR
               A -- text --> B -- text2 --> C
            """
        let natural = fitLayout(source, maxWidth: 2_000)
        let naturalWidth = renderer.boundingBox(natural).width
        let limit = naturalWidth - 3
        let layout = renderer.layout(parser.parse(source), configuration: .default(maxWidth: limit))
        #expect(renderer.boundingBox(layout).width <= limit, "tight spacing alone fits")
        let a = try #require(layout.graphResult.nodePositions["A"])
        let b = try #require(layout.graphResult.nodePositions["B"])
        #expect(b.minX >= a.maxX, "A=\(a) B=\(b) must stay left to right")
    }

    @Test func nestedSubgraphsTurnTopToBottomToFitAPhone() throws {
        let source = """
            flowchart LR
              subgraph TOP
                direction TB
                subgraph B1
                    direction RL
                    i1 -->f1
                end
                subgraph B2
                    direction BT
                    i2 -->f2
                end
              end
              A --> TOP --> B
              B1 --> B2
            """
        let layout = renderer.layout(parser.parse(source), configuration: .default(maxWidth: 360))
        #expect(renderer.boundingBox(layout).width <= 360)
        let a = try #require(layout.graphResult.nodePositions["A"])
        let b = try #require(layout.graphResult.nodePositions["B"])
        #expect(b.minY >= a.maxY, "the turn fits and is used")
    }

    @Test(arguments: [false, true])
    func subgraphTitleWiderThanItsClusterStaysInsideIt(crossedByEdge: Bool) throws {
        // One small node leaves the cluster far narrower than its title. An
        // edge through the title band forces the title onto a backing.
        let source = crossedByEdge
            ? """
            flowchart TD
                A[a] --> X
                subgraph S[Release candidates waiting for the final sign off]
                    X[x]
                end
            """
            : """
            flowchart TD
                subgraph S[Release candidates waiting for the final sign off]
                    X[x]
                end
            """
        let layout = renderer.layout(parser.parse(source), configuration: .default(maxWidth: 2_000))
        let cluster = try #require(layout.subgraphFrames["S"])
        let box = renderer.boundingBox(layout)
        var content = CGRect(origin: .zero, size: layout.graphResult.totalSize).union(cluster)
        for point in layout.graphResult.edgePaths.flatMap(\.points) {
            // The renderer's margin around edge ink: 0.7 em at 14pt.
            content = content.union(CGRect(x: point.x, y: point.y, width: 0, height: 0).insetBy(dx: -9.8, dy: -9.8))
        }
        let padding = (box.width - content.width) / 2
        let left = Int((cluster.minX - content.minX + padding).rounded(.down)) - 1
        let right = Int((cluster.maxX - content.minX + padding).rounded(.up)) + 1
        let top = Int(cluster.minY - content.minY + padding)
        try #require(left > 2 || right < Int(box.width) - 2, "the canvas has room beside the cluster")

        let width = Int(box.width.rounded(.up))
        let height = Int(box.height.rounded(.up))
        let ctx = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)
        renderer.draw(layout, in: ctx, at: .zero)
        let pixels = try #require(ctx.data).assumingMemoryBound(to: UInt8.self)

        // The title band is the cluster's top rows; nothing in them may be
        // painted beside the cluster.
        var spilled = 0
        for y in max(0, top)..<min(height, top + 24) {
            for x in 0..<width where x < left || x > right {
                if pixels[y * width * 4 + x * 4 + 3] != 0 { spilled += 1 }
            }
        }
        #expect(spilled == 0, "\(spilled) title pixels outside cluster \(cluster) in a \(box) canvas")
    }

    private struct OverlappingTrunk {
        let coord: CGFloat
        let overlap: ClosedRange<CGFloat>
    }

    /// Bent TD branches share one horizontal bus. A branch aligned straight
    /// under its parent has no bend, but must still pass through that bus line.
    private func expectOneBus(_ paths: [GraphLayoutEdgePath]) {
        let bent = paths.filter { !axisSegments($0, horizontal: true).isEmpty }
        let straight = paths.filter { axisSegments($0, horizontal: true).isEmpty }
        #expect(bent.count >= 2, "paths=\(paths.map(\.points))")
        guard let bus = sharedOverlappingTrunk(of: bent, horizontal: true) else {
            Issue.record("Bent branches should share a bus, paths=\(paths.map(\.points))")
            return
        }
        for path in straight {
            let ys = path.points.map(\.y)
            #expect(
                (ys.min() ?? 0) <= bus.coord && bus.coord <= (ys.max() ?? 0),
                "Straight branch should cross the bus at y=\(bus.coord), path=\(path.points)"
            )
        }
    }

    private func sharedOverlappingTrunk(
        of paths: [GraphLayoutEdgePath],
        horizontal: Bool
    ) -> OverlappingTrunk? {
        guard let first = paths.first else { return nil }
        for candidate in axisSegments(first, horizontal: horizontal) {
            let ranges = paths.compactMap { path -> ClosedRange<CGFloat>? in
                axisSegments(path, horizontal: horizontal)
                    .first { abs($0.coord - candidate.coord) < 1 }?
                    .range
            }
            guard ranges.count == paths.count, let overlap = connectedUnion(ranges) else { continue }
            return OverlappingTrunk(coord: candidate.coord, overlap: overlap)
        }
        return nil
    }

    private func axisSegments(
        _ path: GraphLayoutEdgePath,
        horizontal: Bool
    ) -> [(coord: CGFloat, range: ClosedRange<CGFloat>)] {
        zip(path.points, path.points.dropFirst()).compactMap { first, second in
            if horizontal {
                guard abs(first.y - second.y) < 0.6, abs(first.x - second.x) > 2 else { return nil }
                return (first.y, ClosedRange(uncheckedBounds: (min(first.x, second.x), max(first.x, second.x))))
            }
            guard abs(first.x - second.x) < 0.6, abs(first.y - second.y) > 2 else { return nil }
            return (first.x, ClosedRange(uncheckedBounds: (min(first.y, second.y), max(first.y, second.y))))
        }
    }

    private func connectedUnion(_ ranges: [ClosedRange<CGFloat>]) -> ClosedRange<CGFloat>? {
        guard !ranges.isEmpty else { return nil }
        let sorted = ranges.sorted { $0.lowerBound < $1.lowerBound }
        var start = sorted[0].lowerBound
        var end = sorted[0].upperBound
        for range in sorted.dropFirst() {
            if range.lowerBound > end + 0.5 { return nil }
            start = min(start, range.lowerBound)
            end = max(end, range.upperBound)
        }
        return start...end
    }

    private func axisSegmentRange(
        _ path: GraphLayoutEdgePath,
        horizontal: Bool,
        coord: CGFloat
    ) -> ClosedRange<CGFloat>? {
        axisSegments(path, horizontal: horizontal).first { abs($0.coord - coord) < 1 }?.range
    }

    private func rangesOverlap(_ a: ClosedRange<CGFloat>, _ b: ClosedRange<CGFloat>) -> Bool {
        a.lowerBound <= b.upperBound + 0.5 && b.lowerBound <= a.upperBound + 0.5
    }

    private func horizontalSegmentXs(at y: CGFloat, path: GraphLayoutEdgePath) -> [CGFloat] {
        guard let range = axisSegmentRange(path, horizontal: true, coord: y) else { return [] }
        return [range.lowerBound, range.upperBound]
    }

    private func measuredEdgeLabel(_ text: String, fontSize: CGFloat) -> CGSize {
        let labelFontSize = fontSize * 0.85
        let font = CTFontCreateWithName("Helvetica" as CFString, labelFontSize, nil)
        return MermaidTextUtils.measureText(text, font: font, fontSize: labelFontSize)
    }

    private func siblingGap(_ first: CGRect, _ second: CGRect, _ third: CGRect) -> CGFloat {
        let rects = [first, second, third].sorted { $0.midX < $1.midX }
        return min(rects[1].minX - rects[0].maxX, rects[2].minX - rects[1].maxX)
    }

    private struct EdgeDecoration {
        let path: GraphLayoutEdgePath
        let label: String?
        let labelRect: CGRect?
        let arrowRect: CGRect
    }

    private func assertEveryPathClearsOtherLabelsAndArrowheads(
        _ layout: MermaidFlowchartRenderer.FlowchartLayout,
        among paths: [GraphLayoutEdgePath]? = nil,
        expectedLabelCount: Int? = nil
    ) {
        let labelRects = drawnLabelRects(layout)
        let decorations = layout.graphResult.edgePaths.enumerated().compactMap { index, path -> EdgeDecoration? in
            guard path.points.count >= 2 else { return nil }
            if let paths, !paths.contains(where: {
                $0.from == path.from && $0.to == path.to && $0.points == path.points
            }) {
                return nil
            }
            let key = index < layout.edgeKeys.count ? layout.edgeKeys[index] : "\(path.from)->\(path.to)"
            let label = layout.edgeLabels[key]
            return EdgeDecoration(
                path: path,
                label: label,
                labelRect: label == nil ? nil : labelRects[index],
                arrowRect: arrowheadRect(path, fontSize: layout.fontSize)
            )
        }
        if let expectedLabelCount {
            #expect(decorations.compactMap(\.label).count == expectedLabelCount)
        }
        for (index, decoration) in decorations.enumerated() {
            if let label = decoration.label, let rect = decoration.labelRect {
                #expect(
                    !rect.intersects(decoration.arrowRect.insetBy(dx: -1, dy: -1)),
                    "Label '\(label)' overlaps arrowhead of \(decoration.path.from)->\(decoration.path.to)"
                )
                for (nodeId, nodeRect) in layout.graphResult.nodePositions
                    where nodeId != decoration.path.from && nodeId != decoration.path.to {
                    #expect(
                        !rect.intersects(nodeRect.insetBy(dx: 2, dy: 2)),
                        "Label '\(label)' overlaps node \(nodeId)"
                    )
                }
            }
            for (otherIndex, other) in decorations.enumerated() where otherIndex != index {
                if let label = other.label, let rect = other.labelRect {
                    #expect(
                        !pathCrossesInterior(decoration.path, rect: rect),
                        "Path \(decoration.path.from)->\(decoration.path.to) crosses label '\(label)' of \(other.path.from)->\(other.path.to)"
                    )
                    if let ownRect = decoration.labelRect {
                        #expect(
                            !ownRect.intersects(rect.insetBy(dx: 1, dy: 1)),
                            "Labels overlap at \(ownRect) vs \(rect)"
                        )
                    }
                }
                let tip = decoration.path.points.last ?? .zero
                let otherTip = other.path.points.last ?? .zero
                let sameDestinationTip = abs(tip.x - otherTip.x) < 0.6 && abs(tip.y - otherTip.y) < 0.6
                if !sameDestinationTip {
                    #expect(
                        !pathCrossesInterior(decoration.path, rect: other.arrowRect),
                        "Path \(decoration.path.from)->\(decoration.path.to) crosses arrowhead of \(other.path.from)->\(other.path.to)"
                    )
                }
            }
        }
    }

    private func pathCrossesInterior(_ path: GraphLayoutEdgePath, rect: CGRect) -> Bool {
        let ink = inkPoints(path)
        return zip(ink, ink.dropFirst()).contains {
            segmentCrossesInterior($0.0, $0.1, rect: rect)
        }
    }

    /// The edge as drawn: a cubic curve sampled densely, else its points.
    private func inkPoints(_ path: GraphLayoutEdgePath) -> [CGPoint] {
        guard path.isCubic, path.points.count == 4 else { return path.points }
        let p = path.points
        return (0 ... 48).map { step in
            let t = CGFloat(step) / 48, u = 1 - t
            let a = u * u * u, b = 3 * u * u * t, c = 3 * u * t * t, d = t * t * t
            return CGPoint(
                x: a * p[0].x + b * p[1].x + c * p[2].x + d * p[3].x,
                y: a * p[0].y + b * p[1].y + c * p[2].y + d * p[3].y
            )
        }
    }

    /// Each labelled edge's drawn label rect by edge index, in layout
    /// coordinates: the label's tap region, which is the rect the label is
    /// painted in, shifted back by the drawing's offset.
    private func drawnLabelRects(_ layout: MermaidFlowchartRenderer.FlowchartLayout) -> [Int: CGRect] {
        let regions = layout.semanticRegions
        // The drawing offset, from a node whose hit shape fills its box.
        var offset: CGPoint?
        for (id, rect) in layout.graphResult.nodePositions {
            guard let region = regions.first(where: { $0.targetID == MermaidSemanticID.node(id) }) else { continue }
            let bounds: CGRect
            switch region.geometry {
            case .rectangle(let box): bounds = box
            case .path(let path): bounds = path.bounds
            default: continue
            }
            if abs(bounds.width - rect.width) < 0.5, abs(bounds.height - rect.height) < 0.5 {
                offset = CGPoint(x: bounds.minX - rect.minX, y: bounds.minY - rect.minY)
                break
            }
        }
        guard let offset else { return [:] }
        let edgeIDs = MermaidSemanticID.edgeIDs(for: layout.flowchart.edges)
        var result: [Int: CGRect] = [:]
        for (index, id) in edgeIDs.enumerated() {
            for region in regions where region.targetID == id {
                if case .rectangle(let rect) = region.geometry {
                    result[index] = rect.offsetBy(dx: -offset.x, dy: -offset.y)
                }
            }
        }
        return result
    }

    private func segmentCrossesInterior(_ first: CGPoint, _ second: CGPoint, rect: CGRect) -> Bool {
        let epsilon: CGFloat = 0.1
        if abs(first.y - second.y) < epsilon {
            return first.y > rect.minY + epsilon && first.y < rect.maxY - epsilon
                && max(first.x, second.x) > rect.minX + epsilon
                && min(first.x, second.x) < rect.maxX - epsilon
        }
        if abs(first.x - second.x) < epsilon {
            return first.x > rect.minX + epsilon && first.x < rect.maxX - epsilon
                && max(first.y, second.y) > rect.minY + epsilon
                && min(first.y, second.y) < rect.maxY - epsilon
        }
        return segmentCrossesBand(first, second, rect: rect)
    }

    private func arrowheadRect(_ path: GraphLayoutEdgePath, fontSize: CGFloat) -> CGRect {
        let size = fontSize * 0.6
        let tip = path.points.last ?? .zero
        return CGRect(x: tip.x - size, y: tip.y - size, width: size * 2, height: size * 2)
    }

    private func pathLength(_ path: GraphLayoutEdgePath) -> CGFloat {
        zip(path.points, path.points.dropFirst()).reduce(0) {
            $0 + abs($1.0.x - $1.1.x) + abs($1.0.y - $1.1.y)
        }
    }

    private func segmentCrossesBand(_ first: CGPoint, _ second: CGPoint, rect: CGRect) -> Bool {
        let samples = max(4, Int(hypot(second.x - first.x, second.y - first.y) / 2))
        for step in 1..<samples {
            let t = CGFloat(step) / CGFloat(samples)
            let point = CGPoint(
                x: first.x + (second.x - first.x) * t,
                y: first.y + (second.y - first.y) * t
            )
            if point.x > rect.minX + 0.1 && point.x < rect.maxX - 0.1
                && point.y > rect.minY + 0.1 && point.y < rect.maxY - 0.1 {
                return true
            }
        }
        return false
    }

    private func edgeEntersOrLeaves(
        _ path: GraphLayoutEdgePath,
        subgraph: CGRect,
        positions: [String: CGRect]
    ) -> Bool {
        guard let from = positions[path.from], let to = positions[path.to] else { return false }
        let fromInside = subgraph.insetBy(dx: 1, dy: 1).contains(CGPoint(x: from.midX, y: from.midY))
        let toInside = subgraph.insetBy(dx: 1, dy: 1).contains(CGPoint(x: to.midX, y: to.midY))
        return fromInside != toInside
    }
}
