import Foundation
import GhosttyVt
import Testing
import UIKit
@testable import Oppi

private func offer(
    context: SSHTerminalBarContext = .plain,
    herdrAvailable: Bool = true,
    openTerminals: Int = 2,
    canBrowseFiles: Bool = true,
    canDictate: Bool = true,
    canAttach: Bool = true,
    program: String = "shell",
    customKeys: [SSHTerminalCustomKey] = [],
    shortcuts: [SSHTerminalKeyAction] = [],
    agentKeys: SSHTerminalAgentKeys = .none
) -> SSHTerminalBarOffer {
    SSHTerminalBarOffer(
        context: context, herdrAvailable: herdrAvailable, openTerminals: openTerminals, canBrowseFiles: canBrowseFiles,
        canDictate: canDictate, canAttach: canAttach,
        program: program, customKeys: customKeys, shortcuts: shortcuts, agentKeys: agentKeys
    )
}

private func actions(of slots: [SSHTerminalBarSlot]) -> [SSHTerminalBarAction] {
    slots.compactMap { if case .action(let action) = $0.content { action } else { nil } }
}

private func isolatedDefaults() -> UserDefaults {
    let name = "SSHTerminalBottomBarTests.\(UUID().uuidString)"
    let defaults = testDefaults(suite: name)
    defaults.removePersistentDomain(forName: name)
    return defaults
}

@Suite("SSH terminal bottom bar layout")
struct SSHTerminalBarPlacementTests {
    @Test func theDefaultBarPutsDictateAndAttachNextToTypeInTerminal() {
        let placement = offer().placement(layout: .defaultValue, capacity: 8)
        #expect(actions(of: placement.bar) == [.keyboard, .dictate, .attach, .herdr, .switcher])
        // Turned-off keys and Paste stay out of the menu; Browse Files Here,
        // which the menu always had, stays in it. Program Shortcuts is off and
        // not offered there either.
        #expect(actions(of: placement.menu) == [.browseFiles])
    }

    /// The terminal's own slot rules over `BarLayout.placement` (whose order,
    /// crowding, and availability rules are `BarPlacementTests`): a shown key
    /// with no room is offered in the menu, a turned-off one is not, and Paste
    /// never is.
    @Test func keysCrowdedOutAreInTheMenuButTurnedOffKeysAndPasteNever() {
        let layout = SSHTerminalBarLayout(
            order: [.action(.escape), .action(.paste), .action(.keyboard), .action(.interrupt), .action(.dictate)],
            shown: [.action(.escape), .action(.paste), .action(.keyboard), .action(.interrupt), .action(.dictate), .action(.switcher)]
        )
        let placement = offer().placement(layout: layout, capacity: 2)
        #expect(actions(of: placement.bar) == [.escape, .paste])
        #expect(actions(of: placement.menu) == [.keyboard, .interrupt, .dictate, .attach, .browseFiles, .herdr, .switcher])

        let none = offer().placement(layout: layout, capacity: 0)
        #expect(none.bar.isEmpty)
        #expect(!actions(of: none.menu).contains(.paste))
    }

    @Test func aRexPaneLeavesHerdrOutAndHerdrTerminalsAndPlainShellsKeepIt() {
        func placement(
            _ layout: SSHTerminalBarLayout = .defaultValue, in context: SSHTerminalBarContext
        ) -> SSHTerminalBarPlacement {
            offer(context: context).placement(layout: layout, capacity: 8)
        }
        #expect(actions(of: placement(in: .rex).bar) == [.keyboard, .dictate, .attach, .switcher])
        #expect(actions(of: placement(in: .herdr).bar) == [.keyboard, .dictate, .attach, .herdr, .switcher])
        #expect(actions(of: placement(in: .plain).bar) == [.keyboard, .dictate, .attach, .herdr, .switcher])

        // The … menu follows: Herdr turned off in the layout is offered there
        // only where its terminal can use it.
        let herdrOff = SSHTerminalBarLayout.defaultValue.setting(.action(.herdr), shown: false)
        #expect(actions(of: placement(herdrOff, in: .rex).menu) == [.browseFiles])
        #expect(actions(of: placement(herdrOff, in: .herdr).menu) == [.browseFiles, .herdr])
        #expect(actions(of: placement(herdrOff, in: .plain).menu) == [.browseFiles, .herdr])
    }

    @Test func theContextComesFromTheTerminalsOwnProgram() {
        #expect(SSHTerminalBarContext(isRexPane: true, command: nil) == .rex)
        #expect(SSHTerminalBarContext(isRexPane: true, command: "herdr") == .rex)
        #expect(SSHTerminalBarContext(isRexPane: false, command: "herdr") == .herdr)
        #expect(SSHTerminalBarContext(isRexPane: false, command: "/Users/me/.local/bin/herdr --attach") == .herdr)
        // Login shells, other multiplexers, and other programs are plain.
        for command in [nil, "", "tmux new -A -s main", "fish", "sh -c 'cd /tmp && herdr'"] {
            #expect(SSHTerminalBarContext(isRexPane: false, command: command) == .plain, "\(command ?? "nil")")
        }
    }

    @Test func reorderingTheShownRowsKeepsTheHiddenOnesPlaceAndChoice() {
        let saved = SSHTerminalBarLayout(
            order: [.action(.keyboard), .action(.herdr), .action(.switcher), .action(.browseFiles), .action(.dictate)],
            shown: [.action(.keyboard), .action(.herdr), .action(.switcher)]
        )
        // A page lists Browse Files Here and the switcher; the person drags Browse first.
        let moved = saved.reordering([.action(.browseFiles), .action(.switcher)])
        #expect(Array(moved.order.prefix(5)) == [.action(.keyboard), .action(.herdr), .action(.browseFiles), .action(.switcher), .action(.dictate)])
        #expect(moved.shown == saved.shown)
        #expect(moved.reordering([.action(.switcher), .action(.browseFiles)]) == saved)
    }
}

@Suite("SSH terminal bottom bar fit")
struct SSHTerminalBarFitTests {
    private let iPhone = UIEdgeInsets.zero
    private let landscape = UIEdgeInsets(top: 0, left: 59, bottom: 21, right: 59)

    @MainActor
    @Test func theOnePillGetsWholeItemsOfTheRoomBetweenBackAndTheTrailingEnd() {
        // iPhone portrait, 393 pt: 12 + Back 36 + 8 on the left and 12 at the
        // edge leave 325 pt, 7 items; … takes one, and the status symbol another.
        #expect(SSHTerminalBottomBar.roomWidth(width: 393, safeInsets: iPhone, rexPanesShown: false) == 325)
        #expect(SSHTerminalBottomBar.capacity(width: 393, safeInsets: iPhone, rexPanesShown: false, fixedItems: 1) == 6)
        #expect(SSHTerminalBottomBar.capacity(width: 393, safeInsets: iPhone, rexPanesShown: false, fixedItems: 2) == 5)
        // The pane switcher's pill and its gap come out of the room.
        let withPanes = SSHTerminalBottomBar.roomWidth(width: 393, safeInsets: iPhone, rexPanesShown: true)
        let expected: CGFloat = 325 - 44 - 8
        #expect(withPanes == expected, "room with the pane switcher: \(withPanes)")
        #expect(SSHTerminalBottomBar.capacity(width: 393, safeInsets: iPhone, rexPanesShown: true, fixedItems: 1) == 5)
        // Landscape safe-area insets take their share.
        #expect(SSHTerminalBottomBar.capacity(width: 852, safeInsets: landscape, rexPanesShown: false, fixedItems: 1) == 14)
        #expect(SSHTerminalBottomBar.capacity(width: 100, safeInsets: iPhone, rexPanesShown: false, fixedItems: 1) == 0)
    }

    @MainActor
    @Test func thePillIsCenteredOnTheScreenAndMovesOnlyWhenItWouldComeCloserThanTheGapToItsNeighbours() {
        let width: CGFloat = 390
        let back = SSHTerminalGlassPill.height + SSHTerminalBottomBar.sideInset
        func clamp(_ pill: CGFloat, rex: Bool) -> CGFloat {
            SSHTerminalBottomBar.pillMinX(pillWidth: pill, viewWidth: width, safeInsets: iPhone, rexPanesShown: rex)
        }
        // Few buttons: centered on the screen, both edges well inside the room.
        #expect(clamp(176, rex: false) == (width - 176) / 2)
        #expect(clamp(176, rex: true) == (width - 176) / 2)
        // Crowded: 7 items fill the room to Back's gap on the left (centered would be 41 pt, 15 pt over Back).
        let full: CGFloat = 7 * 44
        #expect(clamp(full, rex: false) == back + SSHTerminalBottomBar.pillGap)
        // Crowded with the pane switcher's pill: 6 items shift left of center, to its gap.
        let withPanes: CGFloat = 6 * 44
        let shifted = clamp(withPanes, rex: true)
        #expect(shifted < (width - withPanes) / 2)
        #expect(shifted + withPanes == width - SSHTerminalBottomBar.sideInset - SSHTerminalGlassPill.itemWidth - SSHTerminalBottomBar.pillGap)
    }

    @MainActor
    @Test func aPillThatFitsTheCapacityNeverOverlapsBackOrThePaneSwitcherAtAnyWidth() {
        for width in stride(from: CGFloat(320), through: 1032, by: 17) {
            for insets in [iPhone, landscape] {
                for rex in [false, true] {
                    let capacity = SSHTerminalBottomBar.capacity(width: width, safeInsets: insets, rexPanesShown: rex, fixedItems: 1)
                    let pill = CGFloat(capacity + 1) * SSHTerminalGlassPill.itemWidth
                    let minX = SSHTerminalBottomBar.pillMinX(pillWidth: pill, viewWidth: width, safeInsets: insets, rexPanesShown: rex)
                    let backEdge = insets.left + SSHTerminalBottomBar.sideInset + SSHTerminalGlassPill.height
                    let trailing = width - insets.right - SSHTerminalBottomBar.sideInset
                        - (rex ? SSHTerminalGlassPill.itemWidth + SSHTerminalBottomBar.pillGap : 0)
                    #expect(minX >= backEdge + SSHTerminalBottomBar.pillGap, "width \(width), insets \(insets.left), rex \(rex)")
                    #expect(minX + pill <= trailing, "width \(width), insets \(insets.left), rex \(rex)")
                    // And it stays centered whenever centered fits.
                    let centered = (width - pill) / 2
                    if centered >= backEdge + SSHTerminalBottomBar.pillGap, centered + pill <= trailing {
                        #expect(minX == centered, "width \(width), insets \(insets.left), rex \(rex)")
                    }
                }
            }
        }
    }

    /// Whatever fits is a prefix of the shown buttons, whatever overflows is
    /// the rest in order, and the pill that results is never wider than the
    /// room it is centred in.
    @MainActor
    @Test func overflowTakesTheLastButtonsAndTheDrawnOnesFitTheRoom() {
        let all = SSHTerminalBarAction.allCases.map(SSHTerminalBarItem.action)
        let layout = SSHTerminalBarLayout(order: all, shown: Set(all))
        for rexPanesShown in [false, true] {
            let capacity = SSHTerminalBottomBar.capacity(width: 393, safeInsets: .zero, rexPanesShown: rexPanesShown, fixedItems: 2)
            let placement = offer(openTerminals: 2).placement(layout: layout, capacity: capacity)
            #expect(placement.bar.count == capacity)
            #expect(actions(of: placement.bar) == Array(SSHTerminalBarAction.allCases.prefix(capacity)))
            let overflow = SSHTerminalBarAction.allCases.dropFirst(capacity).filter { $0 != .paste }
            #expect(actions(of: placement.menu) == Array(overflow))
            let pillWidth = CGFloat(placement.bar.count + 2) * SSHTerminalGlassPill.itemWidth
            #expect(pillWidth <= SSHTerminalBottomBar.roomWidth(width: 393, safeInsets: .zero, rexPanesShown: rexPanesShown))
        }
    }
}

@Suite("SSH terminal bottom bar saved layout")
struct SSHTerminalBarMigrationTests {
    /// The terminal had a Chat Bar button; Dictate and Attach took over its
    /// jobs, so a bar saved with it gets them next to Type in Terminal, shown
    /// as Chat Bar was, and a later change keeps them there.
    @Test func aSavedChatBarBecomesDictateAndAttachNextToTypeInTerminal() {
        let defaults = isolatedDefaults()
        let prefix = AppIdentifiers.subsystem
        let eof = SSHTerminalCustomKey(name: "EOF", control: true, key: "d", showFor: .all)
        let store = SSHTerminalBarStore(defaults: defaults)
        store.save(eof)
        let key = SSHTerminalBarItem.customKey(eof.id).rawValue
        defaults.set(["keyboard", "browseFiles", "chatBar", key, "herdr"], forKey: "\(prefix).sshTerminal.barItemsOrder")
        defaults.set(["keyboard", "browseFiles", "chatBar", key], forKey: "\(prefix).sshTerminal.barItemsShown")

        let read = store.layout
        let expected: [SSHTerminalBarItem] = [
            .action(.keyboard), .action(.dictate), .action(.attach), .action(.browseFiles), .customKey(eof.id), .action(.herdr),
        ]
        #expect(Array(read.order.prefix(6)) == expected)
        #expect(read.shown == [.action(.keyboard), .action(.dictate), .action(.attach), .action(.browseFiles), .customKey(eof.id)])
        #expect(offer(customKeys: [eof]).placement(layout: read, capacity: 8).bar.map(\.item)
            == [.action(.keyboard), .action(.dictate), .action(.attach), .action(.browseFiles), .customKey(eof.id)])

        // Turning Attach off is saved, and the next read keeps Dictate beside the keyboard.
        store.setLayout(read.setting(.action(.attach), shown: false))
        #expect(defaults.stringArray(forKey: "\(prefix).sshTerminal.barItemsOrder")?.contains("chatBar") == false)
        let reread = SSHTerminalBarStore(defaults: defaults).layout
        #expect(Array(reread.order.prefix(6)) == expected)
        #expect(reread.shown == [.action(.keyboard), .action(.dictate), .action(.browseFiles), .customKey(eof.id)])

        // A bar saved with Chat Bar turned off gets both, turned off.
        defaults.set(["chatBar", "keyboard"], forKey: "\(prefix).sshTerminal.barItemsOrder")
        defaults.set(["keyboard"], forKey: "\(prefix).sshTerminal.barItemsShown")
        let hidden = store.layout
        #expect(Array(hidden.order.prefix(3)) == [.action(.keyboard), .action(.dictate), .action(.attach)])
        #expect(!hidden.isShown(.action(.dictate)) && !hidden.isShown(.action(.attach)))
    }

    @Test func aFreshInstallHasTheDefaultBarAndResetBringsItBack() {
        let defaults = isolatedDefaults()
        let store = SSHTerminalBarStore(defaults: defaults)
        #expect(store.layout == .defaultValue)
        store.setLayout(store.layout.setting(.action(.paste), shown: true))
        #expect(store.layout != store.defaultLayout)
        store.reset()
        #expect(store.layout == .defaultValue)
    }

    @Test func customKeysAndTheirPlaceSurviveAReload() {
        let defaults = isolatedDefaults()
        let store = SSHTerminalBarStore(defaults: defaults)
        let eof = SSHTerminalCustomKey(name: "EOF", control: true, key: "d")
        let next = SSHTerminalCustomKey(name: "Next tab", option: true, shift: true, key: "right", showFor: .agent("claude"))
        store.save(eof)
        store.save(next)
        // New keys go last and are on.
        #expect(Array(store.layout.order.suffix(2)) == [.customKey(eof.id), .customKey(next.id)])
        #expect(store.layout.isShown(.customKey(eof.id)))
        // The person moves one up front and turns the other off.
        store.setLayout(store.layout
            .reordering([.customKey(next.id), .customKey(eof.id)])
            .setting(.customKey(eof.id), shown: false))

        let reloaded = SSHTerminalBarStore(defaults: defaults)
        #expect(reloaded.customKeys == [eof, next])
        #expect(Array(reloaded.layout.order.suffix(2)) == [.customKey(next.id), .customKey(eof.id)])
        #expect(reloaded.layout.isShown(.customKey(next.id)))
        #expect(!reloaded.layout.isShown(.customKey(eof.id)))

        // Editing keeps the key's id and place; deleting drops it from the list.
        var renamed = eof
        renamed.name = "Quit"
        reloaded.save(renamed)
        #expect(reloaded.customKeys.map(\.name) == ["Quit", "Next tab"])
        #expect(Array(reloaded.layout.order.suffix(2)) == [.customKey(next.id), .customKey(eof.id)])
        reloaded.delete(eof.id)
        #expect(reloaded.customKeys == [next])
        #expect(!reloaded.layout.order.contains(.customKey(eof.id)))
        // Reset keeps the person's own keys.
        reloaded.reset()
        #expect(reloaded.layout.order.contains(.customKey(next.id)))
    }
}

@Suite("SSH terminal custom keys")
@MainActor
struct SSHTerminalCustomKeyTests {
    /// What the terminal writes for the key, as the channel's `keys` does.
    private func bytes(_ key: SSHTerminalCustomKey, engine: SSHTerminalEngine) -> Data {
        key.strokes.reduce(into: Data()) { bytes, stroke in
            bytes.append(engine.key(stroke.key, text: stroke.text, modifiers: stroke.modifiers))
        }
    }

    private func key(_ spec: String) -> SSHTerminalCustomKey {
        var key = SSHTerminalCustomKey()
        let parts = spec.split(separator: "+").map(String.init)
        key.control = parts.contains("ctrl")
        key.option = parts.contains("alt")
        key.shift = parts.contains("shift")
        key.key = parts.last ?? ""
        return key
    }

    @Test func aKeyEncodesLikeTheKeyboardBarsKeys() throws {
        let engine = try SSHTerminalEngine { _ in }
        #expect(bytes(key("ctrl+d"), engine: engine) == Data([0x04]))
        #expect(bytes(key("ctrl+c"), engine: engine) == Data([0x03]))
        #expect(bytes(key("x"), engine: engine) == Data("x".utf8))
        #expect(bytes(key("shift+d"), engine: engine) == Data("D".utf8))
        #expect(bytes(key("alt+enter"), engine: engine) == Data("\u{1b}\r".utf8))
        #expect(bytes(key("escape"), engine: engine) == Data([0x1b]))
        #expect(bytes(key("tab"), engine: engine) == Data("\t".utf8))
        #expect(bytes(key("f1"), engine: engine) == Data("\u{1b}OP".utf8))
        #expect(bytes(key("f5"), engine: engine) == Data("\u{1b}[15~".utf8))
        #expect(bytes(key("f12"), engine: engine) == Data("\u{1b}[24~".utf8))
        #expect(bytes(key("ctrl+f5"), engine: engine) == Data("\u{1b}[15;5~".utf8))
        #expect(bytes(key("pageup"), engine: engine) == Data("\u{1b}[5~".utf8))
        #expect(bytes(key("ctrl+-"), engine: engine) == bytes(key("ctrl+minus"), engine: engine))
    }

    @Test func theKittyKeyboardProtocolChangesTheEncodingTheWayItDoesForOtherKeys() throws {
        let engine = try SSHTerminalEngine { _ in }
        // pi, Claude Code, and Codex ask for it.
        engine.receive(Data("\u{1b}[>1u".utf8))
        #expect(bytes(key("ctrl+d"), engine: engine) == Data("\u{1b}[100;5u".utf8))
        #expect(bytes(key("alt+enter"), engine: engine) == Data("\u{1b}[13;3u".utf8))
        // The strokes are the keymap's own, so they encode as the program's bindings do.
        let ctrlD = try #require(SSHTerminalKeymap.parse("ctrl+d", syntax: .plus))
        #expect(key("ctrl+d").strokes == ctrlD)
    }

    @Test func theCapAndChordNameTheKeyTheWayABarButtonShowsIt() {
        #expect(SSHTerminalCustomKey(name: "EOF", control: true, key: "d").chord == "\u{2303}D")
        // A short name is the cap; a long one falls back to the combination.
        #expect(SSHTerminalCustomKey(name: "EOF", control: true, key: "d").cap == "EOF")
        #expect(SSHTerminalCustomKey(name: "Next window", control: true, key: "d").cap == "\u{2303}D")
        #expect(SSHTerminalCustomKey(control: true, option: true, shift: true, key: "f5").chord == "\u{2303}\u{2325}\u{21E7}F5")
        // Unnamed, the button is spoken as its combination.
        #expect(SSHTerminalCustomKey(control: true, key: "d").displayName == "\u{2303}D")
        #expect(SSHTerminalCustomKey(name: "  Quit \n", key: "q").displayName == "Quit")
    }

    @Test func onlyAKeyTheTerminalCanSendIsValid() {
        #expect(SSHTerminalCustomKey(key: "d").isValid)
        #expect(SSHTerminalCustomKey(key: "7").isValid)
        #expect(SSHTerminalCustomKey(key: "/").isValid)
        for named in SSHTerminalCustomKey.NamedKey.all {
            #expect(SSHTerminalCustomKey(key: named.key).isValid, "\(named.title)")
        }
        #expect(SSHTerminalCustomKey.NamedKey.all.count == 13 + 12)
        for invalid in ["", "!", "é", "ab", " ", "f13"] {
            #expect(!SSHTerminalCustomKey(key: invalid).isValid, "\(invalid.debugDescription)")
        }
    }

    @Test func oneStoredKeyThatDoesNotDecodeDoesNotTakeTheOthersWithIt() throws {
        let defaults = isolatedDefaults()
        let store = SSHTerminalBarStore(defaults: defaults)
        let kept = SSHTerminalCustomKey(name: "EOF", control: true, key: "d")
        let other = SSHTerminalCustomKey(name: "Clear", control: true, key: "l", showFor: .shell)
        // A damaged entry and one with a field another version added in place of ours, between two good ones.
        var entries = try [kept, other].map { try JSONSerialization.jsonObject(with: JSONEncoder().encode($0)) }
        entries.insert(["id": "not-a-uuid", "name": 7], at: 1)
        entries.append(["future": true])
        defaults.set(try JSONSerialization.data(withJSONObject: entries), forKey: "\(AppIdentifiers.subsystem).sshTerminal.barKeys")
        #expect(store.customKeys == [kept, other])
        // Saving another key keeps them, so the next write does not lose what still decodes.
        let added = SSHTerminalCustomKey(name: "Quit", key: "q")
        store.save(added)
        #expect(SSHTerminalBarStore(defaults: defaults).customKeys == [kept, other, added])
    }

    @Test func shiftOnlyTakesALetterOrANamedKey() {
        #expect(SSHTerminalCustomKey(shift: true, key: "d").isValid)
        #expect(SSHTerminalCustomKey(shift: true, key: "tab").isValid)
        #expect(SSHTerminalCustomKey(shift: true, key: "f5").isValid)
        // Shift-1 is `!` and shift-/ is `?`: the keymap cannot say that, so it is not offered.
        for typed in ["1", "/", "-", ";", "["] {
            #expect(!SSHTerminalCustomKey(shift: true, key: typed).isValid, "shift + \(typed)")
            #expect(SSHTerminalCustomKey(key: typed).isValid, "\(typed) alone")
        }
    }

    @Test func aKeySurvivesTheJSONTheStoreWritesAndAnUnsendableOneIsDropped() {
        let store = SSHTerminalBarStore(defaults: isolatedDefaults())
        let keys = [
            SSHTerminalCustomKey(name: "EOF", control: true, key: "d"),
            SSHTerminalCustomKey(name: "Plan", shift: true, key: "tab", showFor: .agent("claude")),
            SSHTerminalCustomKey(name: "Clear", control: true, key: "l", showFor: .shell),
        ]
        keys.forEach(store.save)
        #expect(store.customKeys == keys)
        store.save(SSHTerminalCustomKey(name: "Broken", key: "ab"))
        #expect(store.customKeys == keys, "a key that cannot be sent is not offered")
    }
}

@Suite("SSH terminal bar: what the terminal offers")
struct SSHTerminalBarOfferTests {
    private let eof = SSHTerminalCustomKey(name: "EOF", control: true, key: "d", showFor: .all)
    private let shellOnly = SSHTerminalCustomKey(name: "Clear", control: true, key: "l", showFor: .shell)
    private let piOnly = SSHTerminalCustomKey(name: "Tree", option: true, key: "t", showFor: .agent("pi"))
    private let claudeOnly = SSHTerminalCustomKey(name: "Plan", shift: true, key: "tab", showFor: .agent("claude"))

    private var everyKey: [SSHTerminalCustomKey] { [eof, shellOnly, piOnly, claudeOnly] }

    private func shown(_ keys: [SSHTerminalCustomKey]) -> SSHTerminalBarLayout {
        keys.reduce(SSHTerminalBarLayout.defaultValue) { $0.adding(.customKey($1.id), shown: true) }
    }

    private func names(program: String) -> [String] {
        offer(program: program, customKeys: everyKey)
            .placement(layout: shown(everyKey), capacity: 20).bar
            .compactMap { if case .customKey(let key) = $0.content { key.name } else { nil } }
    }

    @Test func aCustomKeyShowsOnlyForTheProgramItNames() {
        #expect(names(program: "shell") == ["EOF", "Clear"])
        #expect(names(program: "pi") == ["EOF", "Tree"])
        #expect(names(program: "claude") == ["EOF", "Plan"])
        // An agent with no key of its own gets only the ones for every program.
        #expect(names(program: "codex") == ["EOF"])
    }

    @Test func theProgramComesFromTheKeyStripsOwnDetection() {
        // Herdr, and a program that does not report, are the shell.
        #expect(SSHTerminalAgentDetection.keymapProgram(root: nil, app: "") == "shell")
        // A reported agent, with a suffix, is that agent.
        #expect(SSHTerminalAgentDetection.agentName("claude-code") == "claude")
        #expect(SSHTerminalCustomKey.ShowFor.agent("claude").matches(program: "claude"))
        #expect(!SSHTerminalCustomKey.ShowFor.shell.matches(program: "claude"))
        #expect(!SSHTerminalCustomKey.ShowFor.agent("claude").matches(program: "shell"))
        // Every agent the key strips know is a choice, after All programs and Shell.
        let choices = SSHTerminalCustomKey.ShowFor.choices
        #expect(Array(choices.prefix(2)) == [.all, .shell])
        #expect(Set(choices.dropFirst(2)) == Set(SSHTerminalAgentDetection.agentApps.map { .agent($0) }))
        #expect(Array(choices.dropFirst(2).prefix(3)).map(\.title) == ["pi", "Claude Code", "Codex"])
    }

    @Test func aKeyForAnotherProgramIsNeitherDrawnNorInTheMenuEvenWhenTurnedOff() {
        let layout = shown([piOnly]).setting(.customKey(piOnly.id), shown: false)
        let inShell = offer(program: "shell", customKeys: [piOnly]).placement(layout: layout, capacity: 20)
        #expect(!inShell.menu.contains { $0.item == .customKey(piOnly.id) })
        // In pi, the same key turned off is offered in the menu: nothing else has it.
        let inPi = offer(program: "pi", customKeys: [piOnly]).placement(layout: layout, capacity: 20)
        #expect(inPi.menu.contains { $0.item == .customKey(piOnly.id) })
        #expect(!inPi.bar.contains { $0.item == .customKey(piOnly.id) })
    }

    @Test func customKeysFollowTheListsOrderAmongTheBuiltInButtons() {
        let layout = SSHTerminalBarLayout(
            order: [.customKey(eof.id), .action(.keyboard), .action(.dictate)],
            shown: [.customKey(eof.id), .action(.keyboard), .action(.dictate)]
        )
        let placement = offer(customKeys: [eof]).placement(layout: layout, capacity: 20)
        #expect(placement.bar.map(\.item) == [.customKey(eof.id), .action(.keyboard), .action(.dictate)])
    }

    @Test func aKeyThatDoesNotFitGoesToTheMenuAndIsStillSent() throws {
        let placement = offer(customKeys: [eof]).placement(layout: shown([eof]), capacity: 2)
        #expect(placement.bar.map(\.item) == [.action(.keyboard), .action(.dictate)])
        let overflowed = try #require(placement.menu.first { $0.item == .customKey(eof.id) })
        #expect(overflowed.strokes == eof.strokes)
        #expect(overflowed.title == "EOF")
    }

    @Test func programShortcutsAreTheProgramsActionsAndFollowItsKeybindingFile() throws {
        let pi = try #require(SSHTerminalKeymap.profile(for: "pi"))
        let defaults = SSHTerminalKeymap.actions(for: pi, userFile: nil)
        let layout = SSHTerminalBarLayout.defaultValue.setting(.programShortcuts, shown: true)
        let plain = offer(program: "pi", shortcuts: defaults).placement(layout: layout, capacity: 20)
        let shortcuts = plain.bar.filter { $0.item == .programShortcuts }
        #expect(shortcuts.map(\.title) == ["Thinking", "Model", "Tools"])
        #expect(shortcuts.map(\.keyCap) == ["\u{21E7}Tab", "^L", "^O"])

        // The user's own keybinding file, read by the same loader, rebinds Model.
        let overridden = SSHTerminalKeymap.actions(for: pi, userFile: #"{"app.model.select":"ctrl+k"}"#)
        let rebound = offer(program: "pi", shortcuts: overridden).placement(layout: layout, capacity: 20)
        let model = try #require(rebound.bar.first { $0.title == "Model" })
        #expect(model.keyCap == "^K")
        #expect(model.strokes == SSHTerminalKeymap.parse("ctrl+k", syntax: .plus))
        // Unbinding an action removes its button.
        let unbound = SSHTerminalKeymap.actions(for: pi, userFile: #"{"app.model.select":[]}"#)
        let without = offer(program: "pi", shortcuts: unbound).placement(layout: layout, capacity: 20)
        #expect(without.bar.filter { $0.item == .programShortcuts }.map(\.title) == ["Thinking", "Tools"])
    }

    @Test func programShortcutsAreInlineCapsThatOverflowOneAtATimeAndStayOutOfTheMenuWhenOff() throws {
        let claude = try #require(SSHTerminalKeymap.profile(for: "claude"))
        let actions = SSHTerminalKeymap.actions(for: claude, userFile: nil)
        #expect(actions.count == 5)
        let layout = SSHTerminalBarLayout.defaultValue.setting(.programShortcuts, shown: true)
        // Room for Type in Terminal, Dictate, Attach, and three of Claude Code's five shortcuts.
        let crowded = offer(program: "claude", shortcuts: actions).placement(layout: layout, capacity: 6)
        #expect(crowded.bar.filter { $0.item == .programShortcuts }.count == 3)
        // The two that did not fit are in the menu, with the buttons that were never drawn.
        let overflow = crowded.menu.filter { $0.item == .programShortcuts }
        #expect(overflow.map(\.title) == actions.suffix(2).map(\.title))
        // Off, they are not in the menu: the key strips have them.
        let off = offer(program: "claude", shortcuts: actions).placement(layout: .defaultValue, capacity: 20)
        #expect(!(off.bar + off.menu).contains { $0.item == .programShortcuts })
    }

    @Test func aProgramWithNoShortcutsOffersNoProgramShortcutsRow() {
        let layout = SSHTerminalBarLayout.defaultValue.setting(.programShortcuts, shown: true)
        let none = offer(program: "opencode", shortcuts: []).placement(layout: layout, capacity: 20)
        #expect(!(none.bar + none.menu).contains { $0.item == .programShortcuts })
        #expect(!offer(program: "opencode", shortcuts: []).items.contains(.programShortcuts))
    }
}

@Suite("SSH terminal Rex control")
@MainActor
struct SSHTerminalRexControlTests {
    @Test func aRexPaneLeavesOutHerdrAndTheProgramStatusSymbolButHerdrAndPlainShellsKeepTheirs() {
        // The pane switcher's pill is the one Rex control: its panel holds
        // the status, so it is not in the bar.
        #expect(SSHTerminalBarContext.rex.hidden == [.herdr])
        #expect(!SSHTerminalBarContext.rex.showsProgramStatus)
        #expect(SSHTerminalBarContext.plain.hidden.isEmpty && SSHTerminalBarContext.plain.showsProgramStatus)
        #expect(SSHTerminalBarContext.herdr.hidden.isEmpty && SSHTerminalBarContext.herdr.showsProgramStatus)

        let layout = SSHTerminalBarLayout.defaultValue
        let inRex = offer(context: .rex).placement(layout: layout, capacity: 8)
        #expect(actions(of: inRex.bar) == [.keyboard, .dictate, .attach, .switcher])
        #expect(!(inRex.bar + inRex.menu).contains { $0.item == .action(.herdr) })
        // The saved layout is untouched: a plain shell shows Herdr again as it was left.
        #expect(layout.isShown(.action(.herdr)))
        #expect(actions(of: offer(context: .plain).placement(layout: layout, capacity: 8).bar).contains(.herdr))
    }

    @MainActor
    @Test func theIconCarriesTheProgramsStatusTheProgressRingAndHowManyOthersNeedYou() {
        let button = SSHTerminalRexPanesButton()
        let panes: [RexSessionState.Pane] = [.init(blockID: "a", name: "pi"), .init(blockID: "b", name: "shell")]
        let state = RexSessionState(panes: panes, shown: "a", minimap: [])
        let theme = ThemeRuntimeState.currentThemeID()

        button.apply(state: state, tint: .white, status: .none, themeID: theme)
        #expect(button.shownStatus == nil && button.badgeText == nil && button.ring.isHidden)
        #expect(button.accessibilityValue == "pi, 1 of 2")

        // A resting program draws nothing: a quiet pane's icon stays clean.
        button.apply(state: state, tint: .white, status: .init(headline: .idle), themeID: theme)
        #expect(button.shownStatus == nil)

        button.apply(state: state, tint: .white, status: .init(headline: .working), themeID: theme)
        #expect(button.shownStatus == .working)

        let blocked = SSHTerminalRexPillStatus(
            headline: .needsApproval, progress: SSHTerminalProgressReport(state: .set, percent: 40), needsYou: 2
        )
        button.apply(state: state, tint: .white, status: blocked, themeID: theme)
        #expect(button.shownStatus == .needsApproval)
        #expect(button.badgeText == "2")
        #expect(!button.ring.isHidden && button.ring.drawnFraction == 0.4)
        #expect(button.accessibilityValue == "pi, 1 of 2, \(SessionStatusKind.needsApproval.label), Progress 40%, 2 need you")

        button.apply(state: state, tint: .white, status: .init(needsYou: 12), themeID: theme)
        #expect(button.badgeText == "9+")

        // Not a Rex session: the control and its marks go.
        button.apply(state: nil, tint: .white, status: blocked, themeID: theme)
        #expect(button.isHidden && button.shownStatus == nil && button.badgeText == nil)
    }

    // MARK: The panel

    private func record(_ state: ProgramStatusState, kind: ProgramStatusKind? = nil) -> SSHTerminalPaneRecord {
        SSHTerminalPaneRecord(id: "", state: state, kind: kind, app: "pi")
    }

    private func pane(_ id: String, _ records: [SSHTerminalPaneRecord] = []) -> RexSnapshot.Pane {
        RexSnapshot.Pane(blockID: id, label: nil, title: id, pwd: nil, records: records)
    }

    private func session(
        _ id: String, _ label: String?, focused: String? = nil, panes: [RexSnapshot.Pane]
    ) -> RexSnapshot.Session {
        RexSnapshot.Session(
            sessionID: id, label: label, activeWindowID: "\(id).w",
            windows: [RexSnapshot.Window(windowID: "\(id).w", label: nil, focusedBlockID: focused, panes: panes)]
        )
    }

    private var snapshot: RexSnapshot {
        RexSnapshot(sessions: [
            session("s1", "oppi", panes: [pane("a", [record(.working)]), pane("b", [record(.blocked, kind: .permission)])]),
            session("s2", "dotfiles", focused: "d2", panes: [pane("d1"), pane("d2", [record(.blocked, kind: .question)])]),
            session("s3", "  ", panes: [pane("e", [record(.idle)])]),
        ])
    }

    private let state = RexSessionState(
        panes: [.init(blockID: "a", name: "pi"), .init(blockID: "b", name: "claude")], shown: "a", minimap: []
    )

    private var statusRows: [SSHTerminalStatusRow] {
        [SSHTerminalStatusRow(id: "root", status: .working, title: "pi", message: "Refactoring", depth: 0)]
    }

    private func rows(
        _ settings: SSHTerminalRexPanelSettings = .init(),
        state: RexSessionState? = nil,
        snapshot: RexSnapshot? = nil,
        statusRows: [SSHTerminalStatusRow]? = nil
    ) -> [SSHTerminalOverviewSection] {
        SSHTerminalRexPanelContent.sections(
            settings: settings, sessionID: "s1", state: state ?? self.state,
            snapshot: snapshot ?? self.snapshot, statusRows: statusRows ?? self.statusRows
        )
    }

    @Test func thePanelHasThisPaneThePanesOfTheSessionAndTheSessions() throws {
        let sections = rows()
        #expect(sections.map(\.id) == ["thisPane", "panes", "otherSessions"])

        let thisPane = try #require(sections.first { $0.id == "thisPane" })
        #expect(thisPane.rows.map(\.title) == ["This pane", "pi"])
        #expect(thisPane.rows[1].kind == .item(subtitle: "Refactoring", focused: false, status: .known(.working)))

        // Each pane shows its status from the snapshot, its place in the strip,
        // the shown one bold and checked; a tap shows it.
        let panes = try #require(sections.first { $0.id == "panes" })
        #expect(panes.rows.map(\.title) == ["Panes in this session", "pi", "claude", "New Pane"])
        #expect(panes.rows[1].kind == .item(subtitle: "Pane 1 of 2", focused: true, status: .known(.working)))
        #expect(panes.rows[2].kind == .item(subtitle: "Pane 2 of 2", focused: false, status: .known(.needsApproval)))
        #expect(panes.rows[1].isCurrent && !panes.rows[2].isCurrent, "the pane on screen is the row with the check")
        #expect(panes.rows[2].focus == .init(scope: "s1", id: "b", isGroup: false))
        #expect(panes.rows[2].accessibilityID == "sshTerminal.rexPanel.pane.b")
        #expect(panes.rows[3].focus == SSHTerminalRexPanelContent.newPaneFocus)

        // The host's sessions, this terminal's own first and checked, each with
        // its panes and how many need you, and New Session under them.
        let sessions = try #require(sections.first { $0.id == "otherSessions" })
        // A session with a blank name is called Session, as on every Rex list.
        #expect(sessions.rows.map(\.title) == ["Sessions", "oppi", "dotfiles", "Session", "New Session"])
        #expect(sessions.rows[1].isCurrent && !sessions.rows[2].isCurrent, "the session this terminal is in carries the check")
        #expect(sessions.rows[1].kind == .item(subtitle: "2 panes \u{00B7} 1 needs you", focused: false, status: .known(.needsApproval)))
        #expect(sessions.rows[2].kind == .item(subtitle: "2 panes \u{00B7} 1 needs you", focused: false, status: .known(.question)))
        #expect(sessions.rows[3].kind == .item(subtitle: "1 pane", focused: false, status: .known(.idle)))
        // A tap opens the pane Rex types into there, else the first.
        #expect(sessions.rows[1].focus == .init(scope: "s1", id: "a", isGroup: false))
        #expect(sessions.rows[2].focus == .init(scope: "s2", id: "d2", isGroup: false))
        #expect(sessions.rows[3].focus == .init(scope: "s3", id: "e", isGroup: false))
        #expect(sessions.rows[4].focus == SSHTerminalRexPanelContent.newSessionFocus)
    }

    @Test func eachSectionOfThePanelCanBeTurnedOff() {
        var settings = SSHTerminalRexPanelSettings()
        settings.showsThisPane = false
        #expect(rows(settings).map(\.id) == ["panes", "otherSessions"])
        settings.showsPanes = false
        #expect(rows(settings).map(\.id) == ["otherSessions"])
        settings.showsOtherSessions = false
        #expect(rows(settings).isEmpty)
    }

    @Test func thePanelSaysWhatIsMissingInsteadOfDrawingNothing() throws {
        let loading = SSHTerminalRexPanelContent.sections(
            settings: .init(), sessionID: "s1", state: state, snapshot: nil, statusRows: []
        )
        #expect(try #require(loading.first { $0.id == "thisPane" }).rows.map(\.title) == ["This pane", "No program status reported."])
        #expect(try #require(loading.first { $0.id == "otherSessions" }).rows.map(\.title) == ["Sessions", "Loading\u{2026}"])
        let alone = RexSnapshot(sessions: [session("s1", "oppi", panes: [pane("a")])])
        #expect(try #require(rows(snapshot: alone).first { $0.id == "otherSessions" }).rows.map(\.title)
            == ["Sessions", "oppi", "No other sessions.", "New Session"])
    }

    @Test func theBadgeCountsPanesThatNeedYouExceptTheOneOnScreen() {
        func panes(shown: String) -> RexSessionState {
            var state = RexSessionState(
                panes: [.init(blockID: "a", name: "pi"), .init(blockID: "b", name: "claude")], shown: shown, minimap: []
            )
            state.panes[1].records = [record(.blocked, kind: .permission)]
            return state
        }
        // This session's other panes count from Rex's own reports, the host's other sessions from its snapshot (s2/d2 is blocked).
        #expect(SSHTerminalRexPanelContent.needsYou(state: panes(shown: "a"), snapshot: snapshot, sessionID: "s1") == 2)
        #expect(SSHTerminalRexPanelContent.needsYou(state: panes(shown: "b"), snapshot: snapshot, sessionID: "s1") == 1, "the shown pane's own status is on the icon already")
        #expect(SSHTerminalRexPanelContent.needsYou(state: panes(shown: "a"), snapshot: nil, sessionID: "s1") == 1)
        #expect(SSHTerminalRexPanelContent.needsYou(state: nil, snapshot: nil, sessionID: nil) == 0)
    }

    @Test func aPanesOwnRexReportsGiveItsStatusAndTheRowsOfThisPane() throws {
        var live = state
        live.panes[0].records = [record(.working)]
        // The pane's records win over the host snapshot, which was read a moment ago.
        let sections = SSHTerminalRexPanelContent.sections(
            settings: .init(), sessionID: "s1", state: live, snapshot: nil, statusRows: []
        )
        let panes = try #require(sections.first { $0.id == "panes" })
        #expect(panes.rows[1].kind == .item(subtitle: "Pane 1 of 2", focused: true, status: .known(.working)))
        // With none from the terminal's own stream, This pane is read from Rex's records.
        let rows = SSHTerminalRexPanelContent.statusRows(from: [
            SSHTerminalPaneRecord(id: "bash", state: .blocked, kind: .permission, message: "Run it?", app: "claude"),
            SSHTerminalPaneRecord(id: "", state: .working, app: "claude"),
        ])
        #expect(rows.map(\.id) == ["root", "bash"])
        #expect(rows.map(\.status) == [.working, .needsApproval])
        #expect(rows[1].message == "Run it?" && rows[1].depth == 1)
    }

    /// Every row says what it offers, once: each action's id is its row's plus
    /// its own, so two rows' Close never read alike, and the swipe keeps the two
    /// a swipe is for.
    @Test func everyRowOffersItsActionsWithScopedIdentifiers() throws {
        let sections = rows()
        let pane = try #require(sections.first { $0.id == "panes" }?.rows.first { $0.id == "pane|b" })
        #expect(pane.actions.map(\.id) == [
            "sshTerminal.rexPanel.pane.b.interrupt",
            "sshTerminal.rexPanel.pane.b.splitRight",
            "sshTerminal.rexPanel.pane.b.splitDown",
            "sshTerminal.rexPanel.pane.b.closeOtherPanes",
            "sshTerminal.rexPanel.pane.b.closePane",
        ])
        #expect(pane.actions.filter(\.inSwipe).map(\.title) == ["Close Pane"])
        let close = try #require(pane.actions.first { $0.title == "Close Pane" })
        #expect(close.isDestructive && close.runsOnFullSwipe, "a long swipe closes it, asking first where a program would stop")
        #expect(pane.actions.first { $0.title == "Interrupt" }?.isDestructive == false)

        let other = try #require(sections.first { $0.id == "otherSessions" }?.rows.first { $0.id == "session|s2" })
        #expect(other.actions.map(\.id) == [
            "sshTerminal.rexPanel.session.s2.closeSession",
            "sshTerminal.rexPanel.session.s2.renameSession",
        ])
        // Close comes first, so a long swipe closes another session, as on a pane row.
        #expect(other.actions.filter(\.inSwipe).map(\.title) == ["Close Session", "Rename"])
        #expect(other.actions.first?.runsOnFullSwipe == true)
        #expect(!other.actions.contains { $0.title == "Close Other Sessions" }, "another session's row never destroys this one")

        // This terminal's own session offers closing the others, where it means
        // what it says; its swipe is Rename, which never runs on a long swipe.
        let mine = try #require(sections.first { $0.id == "otherSessions" }?.rows.first { $0.id == "session|s1" })
        #expect(mine.actions.map(\.id) == [
            "sshTerminal.rexPanel.session.s1.renameSession",
            "sshTerminal.rexPanel.session.s1.closeOtherSessions",
        ])
        #expect(mine.actions.filter(\.inSwipe).map(\.title) == ["Rename"])
        #expect(mine.actions.first?.runsOnFullSwipe == false)

        // The rows that only open, and the two that make something, offer no actions.
        #expect(sections.flatMap(\.rows).filter { $0.kind == .placeholder || $0.kind == .action(symbol: "plus") }.allSatisfy { $0.actions.isEmpty })
    }

    /// A session whose last pane closed keeps its row but has no pane to open,
    /// so the row has no focus: its actions act on the session the row itself
    /// names, never on the session this terminal is in.
    @Test func aSessionWithNoPanesActsOnItsOwnSession() async throws {
        let empty = RexSnapshot.Session(sessionID: "s4", label: "empty", activeWindowID: "s4.w", windows: [])
        let snapshot = RexSnapshot(sessions: [empty, session("s1", "oppi", panes: [pane("a")])])
        let sections = SSHTerminalRexPanelContent.sections(
            settings: .init(), sessionID: "s1", state: nil, snapshot: snapshot, statusRows: []
        )
        let row = try #require(sections.first { $0.id == "otherSessions" }?.rows.first { $0.id == "session|s4" })
        #expect(row.focus == nil, "a session with no panes has nowhere to go")
        let target = try #require(SSHTerminalRexPanelTarget(row: row))
        #expect(target.sessionID == "s4" && target.blockID == nil, "the row's own session, not this terminal's")
        #expect(row.actions.contains { $0.title == "Close Session" } && row.actions.contains { $0.title == "Rename" })

        // A row that names no session acts on nothing, and keeps the panel quiet.
        var asked = 0
        let content = SSHTerminalRexPanelContent(
            monitor: RexMonitor(), settings: .init(), sessionID: "s1",
            sessionState: { nil }, statusRows: { [] },
            perform: { _, _ in asked += 1; return false }
        )
        let heading = try #require(rows().first { $0.id == "panes" }?.rows.first)
        #expect(SSHTerminalRexPanelTarget(row: heading) == nil)
        let close = SSHTerminalRexPanelAction.closeSession.id(row: "sshTerminal.rexPanel.panes.heading")
        #expect(await content.perform(.init(id: close, title: "Close Session", symbol: "xmark.circle"), on: heading) == false)
        #expect(asked == 0, "an action with no session to act on asks nothing of Rex")
    }

    /// One row's action reaches one owner, with the row it was pressed on: the
    /// swipe, the long press, and VoiceOver's action are this same call.
    @Test func aRowActionReachesOneOwnerWithItsRow() async throws {
        var asked: [(action: SSHTerminalRexPanelAction, target: SSHTerminalRexPanelTarget)] = []
        let content = SSHTerminalRexPanelContent(
            monitor: RexMonitor(), settings: .init(), sessionID: "s1",
            sessionState: { self.state }, statusRows: { self.statusRows },
            perform: { action, target in
                asked.append((action, target))
                return action == .splitDown
            }
        )
        let pane = try #require(content.sections.first { $0.id == "panes" }?.rows.first { $0.id == "pane|b" })
        let close = try #require(pane.actions.first { $0.title == "Close Pane" })
        #expect(await content.perform(close, on: pane) == false, "a close keeps the panel up, for Rex's own report")
        #expect(asked.last?.action == .closePane)
        #expect(asked.last?.target == SSHTerminalRexPanelTarget(sessionID: "s1", blockID: "b", row: "pane|b"))

        // The pane a split opens is behind the panel: it closes.
        let split = try #require(pane.actions.first { $0.title == "New Pane Below" })
        #expect(await content.perform(split, on: pane))
        #expect(asked.last?.action == .splitDown)

        // An id this panel did not write names no action, and asks nothing.
        #expect(await content.perform(.init(id: "somebody.else.close", title: "Close", symbol: "xmark.circle"), on: pane) == false)
        #expect(asked.count == 2)
    }

    /// A refusal says so under the rows, with Rex's own words after it.
    @Test func aRefusedActionSaysSoUnderTheRows() async throws {
        struct Refused: LocalizedError { var errorDescription: String? { "no such block" } }
        let content = SSHTerminalRexPanelContent(
            monitor: RexMonitor(), settings: .init(), sessionID: "s1",
            sessionState: { nil }, statusRows: { [] },
            perform: { _, _ in throw Refused() }
        )
        let pane = try #require(rows().first { $0.id == "panes" }?.rows.first { $0.id == "pane|a" })
        let close = try #require(pane.actions.first { $0.title == "Close Pane" })
        #expect(await content.perform(close, on: pane) == false)
        #expect(content.focusFailure == "Could not close the pane. no such block")
    }

    /// Two panes of one kind in one folder are told apart: their place in the
    /// strip, the program in front of the shell, where it works, and the check
    /// on the pane this terminal shows.
    @Test func aPaneRowTellsItsPlaceTheProgramAndTheFolder() throws {
        func pane(_ block: String, title: String, pwd: String?, command: String? = nil) -> RexSnapshot.Pane {
            RexSnapshot.Pane(blockID: block, label: nil, title: title, pwd: pwd, records: [], foreground: command.map { RexPaneForeground(command: $0) })
        }
        // Two shells of one session in one folder, both called the same: the
        // place in the strip and the check tell them apart.
        let shells = RexSessionState(
            panes: [.init(blockID: "a", name: "~/.c/dotfiles"), .init(blockID: "b", name: "~/.c/dotfiles")],
            shown: "a", minimap: []
        )
        let same = RexSnapshot(sessions: [session("s1", "oppi", panes: [
            pane("a", title: "~/.c/dotfiles", pwd: "file://studio/Users/alex/.c/dotfiles"),
            pane("b", title: "~/.c/dotfiles", pwd: "file://studio/Users/alex/.c/dotfiles"),
        ])])
        let identical = try #require(rows(state: shells, snapshot: same).first { $0.id == "panes" })
        #expect(identical.rows[1].title == identical.rows[2].title)
        #expect(identical.rows[1].kind == .item(
            subtitle: "Pane 1 of 2 \u{00B7} ~/.c/dotfiles", focused: true, status: .none
        ))
        #expect(identical.rows[2].kind == .item(
            subtitle: "Pane 2 of 2 \u{00B7} ~/.c/dotfiles", focused: false, status: .none
        ))
        #expect(identical.rows[1].isCurrent && !identical.rows[2].isCurrent)

        // The program running in front of the shell, unless the row says it already.
        let running = RexSnapshot(sessions: [session("s1", "oppi", panes: [
            pane("a", title: "\u{03C0} - oppi", pwd: "file://studio/Users/alex/workspace/oppi", command: "pi"),
            pane("b", title: "claude", pwd: nil, command: "claude"),
        ])])
        let two = try #require(rows(state: shells, snapshot: running).first { $0.id == "panes" })
        #expect(two.rows[1].kind == .item(
            subtitle: "Pane 1 of 2 \u{00B7} pi \u{00B7} ~/workspace/oppi", focused: true, status: .none
        ))
        // A pane already called by its program's name does not say it twice.
        let named = RexSessionState(
            panes: [.init(blockID: "a", name: "pi"), .init(blockID: "b", name: "claude")], shown: "a", minimap: []
        )
        let deduped = try #require(rows(state: named, snapshot: running).first { $0.id == "panes" })
        #expect(deduped.rows[1].kind == .item(subtitle: "Pane 1 of 2 \u{00B7} ~/workspace/oppi", focused: true, status: .none))
        #expect(deduped.rows[2].kind == .item(subtitle: "Pane 2 of 2", focused: false, status: .none))
    }

    /// This pane says what runs where when nothing reports status, and keeps the
    /// plain line when Rex says nothing about it either.
    @Test func thisPaneSaysWhatRunsWhereWhenNothingReportsStatus() throws {
        let pane = RexSnapshot.Pane(
            blockID: "a", label: nil, title: "~/.c/dotfiles", pwd: "file://studio/Users/alex/.c/dotfiles",
            records: [], foreground: RexPaneForeground(command: "pi")
        )
        let sections = SSHTerminalRexPanelContent.sections(
            settings: .init(), sessionID: "s1", state: state, snapshot: RexSnapshot(sessions: [session("s1", "oppi", panes: [pane])]),
            statusRows: []
        )
        let thisPane = try #require(sections.first { $0.id == "thisPane" })
        #expect(thisPane.rows.map(\.title) == ["This pane", "No program status reported."])
        #expect(thisPane.rows[1].kind == .item(subtitle: "pi in ~/.c/dotfiles", focused: false, status: .none))
        // The default snapshot's pane reports nothing and says nothing: one line, as before.
        #expect(try #require(rows(statusRows: []).first { $0.id == "thisPane" }).rows[1].kind == .placeholder)
    }

    /// Closing a pane asks first only when a program would stop, and names it.
    /// A program that reports status asks even when Rex did not name it, and a
    /// pane Rex has not described yet asks too.
    @Test func closingAPaneAsksOnlyWhenAProgramWouldStop() {
        func reported(
            _ command: String?, _ records: [SSHTerminalPaneRecord] = [], pwd: String? = nil
        ) -> RexSnapshot.Pane {
            RexSnapshot.Pane(blockID: "b", label: nil, title: "sh", pwd: pwd, records: records, foreground: command.map { RexPaneForeground(command: $0) })
        }
        #expect(SSHTerminalRexPanelClose.pane(name: "~/.c/dotfiles", reported: reported(nil), reports: false) == nil)
        #expect(SSHTerminalRexPanelClose.pane(name: "sh", reported: reported("vim"), reports: false) == .init(
            title: "Close Pane \u{201C}sh\u{201D}?", message: "vim is running here. Closing the pane ends it."
        ))
        #expect(SSHTerminalRexPanelClose.pane(
            name: "\u{03C0} - oppi", reported: reported("pi", [record(.working)], pwd: "file://studio/Users/alex/workspace/oppi"),
            reports: true
        ) == .init(
            title: "Close Pane \u{201C}\u{03C0} - oppi\u{201D}?",
            message: "pi is running in ~/workspace/oppi. Closing the pane ends it."
        ))
        #expect(SSHTerminalRexPanelClose.pane(name: "claude", reported: reported(nil, [record(.working)]), reports: false)?.message
            == "claude is running here. Closing the pane ends it.")
        // Details that have not loaded ask: closing it would end whatever is
        // starting there without a word.
        #expect(SSHTerminalRexPanelClose.pane(name: "shell", reported: nil, reports: false) == .init(
            title: "Close Pane \u{201C}shell\u{201D}?",
            message: "What runs here has not been read yet. Closing the pane ends it."
        ))
    }

    /// Closing a session asks on the pane's own rule: only when one of its panes
    /// runs a program, which it names.
    @Test func closingASessionAsksOnlyWhenAPaneWouldStopAProgram() {
        func running(_ title: String, command: String? = nil, reports: Bool = false) -> RexSnapshot.Pane {
            RexSnapshot.Pane(
                blockID: title, label: nil, title: title, pwd: nil,
                records: reports ? [record(.working)] : [], foreground: command.map { RexPaneForeground(command: $0) }
            )
        }
        #expect(SSHTerminalRexPanelClose.session(name: "dotfiles", panes: []) == nil)
        #expect(SSHTerminalRexPanelClose.session(name: "dotfiles", panes: [running("~/.c/dotfiles"), running("zsh")]) == nil,
                "idle shells close on the spot")
        // One pane running a program asks, as closing that pane does.
        #expect(SSHTerminalRexPanelClose.session(name: "oppi", panes: [running("shell", command: "vim")])?.message
            == "Programs that end: vim.")
        #expect(SSHTerminalRexPanelClose.session(
            name: "oppi", panes: [running("claude", command: "claude"), running("pi", reports: true)]
        ) == .init(title: "Close Session \u{201C}oppi\u{201D}?", message: "Programs that end: claude, pi."))
        // A session Rex has not described yet asks: what runs there is unknown.
        #expect(SSHTerminalRexPanelClose.session(name: "oppi", panes: nil)?.message
            == "What runs in it has not been read yet. Closing the session ends it.")

        // Closing more than one always asks, and says how many.
        #expect(SSHTerminalRexPanelClose.otherPanes(panes: 0) == nil)
        #expect(SSHTerminalRexPanelClose.otherPanes(panes: 1)?.message == "The other pane's program ends.")
        #expect(SSHTerminalRexPanelClose.otherPanes(panes: 3)?.message == "The programs of 3 other panes end.")
        #expect(SSHTerminalRexPanelClose.otherSessions([]) == nil)
        #expect(SSHTerminalRexPanelClose.otherSessions(["dotfiles", "work"])?.message
            == "Every other session is destroyed: dotfiles, work.")
    }

    @Test func thePanelChoicesRoundTripAndDefaultToEverythingOn() {
        let store = SSHTerminalBarStore(defaults: isolatedDefaults())
        #expect(store.rexPanel == SSHTerminalRexPanelSettings())
        var settings = store.rexPanel
        settings.showsOtherSessions = false
        settings.showsStatusOnIcon = false
        store.setRexPanel(settings)
        #expect(SSHTerminalBarStore(defaults: store.defaults).rexPanel == settings)
        store.reset()
        #expect(store.rexPanel == settings, "Reset to Default is for the bar's list")
    }
}

@Suite("SSH terminal keyboard bar")
struct SSHTerminalKeyboardBarTests {
    private let eof = SSHTerminalCustomKey(name: "EOF", control: true, key: "d", showFor: .all)

    /// Every built-in button and Program Shortcuts on, in the default order.
    private var everythingOn: SSHTerminalBarLayout {
        SSHTerminalBarItem.allCases.reduce(SSHTerminalBarLayout.defaultValue) { $0.setting($1, shown: true) }
    }

    @Test func theKeyboardBarKeepsTheListsOrderAndLeavesOutWhatTheKeyboardHas() throws {
        let pi = try #require(SSHTerminalKeymap.profile(for: "pi"))
        let terminal = offer(program: "pi", shortcuts: SSHTerminalKeymap.actions(for: pi, userFile: nil))
        let placement = terminal.placement(layout: everythingOn, capacity: 20, surface: .keyboardBar)
        #expect(actions(of: placement.bar) == [.dictate, .attach, .interrupt, .browseFiles, .herdr, .switcher])
        let left = placement.bar + placement.menu
        for item in SSHTerminalBarSurface.repeatedOnKeyboard {
            #expect(!left.contains { $0.item == item }, "\(item.rawValue) is on the keyboard already")
        }
        // Turned off, they are still not offered in its … menu.
        let off = SSHTerminalBarSurface.repeatedOnKeyboard.reduce(everythingOn) { $0.setting($1, shown: false) }
        let offPlacement = terminal.placement(layout: off, capacity: 20, surface: .keyboardBar)
        #expect(!(offPlacement.bar + offPlacement.menu).contains { SSHTerminalBarSurface.repeatedOnKeyboard.contains($0.item) })
        // The pill keeps them.
        let pill = terminal.placement(layout: everythingOn, capacity: 30)
        #expect(pill.bar.contains { $0.item == .action(.keyboard) } && pill.bar.contains { $0.item == .programShortcuts })
    }

    @Test func overflowLeavesFromTheEndAndATurnedOffCustomKeyIsInTheMenu() {
        let layout = SSHTerminalBarLayout.defaultValue
            .adding(.customKey(eof.id), shown: true)
            .setting(.action(.browseFiles), shown: true)
        let crowded = offer(customKeys: [eof]).placement(layout: layout, capacity: 2, surface: .keyboardBar)
        #expect(actions(of: crowded.bar) == [.dictate, .attach])
        #expect(crowded.menu.map(\.item) == [.action(.browseFiles), .action(.herdr), .action(.switcher), .customKey(eof.id)])

        let keyOff = offer(customKeys: [eof])
            .placement(layout: layout.setting(.customKey(eof.id), shown: false), capacity: 20, surface: .keyboardBar)
        #expect(!keyOff.bar.contains { $0.item == .customKey(eof.id) })
        #expect(keyOff.menu.contains { $0.item == .customKey(eof.id) })
    }

    @Test func capacityLeavesTheDocksAndTheProgramRowTheirRoom() {
        func slots(_ width: CGFloat, back: Bool) -> Int {
            SSHTerminalKeyboardBar.capacity(width: width, safeInsets: .zero, showsBack: back)
        }
        // Compact widths have no Back dock.
        #expect(slots(320, back: false) == 0)
        #expect(slots(375, back: false) == 1)
        #expect(slots(393, back: false) == 2)
        // iPad mini portrait and landscape, with Back.
        #expect(slots(744, back: true) == 8)
        #expect(slots(1133, back: true) == 17)
        // A landscape notch's insets come off the width.
        #expect(SSHTerminalKeyboardBar.capacity(
            width: 852, safeInsets: UIEdgeInsets(top: 0, left: 59, bottom: 0, right: 59), showsBack: false
        ) == 9)
    }

    @Test func exactlyOneSurfaceCarriesTheBar() {
        for shown in [false, true] {
            for connected in [false, true] {
                let keyboardBar = SSHTerminalKeyboardBar.carriesBar(accessoryShown: shown, connected: connected)
                #expect(keyboardBar == (shown && connected), "accessory \(shown), connected \(connected)")
            }
        }
    }

    @Test func aRunningTakePinsDictateFirstEvenWithNoRoom() {
        // Dictate turned off and so only in the menu, or with no room for it.
        let off = SSHTerminalBarLayout.defaultValue.setting(.action(.dictate), shown: false)
        for surface in [SSHTerminalBarSurface.keyboardBar, .bottomBar] {
            let idle = offer().placement(layout: off, capacity: 0, surface: surface)
            #expect(idle.bar.isEmpty)
            let taking = offer().placement(layout: off, capacity: 0, surface: surface, dictating: true)
            #expect(actions(of: taking.bar) == [.dictate])
            #expect(!actions(of: taking.menu).contains(.dictate))
        }
        // With room, the take goes first and the last button leaves for the menu.
        let pinned = offer().placement(layout: off, capacity: 2, surface: .keyboardBar, dictating: true)
        #expect(actions(of: pinned.bar) == [.dictate, .attach])
        #expect(actions(of: pinned.menu).first == .browseFiles)
    }

    @Test func secureInputTakesDictateAwayUnlessATakeIsRunning() {
        #expect(SSHTerminalBarOffer.canDictate(available: true, secureInput: false, dictating: false))
        #expect(!SSHTerminalBarOffer.canDictate(available: true, secureInput: true, dictating: false))
        #expect(!SSHTerminalBarOffer.canDictate(available: false, secureInput: false, dictating: false))
        #expect(SSHTerminalBarOffer.canDictate(available: true, secureInput: true, dictating: true))
        let secure = offer(canDictate: SSHTerminalBarOffer.canDictate(available: true, secureInput: true, dictating: false))
        let placement = secure.placement(layout: .defaultValue, capacity: 8, surface: .keyboardBar)
        #expect(!actions(of: placement.bar + placement.menu).contains(.dictate))
    }
}

@Suite("SSH terminal bar: agent keys")
@MainActor
struct SSHTerminalAgentKeyTests {
    private let enterKey = SSHTerminalCustomKey(name: "Enter", key: "enter", showFor: .all)
    private let altEnter = SSHTerminalCustomKey(name: "Queue", option: true, key: "enter", showFor: .all)

    /// Return, Esc, ^C, and two custom keys on, with room for all of them.
    private var layout: SSHTerminalBarLayout {
        [.action(.enter), .action(.escape), .action(.interrupt), .customKey(enterKey.id), .customKey(altEnter.id)]
            .reduce(SSHTerminalBarLayout.defaultValue) { $0.adding($1, shown: true).setting($1, shown: true) }
    }

    /// The root record a program's OSC 7501 report leaves.
    private func record(_ state: GhosttyProgramStatusState, app: String) -> SSHTerminalProgramStatusStore.Record? {
        let store = SSHTerminalProgramStatusStore()
        store.apply(.init(state: state, app: app))
        return store.root
    }

    private func interrupt(_ program: String, userFile: String? = nil) throws -> [SSHTerminalKeyStroke] {
        SSHTerminalKeymap.interrupt(for: try #require(SSHTerminalKeymap.profile(for: program)), userFile: userFile)
    }

    /// Each key's role by its identifier, and the keys it sends.
    private func keys(_ agentKeys: SSHTerminalAgentKeys, program: String = "pi") -> [String: (role: SSHTerminalAgentKeyRole?, strokes: [SSHTerminalKeyStroke])] {
        let bar = offer(program: program, customKeys: [enterKey, altEnter], agentKeys: agentKeys)
            .placement(layout: layout, capacity: 20).bar
        return Dictionary(uniqueKeysWithValues: bar.filter(\.sendsKeys).map { slot in
            (SSHTerminalBarSlot(content: slot.content).accessibilityIdentifier, (slot.agentRole, slot.strokes))
        })
    }

    private var enter: String { "sshTerminal.bar.enter" }
    private var escape: String { "sshTerminal.bar.escape" }
    private var controlC: String { "sshTerminal.bar.interrupt" }
    private var custom: String { "sshTerminal.bar.custom.\(enterKey.id.uuidString)" }
    private var queue: String { "sshTerminal.bar.custom.\(altEnter.id.uuidString)" }

    @Test func anAgentMakesReturnSendAndItsWorkTurnsTheInterruptKeyIntoStop() throws {
        let piInterrupt = try interrupt("pi")
        let shell = keys(.none, program: "shell")
        let idle = keys(.init(root: record(GHOSTTY_PROGRAM_STATUS_STATE_IDLE, app: "pi"), app: "", interrupt: piInterrupt))
        let working = keys(.init(root: record(GHOSTTY_PROGRAM_STATUS_STATE_WORKING, app: "pi"), app: "", interrupt: piInterrupt))

        // The shell: every key is itself.
        #expect(shell.values.allSatisfy { $0.role == nil })
        // An agent: plain Return, the built-in or the person's own, reads Send;
        // Alt-Return is not Return, and Esc stays Esc while the agent rests.
        #expect(idle[enter]?.role == .send && idle[custom]?.role == .send)
        #expect(idle[queue]?.role == nil && idle[escape]?.role == nil && idle[controlC]?.role == nil)
        // Working: pi interrupts on Esc, so Esc is Stop and ^C is not.
        #expect(working[escape]?.role == .stop)
        #expect(working[controlC]?.role == nil && working[enter]?.role == .send)
        // Only the look changed: every key sends what it sent in the shell.
        for state in [idle, working] {
            #expect(state.keys.sorted() == shell.keys.sorted())
            for (id, key) in state { #expect(key.strokes == shell[id]?.strokes, "\(id)") }
        }
    }

    @Test func stopFollowsTheAgentsOwnInterruptBinding() throws {
        // A pi keybinding file that moves interrupt to ctrl+c: ^C becomes Stop, Esc does not.
        let rebound = try interrupt("pi", userFile: #"{"app.interrupt":"ctrl+c"}"#)
        let working = keys(.init(root: record(GHOSTTY_PROGRAM_STATUS_STATE_WORKING, app: "pi"), app: "", interrupt: rebound))
        #expect(working[controlC]?.role == .stop && working[escape]?.role == nil)
        // Unbound: no key is Stop. An agent with no keymap has no interrupt to show.
        let unbound = try interrupt("pi", userFile: #"{"app.interrupt":[]}"#)
        #expect(unbound.isEmpty)
        let none = keys(.init(root: record(GHOSTTY_PROGRAM_STATUS_STATE_WORKING, app: "amp"), app: "", interrupt: []), program: "amp")
        #expect(!none.values.contains { $0.role == .stop })
        #expect(none[enter]?.role == .send)
        // Claude Code and Codex name their own interrupt actions, on Esc by default.
        #expect(try interrupt("claude") == SSHTerminalKeymap.parse("escape", syntax: .plus))
        #expect(try interrupt("codex") == SSHTerminalKeymap.parse("esc", syntax: .dash))
    }

    @Test func aShellOrANonAgentReportKeepsPlainKeys() {
        for root in [record(GHOSTTY_PROGRAM_STATUS_STATE_WORKING, app: "zsh"), record(GHOSTTY_PROGRAM_STATUS_STATE_WORKING, app: "terraform")] {
            let agentKeys = SSHTerminalAgentKeys(root: root, app: "", interrupt: SSHTerminalBarAction.escape.strokes)
            #expect(!agentKeys.isAgent && !agentKeys.working)
            #expect(keys(agentKeys, program: "shell").values.allSatisfy { $0.role == nil })
        }
        #expect(SSHTerminalAgentKeys(root: nil, app: "", interrupt: []) == .none)
    }

    @Test func sendAndStopSpeakAndIdentifyLikeTheComposers() throws {
        let working = SSHTerminalAgentKeys(isAgent: true, working: true, interrupt: SSHTerminalBarAction.escape.strokes)
        let bar = offer(program: "pi", customKeys: [enterKey], agentKeys: working).placement(layout: layout, capacity: 20).bar
        let send = try #require(bar.first { $0.content == .action(.enter) })
        let stop = try #require(bar.first { $0.content == .action(.escape) })
        #expect(send.accessibilityIdentifier == "sshTerminal.bar.enter.send")
        #expect(stop.accessibilityIdentifier == "sshTerminal.bar.escape.stop")
        #expect((send.accessibilityLabel, send.accessibilityValue) == ("Send", "Return"))
        #expect((stop.accessibilityLabel, stop.accessibilityValue) == ("Stop response", "Esc"))
        #expect(send.keyCap == nil && stop.keyCap == nil)
        // The slot keeps its id, so the bar restyles the same button.
        #expect(send.id == SSHTerminalBarSlot(content: .action(.enter)).id)
        let customSend = try #require(bar.first { $0.content == .customKey(enterKey) })
        #expect(customSend.accessibilityIdentifier == "\(custom).send")
    }
}
