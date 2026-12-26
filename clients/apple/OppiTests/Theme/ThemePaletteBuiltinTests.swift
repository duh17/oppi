import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Oppi

/// Contrast and speaker chrome of the built-in palettes.
@Suite("ThemePalettes built-ins")
struct ThemePaletteBuiltinTests {

    // MARK: - Speaker contrast (WCAG 2.2, sRGB, linearize 0.04045)

    @Test func builtInUserTextOnUserFillMeetsAA() {
        for themeID in ThemeID.builtins {
            let palette = themeID.palette
            let ratio = wcagContrast(palette.userMessageText, palette.userMessageBg)
            #expect(
                ratio + 1e-6 >= 4.5,
                "\(themeID.rawValue) user text on fill \(ratio)"
            )
        }
    }

    @Test func builtInThemesDrawNoUserAccentStrip() {
        for themeID in ThemeID.builtins {
            #expect(
                TimelineSpeakerChrome.userAccent(from: themeID.palette) == nil,
                "\(themeID.rawValue) has a user accent strip"
            )
        }
    }

    /// Built-ins draw no accent strip, so the Increase Contrast border is the
    /// graphic that outlines the user card against the chat background.
    @Test func increasedContrastUserBorderVersusBackgroundMeetsNonText() {
        for themeID in ThemeID.builtins {
            let palette = themeID.palette
            let border = TimelineSpeakerChrome.increasedContrastBorder(from: palette)
            let ratio = wcagContrast(border, palette.bg)
            #expect(
                ratio + 1e-6 >= 3.0,
                "\(themeID.rawValue) IC border vs bg \(ratio)"
            )
        }
    }

    @Test func builtInAssistantTextOnAssistantFillMeetsAA() {
        for themeID in ThemeID.builtins {
            let palette = themeID.palette
            let fill = opaqueFill(palette.assistantMessageBg) ?? palette.bg
            let ratio = wcagContrast(palette.fg, fill)
            #expect(
                ratio + 1e-6 >= 4.5,
                "\(themeID.rawValue) assistant text on fill \(ratio)"
            )
        }
    }

    /// Auto contrast: replies sit on the background, the user bubble stands
    /// apart from it, and inline code and table headers (`bgHighlight`) show
    /// on it with readable code text.
    @Test func builtInChatSurfacesMeetAutoContrastLevels() {
        for themeID in ThemeID.builtins {
            let palette = themeID.palette
            let checks: [(String, CGFloat, Double)] = [
                ("assistant text on bg", wcagContrast(palette.fg, palette.bg), ThemeContrast.Level.text),
                ("user bubble vs bg", wcagContrast(palette.userMessageBg, palette.bg), ThemeContrast.Level.bubble),
                ("bgHighlight vs bg", wcagContrast(palette.bgHighlight, palette.bg), ThemeContrast.Level.embedded),
                ("inline code on bg", wcagContrast(palette.mdCode, palette.bg), ThemeContrast.Level.text),
                ("inline code on bgHighlight", wcagContrast(palette.mdCode, palette.bgHighlight), ThemeContrast.Level.text),
            ]
            for (name, ratio, level) in checks {
                #expect(Double(ratio) + 1e-3 >= level, "\(themeID.rawValue) \(name) \(ratio) < \(level)")
            }
        }
    }

    @Test func increasedContrastUserTextOnStrongerFillMeetsAA() {
        for themeID in ThemeID.builtins {
            let palette = themeID.palette
            guard let fill = TimelineSpeakerChrome.increasedContrastFill(for: themeID) else {
                Issue.record("missing Increase Contrast fill for \(themeID.rawValue)")
                continue
            }
            let ratio = wcagContrast(palette.userMessageText, fill)
            #expect(
                ratio + 1e-6 >= 4.5,
                "\(themeID.rawValue) IC user text on fill \(ratio)"
            )
        }
    }

    @Test func builtInUserCardPillGlyphsAndTextMeetContrastOnBothFills() {
        for themeID in ThemeID.builtins {
            let palette = themeID.palette
            var fills: [(name: String, fill: ThemeColor)] = [("default", palette.userMessageBg)]
            if let icFill = TimelineSpeakerChrome.increasedContrastFill(for: themeID) {
                fills.append(("IC", icFill))
            } else {
                Issue.record("missing Increase Contrast fill for \(themeID.rawValue)")
            }
            for kind in UserMessagePathPill.Kind.allCases {
                let chrome = UserTimelinePathPillChrome.glyphAndTextColor(for: kind, palette: palette)
                for fill in fills {
                    let ratio = wcagContrast(chrome, fill.fill)
                    #expect(
                        ratio + 1e-6 >= 4.5,
                        "\(themeID.rawValue) \(kind.rawValue) prefix/text on \(fill.name) \(ratio)"
                    )
                    #expect(
                        ratio + 1e-6 >= 3.0,
                        "\(themeID.rawValue) \(kind.rawValue) glyph on \(fill.name) \(ratio)"
                    )
                }
            }
        }
    }
}

private func opaqueFill(_ color: ThemeColor) -> ThemeColor? {
    TimelineSpeakerChrome.resolvedAlpha(of: color) < 0.02 ? nil : color
}

/// WCAG 2 contrast ratio of two opaque colours.
func wcagContrast(_ foreground: ThemeColor, _ background: ThemeColor) -> CGFloat {
    let a = relativeLuminance(foreground)
    let b = relativeLuminance(background)
    return (max(a, b) + 0.05) / (min(a, b) + 0.05)
}

private func relativeLuminance(_ color: ThemeColor) -> CGFloat {
    guard let components = color.themeRGBComponents() else { return 0 }
    return 0.2126 * linearize(CGFloat(components.red))
        + 0.7152 * linearize(CGFloat(components.green))
        + 0.0722 * linearize(CGFloat(components.blue))
}

private func linearize(_ channel: CGFloat) -> CGFloat {
    channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
}
