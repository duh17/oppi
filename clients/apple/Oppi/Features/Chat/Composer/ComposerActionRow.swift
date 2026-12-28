import UIKit

/// Action-row pills the composer owns. Hosts pass data and callbacks, never views.
struct ComposerActionRow {
    var leading: [ComposerAction] = []
    var trailing: [ComposerAction] = []
    var leadingScrolls = false
}

struct ComposerAction: Identifiable {
    enum Icon {
        case image(UIImage)
        case symbol(String)
        case monogram(String)
    }

    enum Chrome {
        case toolbar
        /// Regular width: a body-size pop-up button (`ComposerPopUpButton`). Its
        /// `collapsesToIcon` marks a control that may give up its title for its
        /// icon when the row is crowded.
        case popUp
        case chip
        case cancel

        /// The chrome of a composer's model, thinking, and Agent pickers, the
        /// same in the chat and Quick Session: pop-up buttons at regular
        /// width, with the "+" matched to them; caption pills at compact width
        /// and at accessibility text sizes, where the pop-ups do not fit.
        static func pickers(for traits: UITraitCollection) -> Self {
            AdaptiveWidth.isWide(traits) && !traits.preferredContentSizeCategory.isAccessibilityCategory
                ? .popUp
                : .toolbar
        }
    }

    final class Handler {
        /// Runs with the control that was tapped, for an action that opens a
        /// popover pointing at it.
        let run: (UIView) -> Void
        init(_ run: @escaping () -> Void) {
            self.run = { _ in run() }
        }
        init(fromControl run: @escaping (UIView) -> Void) {
            self.run = run
        }
    }

    enum Kind {
        case tap(Handler)
        case menu(UIMenu)
        case picker(ComposerActionPopover)
    }

    let id: String
    var icon: Icon?
    var title: String
    var tint: UIColor?
    var accessibilityLabel: String
    var accessibilityValue: String?
    var showsChevron = true
    var chrome: Chrome = .toolbar
    var collapsesToIcon = false
    /// A toolbar control whose title never gives way (the thinking level keeps
    /// its size in the compact row).
    var keepsFullTitle = false
    /// How UIKit orders a `.menu`'s rows. `.automatic` flips them for a menu
    /// that opens above its button, so a list whose order matters sets `.fixed`.
    var menuElementOrder: UIContextMenuConfiguration.ElementOrder = .automatic
    var kind: Kind
}

/// The thinking levels as every composer shows them: the pop-up menu at
/// regular width and `ComposerThinkingPickerController`'s popover at compact
/// width both list `displayOrder` and check the current level, so the chat and
/// Quick Session cannot disagree. The levels themselves come from the model's
/// advertised set (`ThinkingLevelMenuSource`); Save as Default is the host's
/// choice and chat-only.
@MainActor
enum ComposerThinkingOptions {
    /// Top to bottom: the strongest level first, Low (or Off) nearest the
    /// thumb at the bottom of the screen.
    static func displayOrder(of levels: [ThinkingLevel]) -> [ThinkingLevel] {
        levels.reversed()
    }

    /// The pop-up button's menu. The levels are already in display order, so
    /// the button must set `menuElementOrder = .fixed`: under `.automatic`
    /// UIKit reverses them whenever the menu opens above the button.
    static func menu(
        levels: [ThinkingLevel],
        selected: ThinkingLevel,
        onSelect: @escaping (ThinkingLevel) -> Void,
        onSaveDefault: (() -> Void)?
    ) -> UIMenu {
        // The items keep the popover's row identifiers.
        var items: [UIMenuElement] = displayOrder(of: levels).map { option in
            let action = UIAction(title: option.displayTitle, state: option == selected ? .on : .off) { _ in
                if option != selected { onSelect(option) }
            }
            action.accessibilityIdentifier = "session.toolbar.thinking.option.\(option.rawValue)"
            return action
        }
        if let onSaveDefault {
            let save = UIAction(title: "Save as Default") { _ in onSaveDefault() }
            save.accessibilityIdentifier = "session.toolbar.thinking.saveDefault"
            items.append(UIMenu(options: .displayInline, children: [save]))
        }
        return UIMenu(children: items)
    }
}

struct ComposerActionPopover {
    var preferredWidth: CGFloat = 220
    var make: @MainActor () -> UIViewController
    var update: (@MainActor (UIViewController) -> Void)?

    /// The thinking-level picker a thinking pill opens, refreshed while it is
    /// open, as `ComposerThinkingPickerController` itself presents it.
    @MainActor
    static func thinking(
        levels: [ThinkingLevel],
        selected: ThinkingLevel,
        colors: ComposerThemeColors,
        onSelect: @escaping (ThinkingLevel) -> Void,
        onSaveDefault: (() -> Void)?
    ) -> Self {
        Self(
            preferredWidth: 220,
            make: {
                ComposerThinkingPickerController.make(
                    levels: levels,
                    selected: selected,
                    colors: colors,
                    onSelect: onSelect,
                    onSaveDefault: onSaveDefault
                )
            },
            update: { screen in
                (screen as? ComposerThinkingPickerController)?.apply(
                    levels: levels,
                    selected: selected,
                    onSelect: onSelect,
                    onSaveDefault: onSaveDefault
                )
            }
        )
    }
}

struct ComposerOptionRow {
    var id: String
    var title: String
    var subtitle: String?
    var icon: UIImage?
    var isSelected: Bool
    var accessibilityIdentifier: String
    var accessibilityLabel: String?
}

@MainActor
extension ComposerAction {
    static func model(
        title: String,
        provider: String?,
        modelID: String? = nil,
        providerName: String? = nil,
        colors: ComposerThemeColors,
        chrome: Chrome = .toolbar,
        onTap: @escaping (UIView) -> Void
    ) -> ComposerAction {
        let size: CGFloat = chrome == .popUp ? 18 : 11
        let name = providerName?.trimmedNonEmpty
        let image: UIImage? = if let id = modelID?.trimmedNonEmpty {
            name.map { EntityIcon.image(.modelNamed(id, $0), size: size) } ?? EntityIcon.image(.model(id), size: size)
        } else if let provider = provider?.trimmedNonEmpty {
            name.map { EntityIcon.image(.providerNamed(provider, $0), size: size) }
                ?? EntityIcon.image(.provider(provider), size: size)
        } else {
            nil
        }
        let icon = image.map { Icon.image($0) }
        return ComposerAction(
            id: "session.toolbar.model",
            icon: icon,
            title: title,
            tint: colors.fg,
            accessibilityLabel: "Model",
            accessibilityValue: title,
            showsChevron: true,
            chrome: chrome,
            kind: .tap(.init(fromControl: onTap))
        )
    }

    static func thinking(
        level: ThinkingLevel,
        supported: [ThinkingLevel],
        tint: UIColor,
        colors: ComposerThemeColors,
        chrome: Chrome = .toolbar,
        onSelect: @escaping (ThinkingLevel) -> Void,
        onSaveDefault: (() -> Void)?
    ) -> ComposerAction {
        if chrome == .popUp {
            let menu = ComposerThinkingOptions.menu(
                levels: supported,
                selected: level,
                onSelect: onSelect,
                onSaveDefault: onSaveDefault
            )
            return ComposerAction(
                id: "session.toolbar.thinking",
                icon: .symbol("sparkle"),
                title: level.displayTitle,
                tint: tint,
                accessibilityLabel: "Thinking level",
                accessibilityValue: level.displayTitle,
                showsChevron: true,
                chrome: .popUp,
                collapsesToIcon: true,
                menuElementOrder: .fixed,
                kind: .menu(menu)
            )
        }
        return ComposerAction(
            id: "session.toolbar.thinking",
            icon: .symbol("sparkle"),
            title: level.compactTitle,
            tint: tint,
            accessibilityLabel: "Thinking level",
            accessibilityValue: level.displayTitle,
            showsChevron: true,
            chrome: .toolbar,
            keepsFullTitle: true,
            kind: .picker(.thinking(
                levels: supported,
                selected: level,
                colors: colors,
                onSelect: onSelect,
                onSaveDefault: onSaveDefault
            ))
        )
    }

    /// `agentName` nil is Pi: the toolbar pill shows only the Pi mark; a
    /// pop-up button spells out "Pi" beside it.
    static func agent(
        agentName: String?,
        icon: UIImage,
        colors: ComposerThemeColors,
        chrome: Chrome = .toolbar,
        rows: [ComposerOptionRow],
        isLoading: Bool,
        onSelect: @escaping (String?) -> Void
    ) -> ComposerAction {
        ComposerAction(
            id: "quickSession.agentPicker",
            icon: .image(icon),
            title: agentName ?? (chrome == .popUp ? "Pi" : ""),
            tint: colors.fg,
            accessibilityLabel: agentName.map { "Agent picker, current agent \($0)" }
                ?? "Agent picker, Pi with no agent",
            accessibilityValue: agentName ?? "Pi",
            showsChevron: true,
            chrome: chrome,
            collapsesToIcon: chrome == .toolbar,
            kind: .picker(ComposerActionPopover(
                preferredWidth: 280,
                make: {
                    ComposerOptionListController(
                        rows: rows,
                        isLoading: isLoading,
                        emptyMessage: "No saved Agents on this server.",
                        colors: colors,
                        preferredWidth: 280,
                        onSelect: { id in onSelect(id == "pi" ? nil : id) }
                    )
                },
                update: { screen in
                    (screen as? ComposerOptionListController)?.apply(
                        rows: rows,
                        isLoading: isLoading,
                        emptyMessage: "No saved Agents on this server.",
                        onSelect: { id in onSelect(id == "pi" ? nil : id) }
                    )
                }
            ))
        )
    }

    static func workspace(
        title: String,
        icon: UIImage,
        identifier: String,
        menu: UIMenu,
        colors: ComposerThemeColors
    ) -> ComposerAction {
        ComposerAction(
            id: identifier,
            icon: .image(icon),
            title: title,
            tint: colors.fg,
            accessibilityLabel: "Workspace picker, current workspace \(title)",
            accessibilityValue: title,
            showsChevron: true,
            chrome: .toolbar,
            kind: .menu(menu)
        )
    }

    static func reviewChip(id: String, title: String, systemImage: String, onTap: @escaping () -> Void) -> ComposerAction {
        ComposerAction(
            id: id,
            icon: .symbol(systemImage),
            title: title,
            tint: nil,
            accessibilityLabel: title,
            accessibilityValue: nil,
            showsChevron: false,
            chrome: .chip,
            kind: .tap(.init(onTap))
        )
    }

    static func reviewCancel(onTap: @escaping () -> Void) -> ComposerAction {
        ComposerAction(
            id: "chat.reviewComment.cancel",
            icon: .symbol("xmark"),
            title: "",
            tint: nil,
            accessibilityLabel: "Cancel comment",
            accessibilityValue: nil,
            showsChevron: false,
            chrome: .cancel,
            kind: .tap(.init(onTap))
        )
    }
}

@MainActor
extension ComposerActionRow {
    static func sessionToolbar(
        modelTitle: String,
        modelProvider: String?,
        modelID: String? = nil,
        modelProviderName: String? = nil,
        thinkingLevel: ThinkingLevel,
        thinkingTint: UIColor,
        supportedThinkingLevels: [ThinkingLevel],
        colors: ComposerThemeColors,
        chrome: ComposerAction.Chrome = .toolbar,
        onModelTap: @escaping (UIView) -> Void,
        onThinkingSelect: @escaping (ThinkingLevel) -> Void,
        onSaveThinkingAsDefault: (() -> Void)?
    ) -> ComposerActionRow {
        var trailing: [ComposerAction] = [
            .model(
                title: modelTitle,
                provider: modelProvider,
                modelID: modelID,
                providerName: modelProviderName,
                colors: colors,
                chrome: chrome,
                onTap: onModelTap
            ),
        ]
        if ThinkingLevelMenuSource.offersChoice(supportedThinkingLevels) {
            trailing.append(.thinking(
                level: thinkingLevel,
                supported: supportedThinkingLevels,
                tint: thinkingTint,
                colors: colors,
                chrome: chrome,
                onSelect: onThinkingSelect,
                onSaveDefault: onSaveThinkingAsDefault
            ))
        }
        return ComposerActionRow(trailing: trailing)
    }
}
