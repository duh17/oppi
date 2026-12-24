import UIKit

/// Settings > Appearance: where the theme comes from, which theme or themes
/// are chosen, and Custom Themes. Choosing a theme opens the theme gallery.
/// The values are `ThemeStore`, which is observable, so a change from the
/// gallery or from the system's light/dark switch redraws the page.
final class SettingsAppearanceViewController: ListScreenController<SettingsAppearanceViewController.Section, SettingsAppearanceViewController.Item> {
    enum Section: Hashable, Sendable { case source, themes, piIcon, custom }
    enum Item: Hashable, Sendable {
        case source
        case piIcon
        case theme(ThemeSlot)
        case customThemes
    }

    private let root: AppRootEnvironment
    private var themeStore: ThemeStore { root.themeStore }

    init(root: AppRootEnvironment) {
        self.root = root
        super.init(title: String(localized: "Appearance"), listIdentifier: "settings.appearance.list", scope: .device, settings: root.settings, footers: true)
        traitOverrides.appRootEnvironment = root
    }

    override func sections() -> [ListSection<Section, Item>] {
        let manual = themeStore.mode == .manual
        let themesFooter: String? = if manual {
            themeStore.manualThemeID.detail.isEmpty ? nil : themeStore.manualThemeID.detail
        } else {
            String(localized: "Uses your iOS Display & Brightness setting, including Apple's automatic schedule.")
        }
        // Custom Themes has no bar to describe one in where the server takes none.
        let importing = EditWithSession.offers(.themes, on: root.windowConnectionOrStandIn)
            ? String(localized: "Import themes from your server, or describe a new one and Oppi writes it.")
            : String(localized: "Import themes from your server.")
        let files = String(localized: "Themes are JSON files in the Oppi data directory (usually ~/.config/oppi/themes); Pi TUI themes in ~/.pi/agent/themes are converted automatically.")
        return [
            ListSection(.source, footer: themeStore.mode.detail, items: [.source]),
            ListSection(
                .themes,
                footer: themesFooter,
                items: manual ? [.theme(.manual)] : [.theme(.light), .theme(.dark)]
            ),
            ListSection(
                .piIcon,
                footer: SettingsCatalog.piIcon.copy.footer,
                items: [.piIcon]
            ),
            ListSection(
                .custom,
                footer: "\(importing) \(files)",
                items: [.customThemes]
            ),
        ]
    }

    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        case .source: AnyHashable(themeStore.mode)
        case .piIcon: AnyHashable([settingInputs(SettingsCatalog.piIcon), AnyHashable(themeStore.activeThemeID.rawValue)])
        case .theme(let slot): AnyHashable(slot.themeID(in: themeStore).rawValue)
        case .customThemes: AnyHashable(0)
        }
    }

    private lazy var menuRow = UICollectionView.CellRegistration<SettingsMenuRowCell, Item> { [weak self] cell, _, item in
        guard let self else { return }
        if item == .piIcon {
            // Each choice previews the mark as it will draw, in the current theme.
            let themeID = themeStore.activeThemeID
            settingChoiceRow(cell, SettingsCatalog.piIcon, choices: PiIconStyle.allCases.map {
                SettingChoice(
                    value: $0,
                    title: $0.displayName,
                    image: PiAvatarRenderer.render(size: 22, style: $0, themeID: themeID).withRenderingMode(.alwaysOriginal)
                )
            })
            return
        }
        let shown = themeStore.mode
        cell.configure(
            title: String(localized: "Theme Source"),
            identifier: "settings.appearance.themeSource",
            value: shown.displayName,
            menu: { [weak self] in
                ThemeMode.allCases.map { mode in
                    SettingsMenuOption(title: mode.displayName, selected: mode == shown) { [weak self] in
                        self?.themeStore.mode = mode
                    }
                }
            }
        )
    }

    private lazy var indexRow = UICollectionView.CellRegistration<SettingsIndexRowCell, Item> { [weak self] cell, _, item in
        guard let self else { return }
        switch item {
        case .theme(let slot):
            cell.configure(
                title: slot.title,
                image: nil,
                value: slot.themeID(in: themeStore).displayName,
                identifier: slot.rowIdentifier
            ) { [weak self] in self?.openGallery(slot) }
        case .customThemes:
            cell.configure(
                title: String(localized: "Custom Themes"),
                image: nil,
                value: nil,
                identifier: "settings.appearance.customThemes"
            ) { [weak self] in self?.openCustomThemes() }
        case .source, .piIcon:
            break
        }
    }

    override func prepareRegistrations() {
        _ = (menuRow, indexRow)
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        item == .source || item == .piIcon
            ? collectionView.dequeueConfiguredReusableCell(using: menuRow, for: indexPath, item: item)
            : collectionView.dequeueConfiguredReusableCell(using: indexRow, for: indexPath, item: item)
    }

    private func openGallery(_ slot: ThemeSlot) {
        Router.push(ThemeGalleryViewController(themeStore: themeStore, slot: slot), from: self)
    }

    private func openCustomThemes() {
        Router.push(ThemeImportViewController(root: root), from: self)
    }
}
