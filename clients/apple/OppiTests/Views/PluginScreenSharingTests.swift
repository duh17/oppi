import Foundation
import Testing
import UIKit
@testable import Oppi

/// An answer typed on a server's page while the app asks who may get it: it stays on the page after
/// Not Now, and comes back when iOS ended the app during the question.
@MainActor
@Suite("Plugin screen answers and AI sharing", .serialized)
struct PluginScreenSharingTests {
    private static let server = "sha256:sharing-form"
    private static let page = "answer:r1:print"

    private func field(in screen: PluginScreenViewController) -> UITextView? {
        func below(_ view: UIView) -> [UIView] { view.subviews.flatMap { [$0] + below($0) } }
        screen.setNeedsUpdateProperties()
        screen.updatePropertiesIfNeeded()
        screen.view.layoutIfNeeded()
        screen.collectionView.layoutIfNeeded()
        return below(screen.collectionView).compactMap { $0 as? UITextView }.first
    }

    /// The question's form on `socket`, its page sent.
    private func open(_ factory: ScriptedScreenSocketFactory, _ index: Int, root: AppRootEnvironment) async throws -> (PluginScreenViewController, UIWindow, ScriptedScreenSocket) {
        let screen = PluginScreenViewController(entry: "test.inbox", page: Self.page, title: "", root: root)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        // Pushed, as a person reaches it: a page that is gone goes back to the one before.
        let navigation = UINavigationController(rootViewController: UIViewController())
        navigation.pushViewController(screen, animated: false)
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        let socket = try await factory.socket(index)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { screen.watchId != nil && socket.watched == [Self.page] })
        socket.yield(#"""
        {"type":"value","watch":"\#(try #require(screen.watchId))","value":{"title":"Question","sections":[{"id":"answer","rows":[
        {"kind":"field","id":"answer","placeholder":"Your answer","input":"multiline"}]}],
        "submit":{"title":"Submit","action":"submit","requires":["answer"]}}}
        """#)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { field(in: screen) != nil })
        return (screen, window, socket)
    }

    @Test(.timeLimit(.minutes(1)))
    func aTypedAnswerOutlivesItsQuestion() async throws {
        PluginScreenKeptForm.forget()
        defer { PluginScreenKeptForm.forget() }
        let root = try await makeTestAppRoot(
            readyServerId: Self.server, apiClient: makeTestURLProtocolClient(host: "ready-server.test")
        )
        let connection = try #require(root.coordinator.connection(for: Self.server))
        let factory = ScriptedScreenSocketFactory(pings: [])
        let url = try #require(URL(string: "wss://127.0.0.1:7749/screens/stream"))
        var onDisk: Data?
        let stream = PluginScreenStream(
            endpoint: {
                .init(url: url, token: { "test-token" }, renewer: nil, tlsCertFingerprint: nil, tlsServerName: nil, tunnelRoute: .direct)
            },
            aiSharing: {
                AISharingGate(serverId: Self.server) { _ in
                    onDisk = try? Data(contentsOf: PluginScreenKeptForm.fileURL)
                    return false
                }
            },
            webSocketFactory: factory.makeTransport
        )
        PluginScreenStream._installForTesting(stream, for: connection)

        let (screen, window, socket) = try await open(factory, 0, root: root)
        // As the keyboard does: the field holds the words, and tells the page.
        let input = try #require(field(in: screen))
        input.text = "The left bed"
        input.delegate?.textViewDidChange?(input)
        let submit = try #require(screen.navigationItem.rightBarButtonItems?.compactMap(\.primaryAction).first)
        submit.performWithSender(nil, target: nil)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { socket.acts.count == 1 })
        #expect(!FileManager.default.fileExists(atPath: PluginScreenKeptForm.fileURL.path), "kept only for a question")
        socket.yield(#"{"type":"result","call":"\#(try #require(socket.acts.first?["call"] as? String))","ok":false,"message":"No","code":"ai_sharing_required","sharingRequired":{"provider":"lab","name":"Lab"}}"#)

        // Not Now: the words are still on the page, and nowhere else.
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { onDisk != nil && screen.pending.isEmpty })
        #expect(screen.draft["answer"] == .string("The left bed"))
        #expect(field(in: screen)?.text == "The left bed")
        #expect(screen.failures.values.contains { $0.contains("Nothing was sent") })
        #expect(!FileManager.default.fileExists(atPath: PluginScreenKeptForm.fileURL.path))
        // Left, as a hidden window alone leaves no page.
        screen.navigationController?.setViewControllers([UIViewController()], animated: false)
        hideTestWindow(window)

        // The app ended during the question: the same page has the words again, once.
        try #require(onDisk).write(to: PluginScreenKeptForm.fileURL)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { socket.isCanceled })
        let (again, second, _) = try await open(factory, 1, root: root)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { field(in: again)?.text == "The left bed" })
        #expect(!FileManager.default.fileExists(atPath: PluginScreenKeptForm.fileURL.path))
        hideTestWindow(second)
    }

    @Test func aKeptFormStaysOutOfBackupsAndGoesAfterADay() throws {
        PluginScreenKeptForm.forget()
        defer { PluginScreenKeptForm.forget() }
        let url = PluginScreenKeptForm.fileURL
        let form = PluginScreenKeptForm(server: "a", entry: "test.inbox", scope: "server", page: "one", values: ["answer": .string("The left bed")])
        form.keep()
        #expect(try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)

        PluginScreenKeptForm.forgetOld(now: Date().addingTimeInterval(23 * 3600))
        #expect(FileManager.default.fileExists(atPath: url.path))
        PluginScreenKeptForm.forgetOld(now: Date().addingTimeInterval(25 * 3600))
        #expect(!FileManager.default.fileExists(atPath: url.path))

        // Nor does its own page get one that old.
        form.keep()
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-25 * 3600)], ofItemAtPath: url.path)
        #expect(form.take() == nil)
    }

    /// The question was answered elsewhere: its page says so by ending, or by showing no form.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func aKeptFormGoesOnceItsPageIsSettled(ended: Bool) async throws {
        PluginScreenKeptForm.forget()
        defer { PluginScreenKeptForm.forget() }
        let root = try await makeTestAppRoot(
            readyServerId: Self.server, apiClient: makeTestURLProtocolClient(host: "ready-server.test")
        )
        let connection = try #require(root.coordinator.connection(for: Self.server))
        let factory = ScriptedScreenSocketFactory(pings: [])
        let url = try #require(URL(string: "wss://127.0.0.1:7749/screens/stream"))
        let stream = PluginScreenStream(
            endpoint: {
                .init(url: url, token: { "test-token" }, renewer: nil, tlsCertFingerprint: nil, tlsServerName: nil, tunnelRoute: .direct)
            },
            aiSharing: { AISharingGate(serverId: Self.server) },
            webSocketFactory: factory.makeTransport
        )
        PluginScreenStream._installForTesting(stream, for: connection)
        let (screen, window, socket) = try await open(factory, 0, root: root)
        defer { hideTestWindow(window) }
        var form = try #require(screen.keptForm)
        form.values = ["answer": .string("The left bed")]
        form.keep()
        let watch = try #require(screen.watchId)
        socket.yield(ended
            ? #"{"type":"ended","watch":"\#(watch)","reason":"gone"}"#
            : #"{"type":"value","watch":"\#(watch)","value":{"title":"Question","sections":[{"id":"answer","rows":[{"kind":"value","id":"answer","label":"Answer","value":"Right"}]}]}}"#)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            !FileManager.default.fileExists(atPath: PluginScreenKeptForm.fileURL.path)
        })
    }

    /// Which fields are passwords goes by the page that was sent, though it ended before the question showed.
    @Test(.timeLimit(.minutes(1)))
    func aPasswordIsNeverKept() async throws {
        PluginScreenKeptForm.forget()
        defer { PluginScreenKeptForm.forget() }
        let root = try await makeTestAppRoot(
            readyServerId: Self.server, apiClient: makeTestURLProtocolClient(host: "ready-server.test")
        )
        let connection = try #require(root.coordinator.connection(for: Self.server))
        let factory = ScriptedScreenSocketFactory(pings: [])
        let url = try #require(URL(string: "wss://127.0.0.1:7749/screens/stream"))
        var onDisk: String?
        let stream = PluginScreenStream(
            endpoint: {
                .init(url: url, token: { "test-token" }, renewer: nil, tlsCertFingerprint: nil, tlsServerName: nil, tunnelRoute: .direct)
            },
            aiSharing: {
                AISharingGate(serverId: Self.server) { _ in
                    onDisk = (try? Data(contentsOf: PluginScreenKeptForm.fileURL)).map { String(decoding: $0, as: UTF8.self) }
                    return false
                }
            },
            webSocketFactory: factory.makeTransport
        )
        PluginScreenStream._installForTesting(stream, for: connection)
        let (screen, window, socket) = try await open(factory, 0, root: root)
        defer { hideTestWindow(window) }
        let watch = try #require(screen.watchId)
        func page(_ input: String) -> String {
            #"{"type":"value","watch":"\#(watch)","value":{"title":"Question","sections":[{"id":"answer","rows":["#
                + #"{"kind":"field","id":"answer","input":"multiline"},{"kind":"field","id":"key","input":"\#(input)"}]}],"#
                + #""submit":{"title":"Submit","action":"submit"}}}"#
        }
        socket.yield(page("secret"))
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { screen.content?.sections.first?.rows.count == 2 })
        screen.type("The left bed", into: "answer")
        screen.type("hunter2", into: "key")
        let submit = try #require(screen.navigationItem.rightBarButtonItems?.compactMap(\.primaryAction).first)
        submit.performWithSender(nil, target: nil)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { socket.acts.count == 1 })
        socket.yield(page("text"))
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { screen.content?.sections.first?.rows.last?.input == "text" })
        socket.yield(#"{"type":"result","call":"\#(try #require(socket.acts.first?["call"] as? String))","ok":false,"message":"No","code":"ai_sharing_required","sharingRequired":{"provider":"lab","name":"Lab"}}"#)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { onDisk != nil })
        #expect(onDisk?.contains("The left bed") == true)
        #expect(onDisk?.contains("hunter2") == false)
    }

    @Test func aKeptFormIsGivenToItsOwnPageAlone() {
        PluginScreenKeptForm.forget()
        defer { PluginScreenKeptForm.forget() }
        func form(_ server: String, _ page: String) -> PluginScreenKeptForm {
            PluginScreenKeptForm(server: server, entry: "test.inbox", scope: "server", page: page)
        }
        var kept = form("a", "one")
        kept.values = ["answer": .string("The left bed")]
        kept.keep()
        #expect(form("a", "two").take() == nil && form("b", "one").take() == nil)
        PluginScreenKeptForm.forget(server: "b")
        #expect(form("a", "one").take() == ["answer": .string("The left bed")])
        #expect(form("a", "one").take() == nil)
        kept.keep()
        PluginScreenKeptForm.forget(server: "a")
        #expect(form("a", "one").take() == nil)
    }
}
