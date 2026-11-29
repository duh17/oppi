import Foundation
import Testing
@testable import Oppi

@Suite("AppPreferences.ChatDisplay", .serialized)
struct QuietModePreferencesTests {
    @Test func styleDefaultsToFullAndNotifiesTheChatAndSettingsSurfacesOnce() {
        let defaults = UserDefaults.standard
        let key = AppPreferences.ChatDisplay.styleKey
        let original = defaults.object(forKey: key)
        defer {
            if let original {
                defaults.set(original, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
        defaults.removeObject(forKey: key)
        #expect(AppPreferences.ChatDisplay.style == .full)

        var notifications = 0
        var chatSurfaceValue: AppPreferences.ChatDisplay.Style?
        var settingsSurfaceValue: AppPreferences.ChatDisplay.Style?
        let chatToken = NotificationCenter.default.addObserver(
            forName: AppPreferences.ChatDisplay.didChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            notifications += 1
            chatSurfaceValue = AppPreferences.ChatDisplay.style
        }
        let settingsToken = NotificationCenter.default.addObserver(
            forName: AppPreferences.ChatDisplay.didChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            settingsSurfaceValue = AppPreferences.ChatDisplay.style
        }
        defer {
            NotificationCenter.default.removeObserver(chatToken)
            NotificationCenter.default.removeObserver(settingsToken)
        }

        AppPreferences.ChatDisplay.setStyle(.chat)
        #expect(notifications == 1)
        #expect(chatSurfaceValue == .chat)
        #expect(settingsSurfaceValue == .chat)
        #expect(defaults.string(forKey: key) == "chat")

        AppPreferences.ChatDisplay.setStyle(.chat)
        #expect(notifications == 1)
    }

    @Test func eachStyleSetsFoldingAndRowChrome() {
        // Full shows everything; Chat folds work into a pill on the messaging
        // layout.
        let expected: [(AppPreferences.ChatDisplay.Style, Bool, ChatTimelineChromeStyle)] = [
            (.full, false, .standard),
            (.chat, true, .conversation),
        ]
        #expect(AppPreferences.ChatDisplay.Style.allCases.count == expected.count)
        for (style, folds, chrome) in expected {
            #expect(style.foldsWork == folds)
            #expect(ChatTimelineChromeStyle.for(style) == chrome)
        }
    }

    /// The removed Compact style reads as Chat once: the stored value is
    /// rewritten on that read, so no row keeps a style the app no longer has.
    @Test func storedCompactStyleReadsAsChatAndIsRewrittenOnce() {
        let defaults = UserDefaults.standard
        let key = AppPreferences.ChatDisplay.styleKey
        let original = defaults.object(forKey: key)
        defer {
            if let original {
                defaults.set(original, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
        defaults.set("compact", forKey: key)

        #expect(AppPreferences.ChatDisplay.style == .chat)
        #expect(defaults.string(forKey: key) == "chat")
        #expect(AppPreferences.ChatDisplay.style == .chat)

        // An unknown value still falls back to Full instead of writing.
        defaults.set("strips", forKey: key)
        #expect(AppPreferences.ChatDisplay.style == .full)
        #expect(defaults.string(forKey: key) == "strips")
    }
}
