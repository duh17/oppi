import Foundation
import Testing
@testable import Oppi

/// Which stash a terminal's comments live in, and what they say about where they came from.
@Suite("SSH terminal comments")
@MainActor
struct SSHTerminalCommentsTests {
    /// One stash per terminal screen: a host's own terminal, each folder terminal, and each
    /// Rex session, never a pane, so a comment on one pane can go to the agent in another.
    @Test func aStashIsPerTerminalScreenAndARexSessionSharesOneAcrossItsPanes() {
        let host = UUID()
        let plain = SSHTerminalCommentScope.key(profileID: host, folder: nil, rexSession: nil, hostLabel: "alex@mac")
        let folder = SSHTerminalCommentScope.key(profileID: host, folder: "~/oppi", rexSession: nil, hostLabel: "alex@mac · ~/oppi")
        let rex = SSHTerminalCommentScope.key(profileID: host, folder: nil, rexSession: "session:a", hostLabel: "alex@mac · Rex · pi")
        // The screen's label follows the pane on screen; the stash does not.
        let rexOtherPane = SSHTerminalCommentScope.key(profileID: host, folder: nil, rexSession: "session:a", hostLabel: "alex@mac · Rex · logs")
        let otherRex = SSHTerminalCommentScope.key(profileID: host, folder: nil, rexSession: "session:b", hostLabel: "alex@mac · Rex · pi")
        let otherHost = SSHTerminalCommentScope.key(profileID: UUID(), folder: nil, rexSession: nil, hostLabel: "alex@mac")

        let keys = [plain, folder, rex, otherRex, otherHost].compactMap { $0 }
        #expect(keys.count == 5 && Set(keys).count == 5)
        #expect(rex == rexOtherPane)
        // A screen with no saved host is named by its label; with neither, it has no stash.
        #expect(SSHTerminalCommentScope.key(profileID: nil, folder: nil, rexSession: nil, hostLabel: "alex@mac") != nil)
        #expect(SSHTerminalCommentScope.key(profileID: nil, folder: nil, rexSession: nil, hostLabel: " ") == nil)
    }

    /// Staged comments outlive the screen and the app: a new store over the same defaults
    /// (a relaunch, or the terminal reconnected) finds them under the same screen's key only.
    @Test func stagedCommentsSurviveARelaunchUnderTheirScreenOnly() throws {
        let suite = "SSHTerminalCommentsTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = UUID()
        let screen = try #require(SSHTerminalCommentScope.key(profileID: host, folder: nil, rexSession: "session:a", hostLabel: ""))
        let other = try #require(SSHTerminalCommentScope.key(profileID: host, folder: nil, rexSession: "session:b", hostLabel: ""))
        let first = ChatReviewCommentsController(store: ReviewCommentStore(defaults: defaults, keyPrefix: suite))
        first.load(localScopeId: ReviewCommentLocalScope.terminal, sessionId: screen)
        let request = ReviewCommentSelectionRequest(
            selectedText: "FAIL  test/app.test.ts",
            source: ReviewCommentSourceContext(sessionId: screen, surface: .sshTerminal, sourceLabel: "alex@mac \u{00B7} pi")
        )
        #expect(first.save(body: "Look at this.", request: request, localScopeId: ReviewCommentLocalScope.terminal, sessionId: screen) == nil)

        let relaunched = ChatReviewCommentsController(store: ReviewCommentStore(defaults: defaults, keyPrefix: suite))
        relaunched.load(localScopeId: ReviewCommentLocalScope.terminal, sessionId: screen)
        #expect(relaunched.stagedComments.map(\.body) == ["Look at this."])
        #expect(relaunched.stagedComments.first?.reference.source == .terminalOutput)
        #expect(relaunched.stagedComments.first?.reference.label == "alex@mac \u{00B7} pi")
        relaunched.load(localScopeId: ReviewCommentLocalScope.terminal, sessionId: other)
        #expect(relaunched.stagedCount == 0)
    }

    @Test func theLabelNamesTheHostAndThePaneTitleElseTheProgram() {
        #expect(SSHTerminalCommentScope.label(host: "alex@mac", paneTitle: "\u{2733} Fixing the build", program: "claude")
            == "alex@mac \u{00B7} \u{2733} Fixing the build")
        #expect(SSHTerminalCommentScope.label(host: "alex@mac", paneTitle: "  ", program: "claude") == "alex@mac \u{00B7} claude")
        #expect(SSHTerminalCommentScope.label(host: "alex@mac", paneTitle: "", program: nil) == "alex@mac")
    }

    /// The bar's Send and Paste are bar buttons: a symbol alone, no title to
    /// wrap under it when the bar crowds, and the name its VoiceOver reads.
    /// The identifier stays, so the bar's staged-comment state is asked for the
    /// same way.
    @Test func theSendButtonDrawsItsSymbolAloneAndSpeaksItsName() {
        let control = SSHTerminalCommentsControl()
        control.apply(count: 1, delivery: .paste, palette: ThemeRuntimeState.currentPalette(), tint: .white)
        #expect(control.sendButton.configuration?.attributedTitle == nil, "Paste draws no title")
        #expect(control.sendButton.configuration?.image != nil, "Paste keeps its symbol")
        #expect(control.sendButton.accessibilityLabel == "Paste Comments")
        #expect(control.sendButton.accessibilityIdentifier == "sshTerminal.comments.send")

        control.apply(count: 2, delivery: .send, palette: ThemeRuntimeState.currentPalette(), tint: .white)
        #expect(control.sendButton.configuration?.attributedTitle == nil, "Send draws no title")
        #expect(control.sendButton.configuration?.image != nil, "Send keeps its symbol")
        #expect(control.sendButton.accessibilityLabel == "Send Comments")
        #expect(control.sendButton.accessibilityIdentifier == "sshTerminal.comments.send")
    }
}
