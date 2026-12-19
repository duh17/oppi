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
            #expect(UIImage(named: asset)?.isSymbolImage == true, "\(asset) is not a symbol image in the asset catalog")
        }
    }

    /// The roles drawn with a symbol effect: `SSHTerminalStatusGlyph` draws the finished check on (`.drawOn`) and
    /// wiggles the banner's glyph, and the working mark shares `statusRunning`. The Sketch symbols have one layer,
    /// so an override here would break the effect silently.
    @Test func rolesDrawnWithAnEffectKeepApplesArt() {
        let animated = Set(SessionStatusKind.allCases.map(\.terminalIcon) + [.statusRunning])
        let overridden = animated.filter { IconSet.overrides[$0.appleName] != nil }
        #expect(overridden.isEmpty, "roles drawn with a symbol effect that the Sketch set overrides: \(overridden)")
    }

    /// A server name this OS lacks draws no icon, so the row keeps its no-icon layout.
    @Test func unknownServerNameResolvesToNothing() {
        #expect(Icons.image(.symbol("not.a.symbol.name")) == nil)
    }
}
