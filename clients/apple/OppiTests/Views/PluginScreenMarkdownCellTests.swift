import Foundation
import Testing
import UIKit
@testable import Oppi

/// A plugin page's `markdown` row reads its files again only when the page says they changed:
/// the same `rev` reads nothing, a new `rev` asks for each file, and another folder is another
/// document, read from there.
@MainActor
@Suite("Plugin screen markdown row")
struct PluginScreenMarkdownCellTests {
    private static let markdown = """
        ```vega-lite
        {"name": "load", "data": {"url": "./load.csv"}, "height": 100, "mark": "line", "encoding": {"x": {"field": "t", "type": "quantitative"}, "y": {"field": "v", "type": "quantitative"}}}
        ```
        """

    /// The host files the row reads, by path.
    private final class HostFiles: @unchecked Sendable {
        private let lock = NSLock()
        private var paths: [String] = []

        func read(_ path: String, holding held: FileVersion?) -> FileRead {
            lock.withLock { paths.append(path) }
            return testFileRead(Data("t,v\n1,2\n2,3\n".utf8), at: path, holding: held)
        }

        var reads: [String] { lock.withLock { paths } }
    }

    private func row(folder: String, rev: String) throws -> PluginScreenRow {
        let json: JSONValue = .object([
            "kind": .string("markdown"), "id": .string("doc"), "markdown": .string(Self.markdown),
            "folder": .string(folder), "rev": .string(rev),
        ])
        return try JSONDecoder().decode(PluginScreenRow.self, from: JSONEncoder().encode(json))
    }

    @Test func aRowReadsItsFilesAgainOnlyForANewRevOrFolder() async throws {
        let files = HostFiles()
        let access = MarkdownResourceAccess(identity: .init(serverID: "server-1"), fetchHostFile: { path, held in
            files.read(path, holding: held)
        })
        let cell = PluginScreenMarkdownCell(frame: CGRect(x: 0, y: 0, width: 390, height: 300))
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        defer { hideTestWindow(window) }
        window.addSubview(cell)
        window.makeKeyAndVisible()
        let first = "/tmp/screens/\(UUID().uuidString)"
        let configure = { (row: PluginScreenRow) in
            cell.configure(row, identifier: "screen.test.list.main.doc", access: access, themeID: .dark)
            cell.layoutIfNeeded()
        }
        let drawn = { timelineAllViews(in: cell).contains { $0.accessibilityIdentifier == "vegaLite.chart.open.load" } }

        try configure(row(folder: first, rev: "1"))
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { cell.layoutIfNeeded(); return drawn() }, "the chart draws")
        let settled = files.reads.count
        #expect(settled >= 1)

        // The page updated something else: the same folder and rev read nothing.
        try configure(row(folder: first, rev: "1"))
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(500)) { files.reads.count == settled })

        // A new rev asks for the file again.
        try configure(row(folder: first, rev: "2"))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { files.reads.count > settled }, "a new rev reads the file")
        #expect(files.reads.last == "\(first)/load.csv")

        // Another folder is another document: its file is read from there.
        let second = "/tmp/screens/\(UUID().uuidString)"
        try configure(row(folder: second, rev: "2"))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { files.reads.contains("\(second)/load.csv") })
    }
}
