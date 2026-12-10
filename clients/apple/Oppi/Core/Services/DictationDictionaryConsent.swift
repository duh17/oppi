import Foundation

/// An explicit device-local grant, scoped to the paired server AND its configured ASR provider.
/// A provider switch never inherits an older grant.
enum DictationDictionaryConsent {
    static func isEnabled(serverId: String, provider: String) -> Bool {
        UserDefaults.standard.bool(forKey: key(serverId: serverId, provider: provider))
    }

    /// True when any speech provider has server-send consent enabled for `serverId`.
    /// Lets server-dictation startup skip the dictionary HTTP fetch when consent is off.
    static func hasAnyEnabled(serverId: String) -> Bool {
        let prefix = keyPrefix(serverId: serverId)
        return UserDefaults.standard.dictionaryRepresentation().keys.contains { key in
            key.hasPrefix(prefix) && UserDefaults.standard.bool(forKey: key)
        }
    }

    static func setEnabled(_ enabled: Bool, serverId: String, provider: String) {
        UserDefaults.standard.set(enabled, forKey: key(serverId: serverId, provider: provider))
    }

    private static func keyPrefix(serverId: String) -> String {
        "voice.dictionary.send.\(serverId)."
    }

    private static func key(serverId: String, provider: String) -> String {
        "\(keyPrefix(serverId: serverId))\(provider)"
    }
}
