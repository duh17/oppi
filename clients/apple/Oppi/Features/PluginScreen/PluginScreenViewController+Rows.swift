import UIKit

// A plugin page's row builders: an item's spoken value, its action button and detail chevron, a
// button row's tap, and the form controls (fields, editors, choices, documents), each read from
// the row's own fields and the page's draft.
extension PluginScreenViewController {
    /// What an item's element says after its title: its subtitle, status, count and progress.
    func itemValue(_ row: PluginScreenRow, at now: Date) -> String {
        [
            row.subtitle,
            row.status?.text,
            row.since.map { ElapsedCount.spokenText(since: ElapsedCount.start(epochMilliseconds: $0), at: now) },
            row.progress.map { (min(max($0, 0), 1)).formatted(.percent.precision(.fractionLength(0))) },
        ].compactMap { $0 }.joined(separator: ", ")
    }

    /// `content` in a view at least as tall as a list row's minimum (44 pt with the item's insets),
    /// centred in it: a one-line row is a full tap target, a taller one is as tall as its lines.
    static func atLeastRowHeight(_ content: UIView) -> UIView {
        let container = UIView()
        content.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            content.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            content.topAnchor.constraint(greaterThanOrEqualTo: container.topAnchor),
            container.heightAnchor.constraint(
                greaterThanOrEqualToConstant: 44 - PluginScreenStyle.itemInsets.top - PluginScreenStyle.itemInsets.bottom
            ),
        ])
        return container
    }

    /// How far an item sets its title in from the row's content margin: the symbol's column and
    /// the space after it.
    func titleInset(of row: PluginScreenRow) -> CGFloat {
        row.symbol == nil && row.icon == nil ? 0 : PluginScreenStyle.symbolWidth + PluginScreenStyle.symbolGap
    }

    /// An item's action: a small bordered button, red for a destructive one, off while it
    /// runs. It asks first when its action has a confirmation.
    func actionButton(
        _ action: PluginScreenRow.ItemAction, row: PluginScreenRow, section: String, identifier id: String, enabled: Bool,
        style: SettingsStyle
    ) -> UIButton {
        let tint = action.role == "destructive" ? style.destructive : style.accent
        // The list cell does not pass its tint down to an accessory: the colours are the button's.
        let button = UIButton(configuration: PluginScreenStyle.actionConfiguration(title: action.title, tint: tint))
        button.tintColor = tint
        button.isEnabled = enabled && action.disabled != true
        button.accessibilityIdentifier = "\(id).action"
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.addAction(UIAction { [weak self, weak button] _ in
            self?.ask(
                action.confirm, destructive: action.role == "destructive", identifier: "\(id).action.confirm", anchor: button
            ) { self?.act(action.id, row: row.id, section: section) }
        }, for: .primaryActionTriggered)
        return button
    }

    /// The chevron that opens an item's detail in place: right while closed, down while open.
    func detailButton(_ row: PluginScreenRow, identifier id: String, style: SettingsStyle) -> UIButton {
        let open = expanded.contains(row.id)
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: open ? "chevron.down" : "chevron.right")
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .footnote)
            .applying(UIImage.SymbolConfiguration(weight: .semibold))
        configuration.baseForegroundColor = style.value
        // No vertical insets: on the title's line it sits on the text's baseline, as a glyph would;
        // the cell widens its tap target (`SidebarListCell.hitTest`).
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 0)
        let button = UIButton(configuration: configuration)
        button.contentHorizontalAlignment = .trailing
        button.accessibilityIdentifier = "\(id).detail"
        button.accessibilityLabel = String(localized: "Details")
        button.accessibilityValue = open ? String(localized: "Expanded") : String(localized: "Collapsed")
        button.addAction(UIAction { [weak self] _ in self?.toggleDetail(row.id) }, for: .primaryActionTriggered)
        return button
    }

    func tapButton(_ row: PluginScreenRow, section: String) {
        if let url = row.url { return openURL(url) }
        guard let action = row.action else { return }
        ask(
            row.confirm, destructive: row.role == "destructive", identifier: "\(identifier(row.id, in: section)).confirm",
            anchor: indexPath(for: row.id).flatMap(collectionView.cellForItem(at:))
        ) { [weak self] in self?.act(action, row: row.id, section: section) }
    }

    /// What an item opens on a tap: the page it pushes, its web page, its host file, its link, or
    /// its detail in place. A gone item opens nothing: a tap runs its own action, after a centred
    /// alert asks, as for an unexpected problem (the item the person tapped to open is not there).
    func openItem(_ row: PluginScreenRow) {
        if row.gone == true {
            guard let action = row.itemAction, let section = locate(row.id)?.section else { return }
            let perform: () -> Void = { [weak self] in self?.act(action.id, row: row.id, section: section) }
            guard let confirm = action.confirm else { return perform() }
            Confirmation(
                title: confirm.title, message: confirm.message, actionTitle: confirm.button, style: .alert,
                isDestructive: action.role == "destructive",
                actionIdentifier: "\(identifier(row.id, in: section)).action.confirm"
            ).present(from: self, anchor: nil, onConfirm: perform)
            return
        }
        if let page = row.push {
            open(page: page)
        } else if let url = row.url {
            openURL(url)
        } else if let file = row.file {
            openFile(file)
        } else if let link = row.link {
            openLink(link)
        } else if !row.detailRows.isEmpty {
            toggleDetail(row.id)
        }
    }

    /// VoiceOver's actions for an item: its menu's when it has one, else its swipe actions.
    func itemAccessibilityActions(_ row: PluginScreenRow, section: String) -> [UIAccessibilityCustomAction] {
        if let menu = row.menu, !menu.isEmpty {
            return menuAccessibilityActions(menu, row: row.id, section: section) + linkOpenAccessibilityActions(row)
        }
        return rowActions(for: row.id).map { action in
            UIAccessibilityCustomAction(name: action.title) { _ in
                action.handler { _ in }
                return true
            }
        }
    }

    func configureField(_ cell: SSHTerminalTextFieldCell, id: String) {
        guard let (row, section) = locate(id) else { return }
        cell.configure(
            text: draft[id].flatMap { if case .string(let text) = $0 { text } else { nil } } ?? "",
            placeholder: row.placeholder ?? row.label ?? "",
            identifier: identifier(row.id, in: section),
            label: row.label,
            isSecure: row.input == "secret",
            keyboard: row.input == "number" ? .numberPad : row.input == "url" ? .URL : .default,
            textColor: palette.ui.fg,
            enabled: pending.isEmpty
        ) { [weak self] text in self?.type(text, into: id) }
    }

    func configureEditor(_ cell: SettingsTextViewRowCell, id: String) {
        guard let (row, section) = locate(id) else { return }
        let lineHeight = UIFont.preferredFont(forTextStyle: .body).lineHeight
        let placeholder = row.placeholder ?? row.label ?? ""
        cell.configure(
            text: draft[id].flatMap { if case .string(let text) = $0 { text } else { nil } } ?? "",
            placeholder: placeholder,
            identifier: identifier(row.id, in: section),
            accessibilityLabel: placeholder,
            minHeight: lineHeight * 3 + SettingsTextViewRowCell.verticalInsets,
            maxHeight: lineHeight * 8 + SettingsTextViewRowCell.verticalInsets,
            onChange: { [weak self] text in self?.type(text, into: id) },
            onCaretMove: { [weak self] textView in
                guard let self, let range = textView.selectedTextRange else { return }
                let caret = textView.convert(textView.caretRect(for: range.end), to: collectionView)
                collectionView.scrollRectToVisible(caret.insetBy(dx: 0, dy: -12), animated: false)
            }
        )
        cell.textView.textColor = palette.ui.fg
        cell.textView.autocapitalizationType = .none
        cell.textView.autocorrectionType = .no
    }

    func configureMenu(_ cell: SettingsMenuRowCell, id: String) {
        guard let (row, section) = locate(id) else { return }
        let options = row.options ?? []
        let current = choice(of: row)
        cell.configure(
            title: row.label ?? "",
            identifier: identifier(row.id, in: section),
            isEnabled: row.disabled != true && !pending.contains(row.id),
            value: options.first { $0.value == current }?.title ?? current
        ) { [weak self] in
            options.map { option in
                SettingsMenuOption(title: option.title, selected: option.value == current) {
                    self?.change(row.id, to: .string(option.value))
                }
            }
        }
    }

    func configureSegmented(_ cell: AgentNativeEditSegmentedCell, id: String) {
        guard let (row, section) = locate(id) else { return }
        let options = row.options ?? []
        let current = choice(of: row)
        cell.configure(
            titles: options.map(\.title),
            selectedIndex: options.firstIndex { $0.value == current } ?? 0,
            identifier: identifier(row.id, in: section)
        ) { [weak self] index in
            guard options.indices.contains(index) else { return }
            self?.change(row.id, to: .string(options[index].value))
        }
    }

    /// A `markdown` row: its document, reading host files in its folder through the page's server.
    /// Its audio cards play through the connection's one player, as a chat's do, so a track
    /// started here is the one the now-playing pill shows and outlives the page.
    func configureMarkdown(_ cell: PluginScreenMarkdownCell, id: String) {
        guard let (row, section) = locate(id) else { return }
        let connection = connection
        let access = connection?.apiClient.map { api in
            FileViewerFileAccess(
                source: .hostFile, serverId: connection?.currentServerId, workspaceId: "", worktreeId: nil,
                sessionId: nil, workspaceRuntime: nil
            ).markdownResourceAccess(api: api, audioPlayer: connection?.audioPlayer)
        }
        cell.configure(
            row, identifier: identifier(row.id, in: section), access: access ?? .empty,
            themeID: ThemeRuntimeState.currentThemeID()
        )
    }

    func choice(of row: PluginScreenRow) -> String {
        if case .string(let value) = draft[row.id] { return value }
        return row.stringValue ?? ""
    }

    /// A toggle or choice changed: a form keeps it in its draft, any other page acts on it.
    func change(_ id: String, to value: JSONValue) {
        if isForm {
            draft[id] = value
            setNeedsUpdateProperties()
            return
        }
        guard let (row, section) = locate(id), let action = row.action else { return }
        act(action, row: id, section: section, values: [PluginScreenValue(field: id, value: value)])
    }
}
