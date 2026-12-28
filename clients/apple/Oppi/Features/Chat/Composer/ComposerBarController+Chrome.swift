import UIKit

/// Fills the built bar from the host's content: chrome, pills, and their popovers.
extension ComposerBarController {
    func applyChrome() {
        guard let host else { return }
        let content = host.content
        let colors = content.colors
        let padding = content.appliesOuterPadding ? UIEdgeInsets(top: 0, left: 16, bottom: 8, right: 16) : .zero
        rootStack.isLayoutMarginsRelativeArrangement = true
        rootStack.layoutMargins = padding

        capsule.apply(colors: colors, surface: content.askRequest == nil ? nil : AskStyle.surface(colors))
        for row in [textRow, actionRowStack] as [UIStackView] {
            row.layoutMargins.left = composerHorizontalPadding
            row.layoutMargins.right = composerHorizontalPadding
        }
        let context = ComposerAutocomplete.context(for: content.text, isBusy: content.isBusy)
        let slash: [SlashCommand]
        if case .slash(let query) = context {
            slash = ComposerAutocomplete.slashSuggestions(query: query, commands: content.slashCommands)
        } else {
            slash = []
        }
        slashPanel.apply(content: slash.isEmpty ? .empty : .slash(slash), colors: colors)
        filePanel.apply(
            content: ComposerModelMentions.panelContent(
                for: context,
                catalog: content.modelCatalog,
                files: content.fileSuggestions
            ),
            colors: colors
        )

        let activeUploads = content.attachmentUploads.flatMap { $0.batch.isActive ? $0.batch : nil }
        sendProgressView.apply(
            text: content.sendProgressText,
            // What is offered behind "+" opens: work under way too.
            isSending: content.isSending || content.isOpeningOffer,
            colors: colors,
            isUploading: activeUploads != nil,
            isPaused: activeUploads?.isPaused == true
        )
        attachmentStrip.apply(
            attachments: content.pendingAttachments,
            colors: colors,
            allowsMutation: !content.isSending,
            uploads: content.attachmentUploads
        )
        attachmentStripWrapper.setHiddenIfChanged(content.pendingAttachments.isEmpty)
        filePillStrip.apply(pointers: content.pendingRepoPointers, colors: colors)
        filePillStripWrapper.setHiddenIfChanged(content.pendingRepoPointers.isEmpty)

        let showActionRow = ComposerPolicy.shouldShowComposerActionRow(
            alwaysShowActionRow: content.alwaysShowActionRow,
            isBusy: content.isBusy,
            isInputFocused: isInputFocused,
            isKeyboardSuppressed: content.suppressKeyboard,
            hasAttachments: !content.pendingAttachments.isEmpty,
            hasRepoPointers: !content.pendingRepoPointers.isEmpty
        ) && content.showsAccessoryRow
        applyActionRowVisibility(showActionRow, minimumHeight: content.actionRowMinimumHeight, reduceMotion: content.reduceMotion)

        let showsBusy = ComposerPolicy.showsBusyModeSelector(
            isBusy: content.isBusy,
            hasAskRequest: content.askRequest != nil
        )
        busyModeButton.setHiddenIfChanged(!showsBusy || !showActionRow)
        if !showsBusy {
            // A tip shows once; each busy turn starts at zero until its tip
            // reports a height, so a tip left up by the last turn holds no space.
            busyTipNaturalHeight = 0
        }
        let tipHeight: CGFloat = showsBusy ? busyTipNaturalHeight : 0
        busyTipHeightConstraint?.constant = tipHeight
        busyTipContainer.setHiddenIfChanged(tipHeight <= 0)
        // A row of pop-up buttons (regular width) takes the "+" and the busy
        // send mode in the same style.
        let popUpRow = (content.actionRow.leading + content.actionRow.trailing).contains { $0.chrome == .popUp }
        let busyTitle = content.busyWords.mode(content.busyStreamingBehavior)
        if popUpRow {
            busyModeButton.applyPopUpStyle(colors: colors, title: busyTitle)
        } else {
            busyModeButton.apply(title: busyTitle, systemImage: nil, colors: colors, chevron: true)
        }
        busyModeButton.accessibilityValue = busyTitle

        textView.acceptsImagePaste = content.allowsAttachments
        textView.alternateReturnTitle = content.busyWords.title(.followUp)
        let leadingAttach = content.allowsAttachments && content.attachmentButtonPlacement == .leading
        let trailingAttach = content.allowsAttachments && content.attachmentButtonPlacement == .trailing
        attachButton.setHiddenIfChanged(!leadingAttach || !showActionRow)
        trailingAttachButton.setHiddenIfChanged(!trailingAttach || !showActionRow)
        if content.offers != shownOffers {
            shownOffers = content.offers
            attachButton.menu = attachmentMenu()
            trailingAttachButton.menu = attachmentMenu()
        }
        attachButton.isEnabled = !content.isSending
        trailingAttachButton.isEnabled = !content.isSending
        for button in [attachButton, trailingAttachButton] {
            if popUpRow {
                button.applyPopUpStyle(colors: colors, systemImage: "plus")
            } else {
                button.apply(title: nil, systemImage: "plus", colors: colors, symbolPointSize: 11)
            }
        }

        overlayExpand.tintColor = colors.comment
        expandInActionRow.tintColor = colors.comment

        applyActionPills(content.actionRow, colors: colors, showActionRow: showActionRow)
        // Buttons first: the draft's width depends on which of them show.
        applyPrimaryButton(content: content, colors: colors)
        applyMicChrome()
        applyTextView(content: content, colors: colors)
        refreshPresentedPopover(content.actionRow)

        refreshAskCard()
        applyAskViewport()
    }

    private func applyActionRowVisibility(_ showActionRow: Bool, minimumHeight: CGFloat, reduceMotion: Bool) {
        // The row hugs its pills unless the surface asks for a taller row.
        let minHeight = showActionRow ? minimumHeight : 0
        let visibilityChanged = lastShowActionRow.map { $0 != showActionRow } ?? false
        lastShowActionRow = showActionRow
        // The flag flips at once; only the resulting layout animates.
        actionRowStack.setHiddenIfChanged(!showActionRow)
        actionRowMinHeight?.constant = minHeight
        if visibilityChanged, !reduceMotion {
            UIView.animate(
                withDuration: 0.18,
                delay: 0,
                options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction],
                animations: { self.actionRowStack.layoutIfNeeded() }
            )
        }
    }

    private func applyActionPills(_ row: ComposerActionRow, colors: ComposerThemeColors, showActionRow: Bool) {
        leadingScroll.isScrollEnabled = row.leadingScrolls
        leadingFitsContent?.priority = row.leadingScrolls
            ? UILayoutPriority(UILayoutPriority.defaultLow.rawValue - 1)
            : .required
        fill(leadingStack, actions: row.leading, colors: colors)
        fill(trailingStack, actions: row.trailing, colors: colors)
        leadingScroll.setHiddenIfChanged(row.leading.isEmpty || !showActionRow)
        trailingStack.setHiddenIfChanged(row.trailing.isEmpty || !showActionRow)
        let keep = Set((row.leading + row.trailing).map(\.id))
        for (id, view) in pillViews where !keep.contains(id) {
            if isPresentedSource(view) { continue }
            view.removeFromSuperview()
            pillViews[id] = nil
        }
    }

    func fill(_ stack: UIStackView, actions: [ComposerAction], colors: ComposerThemeColors) {
        let next = actions.map { pillView(for: $0, colors: colors) }
        for view in stack.arrangedSubviews {
            if next.contains(where: { $0 === view }) { continue }
            if isPresentedSource(view) { continue }
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for (index, view) in next.enumerated() {
            if index < stack.arrangedSubviews.count, stack.arrangedSubviews[index] === view {
                continue
            }
            if view.superview === stack {
                stack.removeArrangedSubview(view)
                stack.insertArrangedSubview(view, at: min(index, stack.arrangedSubviews.count))
            } else if view.superview != nil {
                if isPresentedSource(view) { continue }
                view.removeFromSuperview()
                stack.insertArrangedSubview(view, at: min(index, stack.arrangedSubviews.count))
            } else {
                stack.insertArrangedSubview(view, at: min(index, stack.arrangedSubviews.count))
            }
        }
    }

    private func isPresentedSource(_ view: UIView) -> Bool {
        guard presentedPicker != nil, let presentedActionID else { return false }
        return pillViews[presentedActionID] === view
    }

    private func pillView(for action: ComposerAction, colors: ComposerThemeColors) -> UIView {
        let tint = action.tint ?? colors.fg
        let icon = action.chrome == .popUp ? popUpImage(for: action.icon) : image(for: action.icon, tint: tint)
        if let existing = pillViews[action.id] {
            configure(existing, action: action, icon: icon, tint: tint, colors: colors)
            return existing
        }
        let view: UIView
        switch action.chrome {
        case .toolbar:
            let button = ComposerToolbarPillButton()
            view = button
        case .popUp:
            view = ComposerPopUpButton()
        case .chip:
            let button = ComposerActionChipButton()
            view = button
        case .cancel:
            let button = ComposerActionCancelButton()
            view = button
        }
        view.accessibilityIdentifier = action.id
        pillViews[action.id] = view
        configure(view, action: action, icon: icon, tint: tint, colors: colors)
        bindAction(view, id: action.id, kind: action.kind)
        return view
    }

    private func configure(
        _ view: UIView,
        action: ComposerAction,
        icon: UIImage?,
        tint: UIColor,
        colors: ComposerThemeColors
    ) {
        view.accessibilityLabel = action.accessibilityLabel
        view.accessibilityValue = action.accessibilityValue ?? ""
        switch action.chrome {
        case .toolbar:
            let button = view as? ComposerToolbarPillButton
            button?.apply(
                title: action.title,
                icon: icon,
                tint: tint,
                showsChevron: action.showsChevron,
                colors: colors,
                collapsible: action.collapsesToIcon,
                keepsFullTitle: action.keepsFullTitle
            )
        case .popUp:
            var hasMenu = false
            if case .menu = action.kind { hasMenu = true }
            (view as? ComposerPopUpButton)?.apply(
                title: action.title,
                icon: icon,
                tint: tint,
                fill: ComposerPopUpButton.fill(for: colors),
                collapsible: action.collapsesToIcon,
                hasMenu: hasMenu
            )
        case .chip:
            (view as? ComposerActionChipButton)?.apply(
                title: action.title,
                systemImage: symbolName(action.icon),
                colors: colors
            )
        case .cancel:
            (view as? ComposerActionCancelButton)?.apply(colors: colors)
        }
        if let button = view as? UIButton, case .menu(let menu) = action.kind {
            button.menu = menu
            button.preferredMenuElementOrder = action.menuElementOrder
            button.showsMenuAsPrimaryAction = true
        }
    }

    private func bindAction(_ view: UIView, id: String, kind: ComposerAction.Kind) {
        guard let button = view as? UIButton else { return }
        switch kind {
        case .tap, .picker:
            button.showsMenuAsPrimaryAction = false
            button.addAction(UIAction { [weak self, weak button] _ in
                guard let button else { return }
                self?.performAction(id: id, control: button)
            }, for: .touchUpInside)
        case .menu:
            break
        }
    }

    private func performAction(id: String, control: UIView) {
        let actions = (host?.content.actionRow.leading ?? []) + (host?.content.actionRow.trailing ?? [])
        guard let action = actions.first(where: { $0.id == id }) else { return }
        switch action.kind {
        case .tap(let handler):
            handler.run(control)
        case .picker:
            presentActionPopover(id: id)
        case .menu:
            break
        }
    }

    func image(for icon: ComposerAction.Icon?, tint: UIColor) -> UIImage? {
        switch icon {
        case .image(let image):
            return image
        case .symbol(let name):
            let configuration = UIImage.SymbolConfiguration(pointSize: 11, weight: .medium)
            return UIImage(systemName: name, withConfiguration: configuration)?
                .withTintColor(tint, renderingMode: .alwaysOriginal)
        case .monogram(let text):
            return renderMonogram(text, tint: tint)
        case nil:
            return nil
        }
    }

    /// A pop-up button's icon: a symbol at body size that takes the button's
    /// tint, or the image as given (a provider mark).
    private func popUpImage(for icon: ComposerAction.Icon?) -> UIImage? {
        if case .symbol(let name) = icon {
            return UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(textStyle: .body))
        }
        return image(for: icon, tint: .label)
    }

    /// True while a hardware Esc belongs to the composer itself: an input
    /// method's marked text, or a pop-up button's menu that is open. A screen's
    /// own Esc command steps aside then (Quick Session's `canPerformAction`).
    var keepsEscapeKey: Bool {
        textView.isComposingMarkedText
            || trailingStack.arrangedSubviews.contains { ($0 as? ComposerPopUpButton)?.isMenuOpen == true }
    }

    /// Fits the row's compact toolbar pills and regular-width pop-up controls.
    func fitActionRow() {
        fitPopUpActions()
        fitToolbarActions()
    }

    /// Fits the compact row's toolbar pills to the width the row leaves once
    /// the other controls are placed (`ComposerPopUpFit`): a control that can
    /// collapse gives up its title for its round icon first, then a control
    /// that may truncate keeps its floor (about eight letters for the model)
    /// and cuts its title at the tail. The thinking level and "+" keep their
    /// size. Derived from the measured widths, never squeezed inside a button.
    func fitToolbarActions() {
        let showsLeading = !leadingScroll.isHidden
        let showsTrailing = !trailingStack.isHidden
        guard !actionRowStack.isHidden, actionRowStack.bounds.width > 0, showsLeading || showsTrailing else { return }
        var pills: [ComposerToolbarPillButton] = []
        if showsLeading { pills += leadingStack.arrangedSubviews.compactMap { $0 as? ComposerToolbarPillButton } }
        if showsTrailing { pills += trailingStack.arrangedSubviews.compactMap { $0 as? ComposerToolbarPillButton } }
        guard !pills.isEmpty else { return }
        let items = pills.map(\.fitItem)
        let order = pills.indices.filter { items[$0].iconOnly != nil } + pills.indices.filter { items[$0].iconOnly == nil }
        let others = actionRowStack.arrangedSubviews.filter {
            !$0.isHidden && $0 !== leadingScroll && $0 !== trailingStack && $0 !== spacer
        }
        let occupied = others.reduce(0) { total, view in
            let natural = view.intrinsicContentSize.width
            return total + (natural == UIView.noIntrinsicMetric ? view.bounds.width : natural)
        }
        let visibleArranged = actionRowStack.arrangedSubviews.filter { !$0.isHidden }
        let gaps = actionRowStack.spacing * CGFloat(max(visibleArranged.count - 1, 0))
        let margins = actionRowStack.layoutMargins
        let internalSpacing = [leadingStack, trailingStack].reduce(0) { total, stack in
            let count = stack.arrangedSubviews.filter { !$0.isHidden }.count
            return total + stack.spacing * CGFloat(max(count - 1, 0))
        }
        let available = actionRowStack.bounds.width - margins.left - margins.right
            - occupied - gaps - internalSpacing
        let results = ComposerPopUpFit.resolve(order.map { items[$0] }, available: available, spacing: 0)
        for (position, index) in order.enumerated() { pills[index].setDisplay(results[position]) }
    }

    /// Fits the pop-up controls to the width the trailing stack has left once
    /// the row's other controls are placed (`ComposerPopUpFit`). Derived from
    /// those widths and the buttons' full sizes, never from the buttons' own
    /// current size, so it settles in one pass.
    func fitPopUpActions() {
        let all = trailingStack.arrangedSubviews.compactMap { $0 as? ComposerPopUpButton }
        guard !all.isEmpty, !trailingStack.isHidden, actionRowStack.bounds.width > 0 else { return }
        // Controls that can drop to an icon give up room first, then the rest
        // from the leading end (Quick Session: the Agent before the model).
        let items = all.map(\.fitItem)
        let order = all.indices.filter { items[$0].iconOnly != nil } + all.indices.filter { items[$0].iconOnly == nil }
        // The spacer's width is slack, not occupied room.
        let others = actionRowStack.arrangedSubviews.filter { !$0.isHidden && $0 !== trailingStack && $0 !== spacer }
        let gaps = actionRowStack.spacing * CGFloat(others.count + 1)
        let margins = actionRowStack.layoutMargins
        // Their natural widths, not their bounds: a control that just appeared
        // (Steering when a turn starts) has no bounds until this pass places it.
        let occupied = others.reduce(0) { total, view in
            let natural = view.intrinsicContentSize.width
            return total + (natural == UIView.noIntrinsicMetric ? view.bounds.width : natural)
        }
        let available = actionRowStack.bounds.width - margins.left - margins.right - occupied - gaps
        let results = ComposerPopUpFit.resolve(
            order.map { items[$0] },
            available: available,
            spacing: trailingStack.spacing
        )
        for (position, index) in order.enumerated() { all[index].setDisplay(results[position]) }
    }

    private func symbolName(_ icon: ComposerAction.Icon?) -> String? {
        if case .symbol(let name) = icon { return name }
        return nil
    }

    private func renderMonogram(_ text: String, tint: UIColor) -> UIImage {
        let size: CGFloat = 11
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size))
        return renderer.image { _ in
            let attributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: size * 0.8, weight: .heavy),
                .foregroundColor: tint,
            ]
            let string = text as NSString
            let textSize = string.size(withAttributes: attributes)
            string.draw(
                at: CGPoint(x: (size - textSize.width) / 2, y: (size - textSize.height) / 2),
                withAttributes: attributes
            )
        }
    }
}
