import Foundation
import Testing
import UIKit
@testable import Oppi

@Suite("Dictation words", .serialized)
@MainActor
struct DictationWordsTests {
    private func makeStore(_ defaults: UserDefaults? = nil) -> DictationWordsStore {
        DictationWordsStore(defaults: defaults ?? testUnwrap(UserDefaults(suiteName: "DictationWordsTests.\(UUID().uuidString)")))
    }

    @Test func aPastedListIsKeptAcrossLaunches() throws {
        let defaults = try #require(UserDefaults(suiteName: "DictationWordsTests.\(UUID().uuidString)"))
        let store = makeStore(defaults)
        let added = store.add(lines: "Quill\r\n  Åsa Lindqvist \n\nQuill\n\(String(repeating: "é", count: 129))\nMaple\tStreet")
        #expect(store.words == ["Quill", "Åsa Lindqvist", "Maple Street"])
        #expect(added.count == 3)
        #expect(added.refused.map(\.why) == [.duplicate, .tooLong])
        try store.replace("Quill", with: "Quill Pen")
        #expect(throws: DictationWordsStore.Refusal.duplicate) { try store.replace("Quill Pen", with: "Maple Street") }
        store.remove("Åsa Lindqvist")
        #expect(makeStore(defaults).words == ["Quill Pen", "Maple Street"])
    }

    @Test func theListKeepsADictionarysLimits() {
        let store = makeStore()
        let added = store.add((0 ..< 101).map { "name\($0)" })
        #expect(store.words.count == 100)
        #expect(added.refused.map(\.why) == [.full])
        let long = makeStore()
        long.add((0 ..< 50).map { "\($0)" + String(repeating: "a", count: 198) })
        #expect(long.words.reduce(0) { $0 + $1.utf8.count } <= 8192)
        #expect(long.words.count < 50)
    }

    /// A take keeps every phrase it has today; Words fills what is left.
    @Test func onDeviceTakesGetTheDictionaryThenWords() {
        let store = makeStore()
        #expect(store.adding(to: ["Oppi"]) == ["Oppi"])
        store.add(["Quill", "Oppi"])
        #expect(store.adding(to: ["Oppi", "Pi"]) == ["Oppi", "Pi", "Quill"])
        let full = (0 ..< 100).map { "name\($0)" }
        #expect(store.adding(to: full) == full)
    }

    private func show(_ screen: UIViewController) throws -> UIWindow {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 1000)
        window.rootViewController = UINavigationController(rootViewController: screen)
        window.makeKeyAndVisible()
        return window
    }

    /// What does not fit stays in the field with the reason; what fits is added.
    @Test func addingKeepsWhatWasRefusedInTheField() async throws {
        let store = makeStore()
        let page = DictationWordEditViewController(store: store, word: nil)
        let window = try show(page)
        defer { hideTestWindow(window) }
        func field() -> UITextView? {
            page.view.layoutIfNeeded()
            return (page.indexPath(for: .text).flatMap { page.collectionView.cellForItem(at: $0) } as? SettingsTextViewRowCell)?.textView
        }
        #expect(await waitForMainActorCondition { field() != nil })
        let textView = try #require(field())
        let long = String(repeating: "x", count: 300)
        textView.text = "Quill\n\(long)"
        textView.delegate?.textViewDidChange?(textView)
        page.save()
        #expect(store.words == ["Quill"])
        #expect(page.text == long)
        #expect(page.problem?.contains("too long") == true)
    }

    /// A connected server with phrases offers them, the workspaces' own too; the copy takes the
    /// new ones after the preview and asks the server for nothing but reads.
    @Test func copyFromAServersDictionary() async throws {
        let serverId = "sha256:words-\(UUID().uuidString)"
        let scope = TestURLProtocol.routeScope { request in
            let json: String? = switch (request.httpMethod, request.url?.path) {
            case ("GET", "/dictation/dictionary/global"): #"{"revision":1,"phrases":[]}"#
            case ("GET", "/dictation/dictionary/workspaces/w1"): #"{"revision":1,"phrases":["Oppi","Quill"]}"#
            case ("GET", "/workspaces"): #"{"workspaces":[{"id":"w1","name":"Dev","skills":[],"createdAt":0,"updatedAt":0}]}"#
            default: nil
            }
            return try mockJSONResponse(status: json == nil ? 404 : 200, json: json ?? #"{"error":"not here"}"#, for: request)
        }
        defer { scope.end() }
        let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: makeTestURLProtocolClient(host: "ready-server.test"))
        let store = makeStore()
        store.add(["Quill"])
        let page = DictationWordsViewController(root: root, store: store)
        let window = try show(page)
        defer { hideTestWindow(window) }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { page.indexPath(for: .copy(serverId)) != nil })

        let preview = DictationWordsCopyViewController(store: store, serverName: "mac-studio", phrases: ["Oppi", "Quill"])
        #expect(preview.sections().map(\.items) == [[.new("Oppi")], [.rest("Quill")]])
        #expect(store.words == ["Quill"], "nothing before Copy")
        Router.present(preview, presentation: .sheet.inNavigation(), from: page, theme: root.themeStore)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { preview.viewIfLoaded?.window != nil })
        preview.copyWords()
        #expect(store.words == ["Quill", "Oppi"])
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { page.presentedViewController == nil })
    }
}
