import Foundation
import Testing
import UIKit
@testable import Oppi

/// A plugin page's place tile as it reads its item's words: a stand-in title gives way to a web
/// page's own, and an item its sender calls gone draws dimmed, saying why.
@Suite("Place tiles")
@MainActor
struct PlaceTileTests {
    private static let palette = ThemeStore().activeThemeID.palette

    private func content(_ tile: PlaceTile, preview: PinPreview?) throws -> PinTileView.Content {
        let route = try #require(tile.route)
        let place = tile.place(route: route, preview: preview, serverID: nil, connection: nil)
        return PinTileView.Content.make(place: place, kind: try #require(PinKind(route)), preview: preview, palette: Self.palette)
    }

    @Test func aWebPageTitleReplacesOnlyAStandInTitle() throws {
        let link = "oppi://browser?url=https%3A%2F%2Fexample.com%2F"
        let page = PinPreview(title: "Example Domain")
        let standIn = PlaceTile(id: "p", link: link, title: "example.com", titleFromLink: true)
        let named = PlaceTile(id: "p", link: link, title: "Docs")
        #expect(try content(standIn, preview: page).title == "Example Domain")
        #expect(try content(standIn, preview: nil).title == "example.com", "until the page is read, the stand-in shows")
        #expect(try content(named, preview: page).title == "Docs", "a name the sender chose stays")
    }

    @Test func aGoneItemIsDimmedAndSaysWhyOverWhatItsPreviewRead() throws {
        let link = "oppi://file?host=1&path=%7E%2Fnotes%2Fplan.md"
        let gone = PlaceTile(id: "p", link: link, title: "plan.md", subtitle: "Workspace removed", isGone: true)
        let drawn = try content(gone, preview: nil)
        #expect(drawn.isDimmed)
        #expect(drawn.detail == "Workspace removed")
        let there = try content(PlaceTile(id: "p", link: link, title: "plan.md"), preview: nil)
        #expect(!there.isDimmed)
    }
}
