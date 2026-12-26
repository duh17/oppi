import Testing
import UIKit
@testable import Oppi

/// `source` as a stream shows it: `chunkSize` characters more each time.
func streamedPrefixes(of source: String, chunkSize: Int) -> [String] {
    let characters = Array(source)
    var result: [String] = []
    var content = ""
    var offset = 0
    while offset < characters.count {
        let end = min(offset + chunkSize, characters.count)
        content.append(contentsOf: characters[offset..<end])
        offset = end
        result.append(content)
    }
    return result
}

/// Whether two builds show the same, whatever parse made them.
func segmentsEqual(_ lhs: [FlatSegment], _ rhs: [FlatSegment]) -> Bool {
    guard lhs.count == rhs.count else { return false }

    return zip(lhs, rhs).allSatisfy { left, right in
        switch (left, right) {
        case (.text(let leftText), .text(let rightText)):
            return NSAttributedString(leftText).isEqual(to: NSAttributedString(rightText))
        case let (.codeBlock(leftLanguage, leftCode), .codeBlock(rightLanguage, rightCode)):
            return leftLanguage == rightLanguage && leftCode == rightCode
        case let (.table(leftHeaders, leftRows, _), .table(rightHeaders, rightRows, _)):
            return leftHeaders == rightHeaders && leftRows == rightRows
        case (.thematicBreak, .thematicBreak):
            return true
        case let (.image(leftAlt, leftURL, leftSize), .image(rightAlt, rightURL, rightSize)):
            return leftAlt == rightAlt && leftURL == rightURL && leftSize == rightSize
        case let (.mermaidDiagram(leftCode), .mermaidDiagram(rightCode)):
            return leftCode == rightCode
        case let (.latexBlock(leftCode), .latexBlock(rightCode)):
            return leftCode == rightCode
        default:
            return false
        }
    }
}

/// The segments of `markdown` in a session of a server at `baseURL`, with where each stands in the source.
func buildLocatedSegments(_ markdown: String, baseURL: URL) -> FlatSegment.BuildResult {
    FlatSegment.buildWithSourceLineRanges(
        from: parseCommonMarkLocated(markdown),
        themeID: .dark,
        serverID: "server-a",
        workspaceID: "workspace-a",
        sessionID: "session-a",
        serverBaseURL: baseURL,
        mergeAdjacentTextSegments: false
    )
}

/// The player moves with the video's own view, through a slot the screen holds.
@MainActor
func expectPlayerScrollsWithHost(
    _ video: NativeMarkdownVideoView,
    screenParent: UIViewController
) throws {
    let player = try #require(video.debugPlayerControllerForTesting)
    let slot = try #require(video.debugPlayerSlotForTesting)
    #expect(player.view.isDescendant(of: video))
    #expect(slot.view.isDescendant(of: video))
    #expect(player.parent === slot)
    #expect(slot !== screenParent)
    #expect(screenParent.children.contains { $0 === slot })
    #expect(slot.children.contains { $0 === player })
}
