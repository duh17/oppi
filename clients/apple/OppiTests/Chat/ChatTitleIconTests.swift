import Testing
import UIKit
@testable import Oppi

/// The chat title's session menu: the title and its icon open the menu, the
/// menu names the session and its share action when the server has one, its
/// agent action opens the right agent page, and an empty chat names its agent.
@Suite("Chat title icon")
@MainActor
struct ChatTitleIconTests {
    private struct Host {
        let chat: ChatViewController
        let stack: UINavigationController
        let window: UIWindow
    }

    private func makeHost(agent: Bool, cost: Double = 0) async throws -> Host {
        let sessionId = "title-\(UUID().uuidString)"
        let (connection, _) = await makeTestConnection(sessionId: sessionId)
        var session = makeTestSession(id: sessionId, workspaceId: "w1", name: "Review the icon work")
        session.cost = cost
        if agent {
            session.launch = SessionLaunchMetadata(
                agentId: "agent-reviewer",
                agentIcon: .symbol("sparkles", effect: .bounce)
            )
        }
        connection.sessionStore.upsert(session)
        let chat = ChatViewController(sessionId: sessionId, connection: connection, navigation: SceneNavigation())
        let stack = UINavigationController(rootViewController: chat)
        let window = makeSceneWindow()
        window.traitOverrides.appRootEnvironment = makeTestAppRoot()
        window.rootViewController = stack
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        return Host(chat: chat, stack: stack, window: window)
    }

    /// A chat's cost lives in Session Info; the title spends its width on the name.
    @Test func theTitleShowsTheNameWithoutTheSessionsCost() async throws {
        let host = try await makeHost(agent: false, cost: 5.95)
        defer { hideTestWindow(host.window) }
        let control = host.chat.barItems.titleControl
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            host.window.layoutIfNeeded()
            return control.bounds.width > 40
        }, "the title is laid out on the bar: \(control.bounds)")

        let cost = SessionFormatting.costString(5.95)
        #expect(control.accessibilityValue == "Review the icon work")
        #expect(control.accessibilityLabel?.contains(cost) != true)
        let labels = descendants(of: control, UILabel.self).compactMap(\.text)
        #expect(labels.contains("Review the icon work"), "\(labels)")
        #expect(!labels.contains { $0.contains(cost) }, "the title has no cost: \(labels)")
    }

    /// The circle in the title, once the chat has installed its leaves.
    private func titleIcon(of chat: ChatViewController) -> IconChoiceUIView? {
        descendants(of: chat.barItems.titleControl, IconChoiceUIView.self).first
    }

    /// One behavior for the whole title: the icon and the name alike open the
    /// session's menu, whose header names the whole session.
    @Test func theTitleOpensTheSessionMenu() async throws {
        let host = try await makeHost(agent: true)
        defer { hideTestWindow(host.window) }
        let control = host.chat.barItems.titleControl
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            host.window.layoutIfNeeded()
            return control.bounds.width > 40
        }, "the title is laid out on the bar: \(control.bounds)")

        #expect(control.showsMenuAsPrimaryAction, "a tap on the title opens its menu")
        #expect(control.accessibilityIdentifier == "chat.title")
        #expect(control.accessibilityValue == "Review the icon work", "the value carries the whole title")

        let icon = try #require(titleIcon(of: host.chat))
        let circle = control.convert(CGPoint(x: icon.bounds.midX, y: icon.bounds.midY), from: icon)
        #expect(control.hitTest(circle, with: nil) === control, "the circle opens the menu with the title")
        let besideTheName = CGPoint(x: control.bounds.maxX - 2, y: control.bounds.midY)
        #expect(control.hitTest(besideTheName, with: nil) === control, "so does a tap on the name")

        let items = try #require(sessionMenuItems(of: control))
        #expect(items.header == "Review the icon work", "the header names the whole session")
        #expect(
            items.actions == ["Copy Session ID", "Rename", "Edit Agent"],
            "without the server's /share command the menu offers no Share: \(items.actions)"
        )

        host.chat.chatState.slashCommands = [SlashCommand(name: "share", description: "Share session", source: .builtin)]
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            host.window.layoutIfNeeded()
            return sessionMenuItems(of: control)?.actions
                == ["Copy Session ID", "Rename", "Share Session", "Edit Agent"]
        }, "a server that can share lists /share, and the menu offers Share Session")
    }

    @Test func theMenuOpensTheAgentAndNamesPiForPiSessions() async throws {
        for agent in [true, false] {
            let host = try await makeHost(agent: agent)
            defer { hideTestWindow(host.window) }
            let control = host.chat.barItems.titleControl
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
                host.window.layoutIfNeeded()
                return control.menu != nil
            }, "the bar installs the title's menu")

            let items = try #require(sessionMenuItems(of: control))
            #expect(items.actions.last == (agent ? "Edit Agent" : "Pi Settings"))

            // The item's action, through the owner method it calls.
            host.chat.openSessionAgentPage()
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
                if agent {
                    host.stack.topViewController is AgentDetailViewController
                } else {
                    host.stack.topViewController is PiAgentDetailViewController
                }
            }, "the menu's last item opens \(agent ? "the Agent's" : "Pi's") page")
        }
    }

    /// An Agent's empty chat says who it will talk to, and the composer names it
    /// too; the chat with rows under it does neither.
    @Test func theEmptyChatNamesItsAgent() async throws {
        let host = try await makeHost(agent: true)
        defer { hideTestWindow(host.window) }
        host.chat.model.agentGreeting = ChatAgentGreeting(
            name: "Owl",
            description: "Reviews the icon work end to end."
        )

        let hero = ChatEmptyStateView(frame: CGRect(x: 0, y: 0, width: 402, height: 780))
        host.window.addSubview(hero)
        hero.apply(configuration: host.chat.makeTimelineConfiguration(), themeID: .dark)
        host.window.layoutIfNeeded()

        let name = try #require(heroLabel("chat.emptyState.name", in: hero))
        let description = try #require(heroLabel("chat.emptyState.description", in: hero))
        #expect(name.text == "Owl")
        #expect(description.text == "Reviews the icon work end to end.")
        #expect(!name.isHidden && !description.isHidden)
        #expect(host.chat.composerContent.placeholderOverride == "Message Owl")

        host.chat.clearAgentGreeting()
        hero.apply(configuration: host.chat.makeTimelineConfiguration(), themeID: .dark)
        #expect(name.isHidden && description.isHidden, "a chat with no greeting draws only the circle")
        #expect(host.chat.composerContent.placeholderOverride == nil, "the composer says Message… again")
    }
}

/// The title's menu split into what it is: a header naming the session, then the
/// actions under it.
@MainActor
private func sessionMenuItems(of control: ChatTitleControl) -> (header: String?, actions: [String])? {
    guard let menu = control.menu, let header = menu.children.first as? UIMenu else { return nil }
    return (header.title, header.children.compactMap { ($0 as? UIAction)?.title })
}

@MainActor
private func heroLabel(_ identifier: String, in root: UIView) -> UILabel? {
    descendants(of: root, UILabel.self).first { $0.accessibilityIdentifier == identifier }
}

private func descendants<T: UIView>(of root: UIView, _ type: T.Type) -> [T] {
    root.subviews.flatMap { ([$0 as? T].compactMap { $0 }) + descendants(of: $0, type) }
}
