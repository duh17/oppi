import UIKit

// A plugin page's section headings, its switcher, and Edit: what the page's `switcher` and `edit`
// and a section's `layout`, `menu` and `reorderable` draw (`PluginScreenViewController`).
extension PluginScreenViewController {
    /// The collections' own parts of the list: their headings beside the kit's, Edit's moves,
    /// and the switcher's band under the bar.
    func installCollections() {
        let heading = UICollectionView.SupplementaryRegistration<PluginScreenSectionHeader>(
            elementKind: PluginScreenSectionHeader.kind
        ) { [weak self] header, _, indexPath in self?.configureHeading(header, at: indexPath) }
        let kit = dataSource?.supplementaryViewProvider
        dataSource?.supplementaryViewProvider = { collectionView, kind, indexPath in
            kind == PluginScreenSectionHeader.kind
                ? collectionView.dequeueConfiguredReusableSupplementary(using: heading, for: indexPath)
                : kit?(collectionView, kind, indexPath)
        }
        dataSource?.reorderingHandlers.canReorderItem = { [weak self] slot in
            guard let self, let item = slot.pageItem else { return false }
            return editOrder?.section(of: item) != nil
        }
        dataSource?.reorderingHandlers.didReorder = { [weak self] transaction in
            guard let self else { return }
            let snapshot = transaction.finalSnapshot
            // A folded section shows none of its items: its order stays as it was.
            let open = snapshot.sectionIdentifiers.filter { id in
                content?.sections.first { $0.id == id }.map { !isFolded($0) } ?? false
            }
            editOrder?.take(open.map { section in
                (section, snapshot.itemIdentifiers(inSection: section).compactMap(\.pageItem))
            })
        }
        collectionView.addGestureRecognizer(moveGesture)
        collectionView.addGestureRecognizer(holdGesture)
        switcherBand.isHidden = true
        // The bar's scroll edge effect reaches under the switcher, so rows pass under it frosted.
        let edge = UIScrollEdgeElementContainerInteraction()
        edge.scrollView = collectionView
        edge.edge = .top
        switcherBand.addInteraction(edge)
        bandControls.axis = .horizontal
        bandControls.alignment = .center
        for view in [switcherControl, bandControls, switcherBand] as [UIView] { view.translatesAutoresizingMaskIntoConstraints = false }
        switcherBand.addSubview(switcherControl)
        switcherBand.addSubview(bandControls)
        view.addSubview(switcherBand)
        // No wider than the controls it holds; with none, the switcher keeps the whole band.
        let collapsed = bandControls.widthAnchor.constraint(equalToConstant: 0)
        collapsed.priority = .defaultLow + 1
        NSLayoutConstraint.activate([
            collapsed,
            switcherBand.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            switcherBand.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            switcherBand.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            switcherControl.topAnchor.constraint(equalTo: switcherBand.topAnchor, constant: 4),
            switcherControl.bottomAnchor.constraint(equalTo: switcherBand.bottomAnchor, constant: -8),
            switcherControl.leadingAnchor.constraint(equalTo: switcherBand.leadingAnchor, constant: 16),
            bandControls.leadingAnchor.constraint(equalTo: switcherControl.trailingAnchor, constant: 8),
            bandControls.trailingAnchor.constraint(equalTo: switcherBand.trailingAnchor, constant: -16),
            bandControls.centerYAnchor.constraint(equalTo: switcherControl.centerYAnchor),
        ])
    }

    func configureHeading(_ heading: PluginScreenSectionHeader, at indexPath: IndexPath) {
        guard let id = dataSource?.sectionIdentifier(for: indexPath.section),
              let section = content?.sections.first(where: { $0.id == id }) else { return }
        let folded = isFolded(section)
        let identifier = "screen.\(entry).\(page).\(id)"
        let menu = !isScopedChatLocked && section.menu?.isEmpty == false ? section.menu : nil
        let make: (() -> [UIMenuElement])? = menu.map { menu in
            { [weak self] in self?.menuElements(menu, row: nil, section: id, identifier: identifier) ?? [] }
        }
        heading.configure(
            PluginScreenSectionHeader.Content(
                title: header(of: section), folded: isFoldable(section) ? folded : nil, count: section.rows.count,
                menu: make, menuEnabled: editOrder == nil, isDropTarget: dropTarget == id,
                identifier: identifier, palette: palette
            ),
            controls: holdsTopTrailingControls(id) ? topTrailingControls : nil
        ) { [weak self] in self?.setFolded(!folded, section: id) }
    }

    /// Headings are not rows, so a reconfigure does not reach them: each pass draws the shown
    /// ones again.
    func refreshHeadings() {
        let kind = PluginScreenSectionHeader.kind
        for indexPath in collectionView.indexPathsForVisibleSupplementaryElements(ofKind: kind) {
            guard let heading = collectionView.supplementaryView(forElementKind: kind, at: indexPath) as? PluginScreenSectionHeader else { continue }
            configureHeading(heading, at: indexPath)
        }
    }

    /// The switcher the page shows now: none on a form, a locked chat, or a page in its own state.
    var shownSwitcher: PluginScreenPage.Switcher? {
        !isScopedChatLocked && content?.state == nil && !isForm ? content?.switcher : nil
    }

    /// The switcher goes in the window's toolbar, on a Mac page whose own item (or its pinned
    /// route's) the bar shows; a chat view in its chat's drawer is under the chat's bar, not its own.
    var switcherInToolbar: Bool {
        guard PlatformCapabilities.switchersInToolbar, let bar = navigationController, !bar.isNavigationBarHidden else { return false }
        let owner = parent is any PinnedServerRouting ? parent : self
        return owner?.parent === bar
    }

    /// The switcher shows in its band under the bar (at a drawer's top), which then holds the
    /// surface's controls at its trailing end, and the host row moves under the page's sections.
    var switcherInBand: Bool { shownSwitcher != nil && !switcherInToolbar }

    func updateSwitcher() {
        let switcher = shownSwitcher
        let identifier = "screen.\(entry).\(page).switcher"
        for control in [switcherControl, toolbarSwitcher] {
            guard let switcher else { continue }
            control.show(switcher, selected: choosing ?? switcher.selected, identifier: identifier) { [weak self] option in
                self?.choose(option, in: switcher.id)
            }
        }
        let item = pinnedRouteNavigationItem
        if switcherInToolbar, switcher != nil {
            if item.titleView !== toolbarSwitcher { item.titleView = toolbarSwitcher }
        } else if item.titleView === toolbarSwitcher {
            item.titleView = nil
        }
        let band = switcherInBand
        if let controls = topTrailingControls {
            if band, controls.superview !== bandControls {
                bandControls.addArrangedSubview(controls)
            } else if !band, controls.superview === bandControls {
                // Back on the first header line, where the list puts them.
                controls.removeFromSuperview()
                refreshHeadings()
            }
        }
        if switcherBand.isHidden == band {
            switcherBand.isHidden = !band
            view.setNeedsLayout()
        }
    }

    /// The option this device chose last, when the screen's first page comes with a switcher
    /// that offers it and shows another; nil otherwise, and for every page after the first.
    func rememberedOption(on next: PluginScreenPage?) -> (PluginScreenPage.Switcher.Option, String)? {
        guard !recalledOption, let next, next.state?.kind != "loading" else { return nil }
        recalledOption = true
        guard shownPage == page, let switcher = next.switcher, let server = connection?.currentServerId,
              let chosen = memory.chosenOption(switcher: switcher.id, server: server, entry: entry, scope: scope, page: page),
              chosen != switcher.selected, let option = switcher.options.first(where: { $0.id == chosen }) else { return nil }
        return (option, switcher.id)
    }

    /// Watches `option`'s page in place of the shown one, and keeps the choice on this device.
    func choose(_ option: PluginScreenPage.Switcher.Option, in switcher: String) {
        if let server = connection?.currentServerId {
            memory.choose(option.id, switcher: switcher, server: server, entry: entry, scope: scope, page: page)
        }
        guard option.page != shownPage else { return }
        if editOrder != nil { finishEditing() }
        choosing = option.id
        endWatch()
        replica = PluginScreenReplica()
        shownPage = option.page
        failures = [:]
        expanded = []
        openCounts = [:]
        showsAll = []
        parts = [:]
        startWatching()
    }

    /// In Edit, an open section Edit moves items into that has none now: it shows a slot where a
    /// dragged one lands (`PluginScreenDropSlotCell`), and no footer.
    func showsDropSlot(_ section: PluginScreenPage.Section) -> Bool {
        guard let editOrder, let content, editOrder.moves(section.id), !isFolded(section) else { return false }
        return editOrder.items(in: section, of: content).isEmpty
    }

    /// Whether the drop slot `item` takes a tile's place: in a tiles section while tiles fit.
    func dropSlotIsTile(_ item: String) -> Bool {
        let section = String(item.dropFirst(Self.dropSlot.count))
        return tilesFit && content?.sections.first { $0.id == section }?.layout == .tiles
    }

    func toggleEditing() {
        if editOrder != nil { return finishEditing() }
        guard let content, content.edit != nil, sentOrder == nil, !isSearching else { return }
        editOrder = PluginScreenEditOrder(content)
    }

    /// Done: the sections whose items moved, sent once to the page's edit action; the new order
    /// shows until the page that follows it comes. Nothing moved, nothing is sent. The order goes
    /// on the watch it was made on, which stays until the answer comes: a switch or leaving the
    /// page right after Done sends it to no other page's watch.
    func finishEditing() {
        guard let order = editOrder else { return }
        editOrder = nil
        guard let content, let action = content.edit?.action else { return }
        let changes = order.changes(from: content)
        guard !changes.isEmpty, let stream, let watch = watchId else { return }
        sentOrder = order
        sentOrderAnswered = false
        orderWatch = watch
        Task { [weak self] in
            let result = await stream.act(watch: watch, action: action, row: nil, values: nil, order: changes)
            guard let self else { return stream.unwatch(watch) }
            if orderWatch == watch { orderWatch = nil }
            if watch != watchId { stream.unwatch(watch) }
            orderAnswered(result.ok)
            apply(result, section: nil)
        }
    }

    /// Stops watching the shown page; Done's order keeps its watch until its answer comes.
    func endWatch() {
        if let watchId, watchId != orderWatch { stream?.unwatch(watchId) }
        watchId = nil
    }

    /// Done's answer. A refusal shows the page as the server has it, with its words. The page the
    /// order drew may reach the app before the answer or after it: the order shows until it
    /// does, or a moment longer when nothing changed.
    func orderAnswered(_ ok: Bool) {
        guard ok, let sentOrder, let content else { return self.sentOrder = nil }
        if PluginScreenEditOrder(content) == sentOrder { return self.sentOrder = nil }
        sentOrderAnswered = true
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, sentOrderAnswered else { return }
            self.sentOrder = nil
        }
    }

    /// Edit's drag of a tile or a session card; a row moves by its reorder control. The dragged
    /// one lifts off the page.
    @objc func moveItem(_ gesture: UILongPressGestureRecognizer) {
        let point = gesture.location(in: collectionView)
        switch gesture.state {
        case .began:
            guard let indexPath = collectionView.indexPathForItem(at: point),
                  collectionView.beginInteractiveMovementForItem(at: indexPath) else { return }
            lifted = collectionView.cellForItem(at: indexPath)
            Self.lift(lifted, true)
        case .changed:
            collectionView.updateInteractiveMovementTargetPosition(point)
        case .ended:
            collectionView.endInteractiveMovement()
            Self.lift(lifted, false)
        default:
            collectionView.cancelInteractiveMovement()
            Self.lift(lifted, false)
        }
    }

    /// A dragged tile or card a little larger, over a shadow, as a lifted item is; its content
    /// only, so the list's own placing of the cell stays as it is.
    static func lift(_ cell: UICollectionViewCell?, _ up: Bool) {
        guard let view = cell?.contentView else { return }
        view.layer.shadowColor = UIColor.black.cgColor
        view.layer.shadowRadius = 14
        view.layer.shadowOffset = CGSize(width: 0, height: 8)
        UIView.animate(withDuration: 0.18) {
            view.transform = up ? CGAffineTransform(scaleX: 1.06, y: 1.06) : .identity
            view.layer.shadowOpacity = up ? 0.35 : 0
        }
    }

    /// In Edit a finger (or the pointer's button) down on the list holds it still, whatever it
    /// drags: a tile, a card, or a row by its handle. A new snapshot would pull the item from
    /// under it; what came meanwhile shows once it lifts.
    @objc func holdChanged(_ gesture: UILongPressGestureRecognizer) {
        switch gesture.state {
        case .began:
            isMoving = true
        case .ended, .cancelled, .failed:
            guard isMoving else { return }
            isMoving = false
            dropTarget = nil
            setNeedsUpdateProperties()
        default:
            break
        }
    }
}

extension PluginScreenViewController: UIGestureRecognizerDelegate {
    /// Edit's drag starts on a tile or a session card that Edit moves.
    func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard gesture === moveGesture else { return true }
        guard let indexPath = collectionView.indexPathForItem(at: gesture.location(in: collectionView)),
              let item = dataSource?.itemIdentifier(for: indexPath)?.pageItem,
              editOrder?.section(of: item) != nil else { return false }
        return [.tile, .session].contains(rowCell(item))
    }

    /// The hold only watches: every other gesture on the list goes on as it would.
    func gestureRecognizer(
        _ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
        gesture === holdGesture || other === holdGesture
    }
}
