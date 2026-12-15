import UIKit

/// Places the app's keyboard commands (`KeyboardCommand`) in the main menu, which
/// iPadOS shows in the menu bar and in the Command-hold shortcut overlay. A
/// system menu that already has the command's job (Close, Settings, Sidebar)
/// gives it its place; the rest sit in View and a Session menu. Edit > Find is
/// the system's own. The window answers both (`AppWindow`).
@MainActor
enum KeyboardCommandMenu {
    static let sessionMenuID = UIMenu.Identifier("\(AppIdentifiers.subsystem).menu.session")
    static let panesMenuID = UIMenu.Identifier("\(AppIdentifiers.subsystem).menu.panes")

    static func build(into builder: any UIMenuBuilder, action: Selector) {
        func item(_ command: KeyboardCommand) -> UICommand { command.makeMenuCommand(action: action) }
        func inline(_ commands: [KeyboardCommand], identifier: UIMenu.Identifier? = nil) -> UIMenu {
            UIMenu(identifier: identifier, options: .displayInline, children: commands.map(item))
        }

        builder.insertChild(inline([.newSession]), atStartOfMenu: .file)

        if builder.menu(for: .close) != nil {
            builder.replace(menu: .close, with: inline([.close], identifier: .close))
        } else {
            builder.insertChild(inline([.close]), atEndOfMenu: .file)
        }

        if builder.menu(for: .preferences) != nil {
            builder.replace(menu: .preferences, with: inline([.settings], identifier: .preferences))
        } else {
            builder.insertChild(inline([.settings]), atStartOfMenu: .application)
        }

        if builder.menu(for: .sidebar) != nil {
            builder.replace(menu: .sidebar, with: inline([.toggleSidebar], identifier: .sidebar))
            builder.insertSibling(inline([.toggleFileTree]), afterMenu: .sidebar)
        } else {
            builder.insertChild(inline([.toggleSidebar, .toggleFileTree]), atStartOfMenu: .view)
        }
        builder.insertChild(inline(KeyboardCommand.panes.map(KeyboardCommand.pane)), atStartOfMenu: .view)
        builder.insertChild(inline([.showPinned]), atStartOfMenu: .view)
        builder.insertChild(
            UIMenu(
                title: String(localized: "Panes"), identifier: panesMenuID,
                children: KeyboardCommand.paneSections.map { inline($0) }
            ),
            atEndOfMenu: .view
        )

        let session = UIMenu(
            title: String(localized: "Session"),
            identifier: sessionMenuID,
            children: [.stop, .focusComposer, .nextSession, .previousSession].map(item)
        )
        builder.insertSibling(session, afterMenu: .view)
    }
}

extension AppDelegate {
    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard builder.system == .main else { return }
        KeyboardCommandMenu.build(into: builder, action: #selector(AppWindow.performKeyboardCommand(_:)))
    }
}

/// The app's window. It answers the keyboard commands and the system Find
/// itself, from the responder chain, so a command typed in a window acts in
/// that window's focused leaf and never in another window.
final class AppWindow: UIWindow {
    /// The app root the front screen sees, found as the app's own UIKit code
    /// finds it (`AppRootEnvironment.near`: the window's in the real scene, a
    /// fixture's in a UI harness), else the window's.
    private var commandSurface: LiveKeyboardCommandSurface? {
        let frontRoot = FrontScreens.screens(in: self).lazy.compactMap { AppRootEnvironment.near($0) }.first
        return (frontRoot ?? traitCollection.appRootEnvironment).map { LiveKeyboardCommandSurface(root: $0, window: self) }
    }

    @objc func performKeyboardCommand(_ sender: UICommand) {
        guard let id = sender.propertyList as? String, let command = KeyboardCommand(id: id),
              let resolved = commandSurface?.resolve(command) else { return }
        Telemetry.record(AppFeatureOpen(feature: .keyboardShortcut))
        resolved.run()
    }

    /// The menu item is on only while its owner is available, and says what it
    /// would do now (Show or Hide).
    override func validate(_ command: UICommand) {
        guard command.action == #selector(performKeyboardCommand(_:)),
              let id = command.propertyList as? String, let keyboardCommand = KeyboardCommand(id: id) else {
            super.validate(command)
            return
        }
        let hidden: UIMenuElement.Attributes = keyboardCommand.isHidden ? .hidden : []
        guard let resolved = commandSurface?.resolve(keyboardCommand) else {
            // A disabled Cmd-W falls through to the system's Close Window, which
            // would end the app's only window. Close stays enabled and does nothing.
            command.attributes = keyboardCommand == .close ? [] : hidden.union(.disabled)
            return
        }
        command.title = resolved.title
        command.attributes = hidden
    }

    // MARK: Find

    /// The system Edit > Find, Find Next and Find Previous reach the window
    /// when no focused view has a find of its own: they search the content in
    /// front, or drive its search bar.
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        switch action {
        case #selector(UIResponder.find(_:)): commandSurface?.find() != nil
        case #selector(UIResponder.findNext(_:)): commandSurface?.findAgain(forward: true) != nil
        case #selector(UIResponder.findPrevious(_:)): commandSurface?.findAgain(forward: false) != nil
        default: super.canPerformAction(action, withSender: sender)
        }
    }

    override func find(_ sender: Any?) {
        commandSurface?.find()?()
    }

    override func findNext(_ sender: Any?) {
        commandSurface?.findAgain(forward: true)?()
    }

    override func findPrevious(_ sender: Any?) {
        commandSurface?.findAgain(forward: false)?()
    }
}
