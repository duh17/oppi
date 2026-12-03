import Foundation
import GhosttyVt
import Observation
import UIKit

/// Reads a host's colors over a terminal's side channel and holds what it found.
/// A cached read is the starting point, so the terminal is colored before the
/// first command returns; the read that follows replaces it.
@MainActor @Observable
final class SSHTerminalColorLoader {
    /// One side command on the terminal's connection.
    typealias Run = @MainActor (String) async throws -> SSHExecResult

    private(set) var resolution: SSHTerminalColorResolution?
    /// What the terminal paints with; nil is the app's own theme.
    var theme: SSHTerminalColorTheme? { resolution?.theme }

    /// The host this loader reads and caches for.
    @ObservationIgnored let profileID: UUID?
    @ObservationIgnored private let store: SSHTerminalColorStore

    init(profileID: UUID?, choice: SSHTerminalColorChoice, dark: Bool, store: SSHTerminalColorStore = SSHTerminalColorStore()) {
        self.profileID = profileID
        self.store = store
        resolution = Self.starting(profileID: profileID, choice: choice, dark: dark, store: store)
    }

    /// The choice changed: the cached read for the new one, or the app's theme.
    func use(_ choice: SSHTerminalColorChoice, dark: Bool) {
        guard resolution?.choice != choice else { return }
        resolution = Self.starting(profileID: profileID, choice: choice, dark: dark, store: store)
    }

    private static func starting(profileID: UUID?, choice: SSHTerminalColorChoice, dark: Bool, store: SSHTerminalColorStore) -> SSHTerminalColorResolution? {
        if choice == .oppi { return SSHTerminalColorResolution(choice: .oppi, theme: nil, missing: nil, dark: dark) }
        return profileID.flatMap { store.cached(for: $0, choice: choice, dark: dark) }
    }

    /// Reads the host once. A connection that fails mid-read leaves the colors as they were.
    func load(choice: SSHTerminalColorChoice, dark: Bool, run: Run) async {
        guard let found = await Self.read(choice: choice, dark: dark, run: run), !Task.isCancelled else { return }
        resolution = found
        if let profileID { store.cache(found, for: profileID) }
    }

    private enum ThemeRead {
        case failed
        case missing
        case found(SSHTerminalGhosttyConfig.Parsed)
    }

    /// Nil when the connection failed: nothing was learned.
    nonisolated static func read(choice: SSHTerminalColorChoice, dark: Bool, run: Run) async -> SSHTerminalColorResolution? {
        func resolution(_ theme: SSHTerminalColorTheme, missing: String?) -> SSHTerminalColorResolution {
            SSHTerminalColorResolution(choice: choice, theme: theme.isEmpty ? nil : theme, missing: missing, dark: dark)
        }
        switch choice {
        case .oppi:
            return SSHTerminalColorResolution(choice: choice, theme: nil, missing: nil, dark: dark)
        case let .named(name):
            switch await themeFile(name, run: run) {
            case .failed: return nil
            case .missing: return resolution(.init(), missing: name)
            case let .found(file):
                let theme = SSHTerminalGhosttyConfig.resolve(config: .init(), themeFile: file, themeName: name)
                return resolution(theme, missing: theme.isEmpty ? name : nil)
            }
        case .host:
            guard let result = try? await run(SSHTerminalGhosttyRemote.configCommand()),
                  result.exitStatus == 0 else { return nil }
            let config = SSHTerminalGhosttyConfig.parse(result.output)
            guard let name = config.theme?.name(dark: dark) else {
                return resolution(SSHTerminalGhosttyConfig.resolve(config: config, themeFile: nil, themeName: nil), missing: nil)
            }
            switch await themeFile(name, run: run) {
            case .failed: return nil
            case .missing: return resolution(SSHTerminalGhosttyConfig.resolve(config: config, themeFile: nil, themeName: nil), missing: name)
            case let .found(file):
                return resolution(SSHTerminalGhosttyConfig.resolve(config: config, themeFile: file, themeName: name), missing: nil)
            }
        }
    }

    nonisolated private static func themeFile(_ name: String, run: Run) async -> ThemeRead {
        guard SSHTerminalGhosttyConfig.isReadableThemeName(name) else { return .missing }
        guard let result = try? await run(SSHTerminalGhosttyRemote.themeCommand(name)) else { return .failed }
        guard result.exitStatus == 0 else { return .missing }
        return .found(SSHTerminalGhosttyConfig.parse(result.output))
    }

    /// The themes the host can offer: its own folder, then the bundled ones.
    nonisolated static func listThemes(run: Run) async -> [String]? {
        guard let result = try? await run(SSHTerminalGhosttyRemote.listCommand()), result.exitStatus == 0 else { return nil }
        return SSHTerminalGhosttyRemote.parseThemeList(result.output)
    }
}

extension UIColor {
    convenience init(_ rgb: SSHTerminalRGB) {
        self.init(red: CGFloat(rgb.r) / 255, green: CGFloat(rgb.g) / 255, blue: CGFloat(rgb.b) / 255, alpha: 1)
    }

    /// The color in the 8-bit sRGB the terminal engine takes.
    var terminalRGB: GhosttyColorRgb {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        getRed(&r, green: &g, blue: &b, alpha: &a)
        func byte(_ value: CGFloat) -> UInt8 { UInt8(max(0, min(255, (value * 255).rounded()))) }
        return .init(r: byte(r), g: byte(g), b: byte(b))
    }
}

extension SSHTerminalColorTheme {
    /// The palette entries a terminal sets over libghostty's built-in palette.
    /// The host's palette when its colors set one. With no host palette and
    /// no host background, the terminal paints on the app theme, so the 16
    /// ANSI colors are the app theme's (`ThemeContrast.terminalANSI`). A host
    /// that sets its own background without a palette keeps the built-in
    /// one: the app theme's colors were not solved for that background.
    static func paletteEntries(_ themeID: ThemeID, colors: Self?) -> [UInt8: GhosttyColorRgb] {
        if let colors, !colors.palette.isEmpty || colors.background != nil {
            return colors.palette.mapValues { GhosttyColorRgb(r: $0.r, g: $0.g, b: $0.b) }
        }
        let ansi = ThemeContrast.terminalANSI(themeID.palette, isDark: themeID.preferredColorScheme != .light)
        return Dictionary(uniqueKeysWithValues: ansi.enumerated().map { (UInt8($0.offset), $0.element.terminalRGB) })
    }
}

/// What a terminal screen draws with: the app theme under it and the colors
/// over that theme.
struct SSHTerminalDrawnColors: Equatable {
    let themeID: ThemeID
    let colors: SSHTerminalColorTheme?

    /// A Rex pane (`rex`, the shown pane's colors) under the host's own colors
    /// (`.host`) draws what Rex reports to its program, so what the program
    /// drew for reads on what is drawn: Rex's colors, and with every color
    /// built in (Rex then answers no OSC 10/11 and reports dark) the app
    /// theme's dark side. Otherwise the host's Ghostty colors read over SSH
    /// (`hostColors`), else the app theme. A theme chosen for the host (Oppi's,
    /// or one by name) stays as chosen.
    init(app themeID: ThemeID, choice: SSHTerminalColorChoice, hostColors: SSHTerminalColorTheme?, rex: RexPaneTheme?) {
        guard choice == .host, let rex else {
            self.themeID = themeID
            colors = hostColors
            return
        }
        self.themeID = themeID.matching(scheme: rex.isDark ? .dark : .light)
        colors = rex.colors.isEmpty ? nil : rex.colors
    }
}

/// Chrome over the grid (composer, banners, pills, notices) takes one palette:
/// the one that reads on the terminal's background, not on Oppi's.
extension SSHTerminalColorTheme {
    /// The app theme when its light/dark side matches this terminal's
    /// background, else the built-in theme for the terminal's side.
    /// `nil` colors, or ones without a background, leave `themeID` as it is.
    static func chromeTheme(_ themeID: ThemeID, colors: SSHTerminalColorTheme?) -> ThemeID {
        let dark = isDark(background: colors?.background, fallback: themeID.preferredColorScheme != .light)
        return themeID.matching(scheme: dark ? .dark : .light)
    }
}

extension ComposerThemeColors {
    /// `palette` with the terminal's own background and text where its theme sets them.
    init(palette: ThemePalette, terminal: SSHTerminalColorTheme?) {
        self.init(palette: palette)
        if let background = terminal?.background { bg = UIColor(background) }
        if let foreground = terminal?.foreground { fg = UIColor(foreground) }
    }
}
