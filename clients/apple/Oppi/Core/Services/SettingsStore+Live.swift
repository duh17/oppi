import Foundation

extension SettingsStore {
    /// The device store: device-scoped settings, with the side effect a stored
    /// write has (the idle timer follows Keep Awake After Activity). The coordinator's
    /// own store passes itself, for the effects that reach its connections.
    static func liveDevice(coordinator: ConnectionCoordinator? = nil) -> SettingsStore {
        SettingsStore(
            serverId: nil,
            server: ServerAdapter { _ in nil },
            afterWrite: liveAfterWrite(screenAwake: .shared, coordinator: coordinator)
        )
    }

    /// One paired server's store: its settings go through that server's connection.
    static func live(serverId: String, coordinator: ConnectionCoordinator) -> SettingsStore {
        SettingsStore(
            serverId: serverId,
            server: ServerAdapter { [weak coordinator] id in
                await coordinator?.apiClientReady(for: id)
            },
            afterWrite: liveServerAfterWrite(serverId: serverId, coordinator: coordinator)
        )
    }

    /// What a stored write to a server's setting triggers, whichever screen saved it:
    /// - Durable Sessions: the connection's `durableSessions` capability follows it, so
    ///   Quick Session's engine switch appears or goes without waiting for `/server/info`.
    /// - A feature switch: the connection's `offers(_:)` follows it at once; the server's
    ///   `features_changed` then reads `/server/info` again for what the switch also changed
    ///   there (a plugin sidebar entry).
    /// The store is the server's own, read back from the coordinator; a removed server
    /// updates nothing.
    static func liveServerAfterWrite(serverId: String, coordinator: ConnectionCoordinator) -> @MainActor (String) -> Void {
        { [weak coordinator] id in
            guard let coordinator, coordinator.serverStore.server(for: serverId) != nil else { return }
            let settings = coordinator.settings(for: serverId)
            switch id {
            case SettingsCatalog.durableSessionsEnabled.id:
                guard let stored = settings.read(SettingsCatalog.durableSessionsEnabled).current else { return }
                coordinator.connection(for: serverId)?.noteDurableSessionsAvailable(stored)
            default:
                guard let feature = ServerFeature.allCases.first(where: { SettingsCatalog.feature($0).id == id }),
                      let stored = settings.read(SettingsCatalog.feature(feature)).current else { return }
                coordinator.connection(for: serverId)?.noteFeature(feature, on: stored)
            }
        }
    }

    /// What a stored write triggers: the screen's idle timer follows Keep Awake
    /// After Activity the moment it changes, an open editor hears Auto-Save, the Live
    /// Activity experiment reaches every connection's card and push registration, Draw
    /// Previews for Agents reaches every server's render provider frame, and no
    /// other setting has an effect.
    static func liveAfterWrite(
        screenAwake: ScreenAwakeController,
        coordinator: ConnectionCoordinator? = nil
    ) -> @MainActor (String) -> Void {
        { [weak coordinator] id in
            switch id {
            case SettingsCatalog.keepAwakeAfterActivity.id:
                screenAwake.refreshFromPreferences()
            case SettingsCatalog.piIcon.id:
                // The Pi mark is drawn by the shared renderer: open screens
                // redraw on the signal a theme change sends.
                NotificationCenter.default.post(name: .oppiThemeDidChange, object: nil)
            case SettingsCatalog.motion.id:
                // Every animating view asks the policy on this signal: open
                // icons, spinners, the dictation indicator, and the sidebar.
                NotificationCenter.default.post(
                    name: AppPreferenceStore.Appearance.motionDidChangeNotification,
                    object: nil
                )
            case SettingsCatalog.autoSave.id:
                // The editor reads the value from the defaults, which a stored
                // write changes without telling anyone: the editors that are
                // open need to hear it to start or stop the save they owe.
                NotificationCenter.default.post(name: .codeEditorAutoSaveDidChange, object: nil)
            case SettingsCatalog.remoteImages.id:
                // Images already on screen that wait for a tap load now.
                NotificationCenter.default.post(name: AppPreferences.RemoteImages.didChangeNotification, object: nil)
            case SettingsCatalog.renderPreviews.id:
                // Every server hears at once whether this device still draws previews.
                RenderPreviewController.shared.announce()
            case SettingsCatalog.experimentLiveActivity.id:
                // Server Settings redraws from the store; the cards and servers follow here.
                coordinator?.liveActivityExperimentChanged()
            case SettingsCatalog.experimentPhoneTools.id:
                // Every server hears at once whether this device serves phone tools.
                PhoneToolsRelay.shared.announce()
            case SettingsCatalog.experimentDeviceMcp.id:
                // This iPhone's sidebar gains or loses its MCP Servers row.
                coordinator?.deviceMcpExperimentChanged()
            case SettingsCatalog.experimentDeviceHostId:
                // This iPhone's host starts and joins the server list, or stops and leaves it.
                coordinator?.deviceHostExperimentChanged()
            case SettingsCatalog.sessionIconSize.id:
                // Every session row asks the size again on this signal: the rows
                // on screen redraw at the new size where they are, and a row
                // built later reads the same value.
                NotificationCenter.default.post(
                    name: AppPreferenceStore.Appearance.sessionIconSizeDidChangeNotification,
                    object: nil
                )
            case SettingsCatalog.sessionRowDetail.id:
                // Compact rows on screen redraw with the new detail where they are.
                NotificationCenter.default.post(
                    name: AppPreferenceStore.Appearance.sessionRowDetailDidChangeNotification,
                    object: nil
                )
            default:
                break
            }
        }
    }
}
