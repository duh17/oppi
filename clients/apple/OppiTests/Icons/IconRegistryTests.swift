import Testing
import UIKit
@testable import Oppi

/// The icon registry's declarations are complete: every role draws, ids are stable and unique, and the Sketch set
/// names real symbols and real assets.
@Suite("Icon registry")
struct IconRegistryTests {
    @Test func everyRoleNamesAnSFSymbolOnThisOS() {
        let missing = IconRole.allCases.filter { UIImage(systemName: $0.appleName) == nil }
        #expect(missing.isEmpty, "roles whose SF Symbol does not exist: \(missing)")
    }

    @Test func roleIdsAreUniqueFamilyNames() {
        let ids = IconRole.allCases.map(\.rawValue)
        #expect(Set(ids).count == ids.count)
        let shape = /^[a-z]+\.[a-z][A-Za-z0-9]*$/
        let malformed = ids.filter { $0.wholeMatch(of: shape) == nil }
        #expect(malformed.isEmpty, "ids not shaped family.name: \(malformed)")
    }

    @Test func everySketchOverrideReplacesARealSymbolWithASymbolAsset() {
        for (symbol, asset) in IconSet.overrides {
            #expect(UIImage(systemName: symbol) != nil, "\(symbol) is no SF Symbol, so nothing ever resolves to \(asset)")
            #expect(UIImage(named: asset)?.isSymbolImage == true, "\(asset) is not a symbol image in the app's asset catalog")
        }
    }

    /// The extensions that compile `IconSet` resolve an override from their own bundle, so each must ship the
    /// Sketch symbols too (`Shared/Icons/Icons.xcassets`); without them a swapped icon draws nothing there.
    @Test(arguments: ["OppiActivityExtension", "OppiControlWidget", "OppiShareExtension"])
    func everySketchOverrideLoadsInsideTheExtension(_ name: String) throws {
        let plugIns = try #require(Bundle.main.builtInPlugInsURL)
        let bundle = try #require(Bundle(url: plugIns.appendingPathComponent("\(name).appex")), "\(name) is not embedded")
        for asset in IconSet.overrides.values {
            #expect(UIImage(named: asset, in: bundle, with: nil)?.isSymbolImage == true, "\(asset) is not a symbol image in \(name)")
        }
    }

    /// The chat set names real symbols and real assets, and its wrench is one, so a chat never draws nothing.
    @Test func everyChatDrawingReplacesARealSymbolWithASymbolAsset() {
        for (symbol, asset) in IconSet.chat {
            #expect(UIImage(systemName: symbol) != nil, "\(symbol) is no SF Symbol, so nothing ever resolves to \(asset)")
            #expect(UIImage(named: asset)?.isSymbolImage == true, "\(asset) is not a symbol image in the app's asset catalog")
        }
        #expect(UIImage(named: IconSet.chatFallback)?.isSymbolImage == true)
        for (symbol, asset) in IconSet.overrides {
            #expect(IconSet.chat[symbol] == asset, "the chat draws \(symbol) unlike the rest of the app")
        }
    }

    /// The roles the chat animates (the terminal glyph's states, the working mark's `statusRunning`) have their own
    /// chat drawing, never the wrench, and only the chat draws them: the rest of the app keeps Apple's art. Their
    /// motions (`ChatIconMotion`) move the whole one-layer symbol; none needs layered art.
    @Test func rolesDrawnWithAnEffectHaveChatArtOnly() {
        let animated = Set(SessionStatusKind.allCases.map(\.terminalIcon) + [.statusRunning])
        let undrawn = animated.filter { IconSet.chat[$0.appleName] == nil }
        #expect(undrawn.isEmpty, "animated chat roles that would draw the wrench: \(undrawn)")
        let overridden = animated.filter { IconSet.overrides[$0.appleName] != nil }
        #expect(overridden.isEmpty, "animated chat roles the whole app overrides: \(overridden)")
    }

    /// Every status a chat row or card names has its own drawing: a status never falls back to the wrench.
    @Test func everyChatStatusHasItsOwnDrawing() {
        let roles: [IconRole] = [
            .statusRunning, .statusDone, .statusFailed, .statusInterrupted, .statusSkipped, .statusWarning,
            .statusError, .statusInfo, .statusThinking, .statusCompacting, .statusRetrying, .statusNotice,
            .toolCalls, .entityBranch, .entityMessageQueue, .fileData, .fileImage, .fileAudio, .fileVideo, .fileCode,
        ]
        let undrawn = roles.filter { IconSet.chat[$0.appleName] == nil }
        #expect(undrawn.isEmpty, "chat roles that would draw the wrench: \(undrawn)")
    }

    /// Reduce Motion stops every chat icon motion; with it off, each runs as asked.
    @Test func chatMotionRunsOnlyWithoutReduceMotion() {
        for motion: ChatIconMotion in [.pulse, .bounce, .wiggle, .periodicWiggle] {
            #expect(motion.resolved(reduceMotion: false) == motion)
            #expect(motion.resolved(reduceMotion: true) == ChatIconMotion.none)
        }
    }

    /// The terminal glyph: a finished check and a new block bounce once in the floating controls, an error
    /// wiggles once, the blocked card wiggles every 3 seconds, and the quiet styles never move.
    @Test func terminalGlyphMotionByStyleAndState() {
        typealias Mark = SSHTerminalStatusMarkView
        #expect(Mark.motion(entering: .done, style: .toolbar) == .bounce)
        for blocked: SessionStatusKind in [.needsApproval, .question, .signIn] {
            #expect(Mark.motion(entering: blocked, style: .toolbar) == .bounce)
            #expect(Mark.motion(entering: blocked, style: .banner) == .periodicWiggle)
        }
        #expect(Mark.motion(entering: .error, style: .toolbar) == .wiggle)
        #expect(Mark.motion(entering: .idle, style: .toolbar) == ChatIconMotion.none)
        for kind in SessionStatusKind.allCases {
            #expect(Mark.motion(entering: kind, style: .row) == ChatIconMotion.none)
            #expect(Mark.motion(entering: kind, style: .detail) == ChatIconMotion.none)
        }
    }

    /// A running tool row pulses; a finished one stays still.
    @Test func onlyARunningToolRowPulses() {
        #expect(ToolTimelineRowStatusAppearance.make(isDone: false, isError: false).motion == .pulse)
        #expect(ToolTimelineRowStatusAppearance.make(isDone: true, isError: false).motion == ChatIconMotion.none)
        #expect(ToolTimelineRowStatusAppearance.make(isDone: true, isError: true).motion == ChatIconMotion.none)
    }

    /// A chat's working mark draws the chat's art; outside a chat it keeps Apple's.
    @Test @MainActor func onlyTheChatsWorkingMarkDrawsSketchArt() {
        let chat = WorkingMarkView(textStyle: .caption1, inChat: true)
        let app = WorkingMarkView(textStyle: .caption1)
        #expect(chat.image?.isSymbolImage == true)
        #expect(chat.image?.pngData() != UIImage.icon(.statusRunning).pngData(), "the chat's mark draws Apple's art")
        #expect(app.image?.pngData() == UIImage.icon(.statusRunning).pngData())
    }

    /// Info.plist cannot call the registry, so its home-screen quick action names the symbol itself; it must stay
    /// the one its role names.
    @Test func pinnedQuickActionDrawsItsRolesSymbol() throws {
        let items = try #require(Bundle.main.object(forInfoDictionaryKey: "UIApplicationShortcutItems") as? [[String: Any]])
        let pinned = try #require(items.first { ($0["UIApplicationShortcutItemType"] as? String)?.hasSuffix(".pinned") == true })
        #expect(pinned["UIApplicationShortcutItemIconSymbolName"] as? String == IconRole.navPinned.appleName)
    }

    /// Outside a chat, a server name this OS lacks draws no icon, so the row keeps its no-icon layout.
    @Test func unknownServerNameResolvesToNothing() {
        #expect(Icons.image(.symbol("not.a.symbol.name")) == nil)
    }

    /// In a chat, a name without a drawing, SF Symbol or not, draws the wrench; a drawn name draws its own art.
    @Test func chatDrawsTheWrenchForAnyUndrawnName() throws {
        let wrench = try #require(UIImage(named: IconSet.chatFallback)?.pngData())
        #expect(Icons.chatImage(.symbol("not.a.symbol.name")).pngData() == wrench)
        #expect(Icons.chatImage(.symbol("brain")).pngData() == wrench)
        #expect(Icons.chatImage(.symbol("globe")).pngData() != wrench)
        #expect(Icons.chatImage(.symbol("globe")).pngData() == UIImage(named: "sketch-web")?.pngData())
    }
}
