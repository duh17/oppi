import UIKit

extension PluginScreenRow.Artifact {
    /// What it is: the page's word, or by its name.
    var fileKind: ArtifactFile.Kind {
        if let kind { return ArtifactFile.Kind(rawValue: kind) ?? .file }
        return switch FileKind.detect(from: name).previewCategory {
        case .image: .picture
        case .video: .clip
        case .audio: .sound
        case .text, .pdf, .book: .document
        default: .file
        }
    }

    /// The file as the shared preview takes it. A path with a `session` stays relative to its folder.
    var shared: ArtifactFile { ArtifactFile(kind: fileKind, name: name, size: size ?? 0, path: file) }

    /// "Document · 48 KB"; without a size its kind alone.
    var about: String { size == nil ? shared.kindTitle ?? String(localized: "File") : shared.typeAndSize }
}

/// What an item made or is about (`artifacts`): what has a preview (`ArtifactPreviews`) side by side, three
/// across, then every other file as a row with its name, kind and size. A tap opens one in the app's own viewer.
final class PluginScreenArtifactsView: UIStackView {
    private static let gap: CGFloat = 8
    private static let across = 3
    private static let rowSide: CGFloat = 46

    /// For a cell whose own element lies over its content.
    private(set) var controls: [UIControl] = []

    init(
        _ artifacts: [PluginScreenRow.Artifact], width: CGFloat, identifier: String, palette: ThemePalette,
        loader: (PluginScreenRow.Artifact) -> ArtifactLoader, open: @escaping @MainActor (PluginScreenRow.Artifact) -> Void
    ) {
        super.init(frame: .zero)
        axis = .vertical
        spacing = Self.gap
        let tileSide = ((width - Self.gap * CGFloat(Self.across - 1)) / CGFloat(Self.across)).rounded(.down)
        func control(_ index: Int, _ artifact: PluginScreenRow.Artifact, side: CGFloat, isTile: Bool) -> UIControl {
            let control = ArtifactControl(artifact, side: side, isTile: isTile, from: loader(artifact), palette: palette)
            control.accessibilityIdentifier = "\(identifier).artifact.\(index)"
            control.addAction(UIAction { [weak control] _ in
                if control?.retry() != true { open(artifact) }
            }, for: .touchUpInside)
            return control
        }
        let listed = Array(artifacts.enumerated())
        let pictures = listed.filter { ArtifactPreviews.hasPreview($0.element.shared.kind) }
        for start in stride(from: 0, to: pictures.count, by: Self.across) {
            let line = pictures[start..<min(start + Self.across, pictures.count)].map { control($0.offset, $0.element, side: tileSide, isTile: true) }
            controls += line
            addArrangedSubview(ControlRowViews.stack(line + [ControlRowViews.spacer()], axis: .horizontal, spacing: Self.gap, alignment: .top))
        }
        for (index, artifact) in listed where !ArtifactPreviews.hasPreview(artifact.shared.kind) {
            let row = control(index, artifact, side: Self.rowSide, isTile: false)
            controls.append(row)
            addArrangedSubview(row)
        }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func add(_ button: UIButton) {
        controls.append(button)
        addArrangedSubview(button)
    }

    /// One file: its preview, and beside a small one what it is. The preview reads as it is made, which is as
    /// its row comes on screen.
    private final class ArtifactControl: UIControl {
        private let preview = ArtifactPreviewView()
        private let trouble = UILabel()

        init(_ artifact: PluginScreenRow.Artifact, side: CGFloat, isTile: Bool, from loader: ArtifactLoader, palette: ThemePalette) {
            super.init(frame: .zero)
            let ui = palette.ui
            preview.layer.cornerRadius = 10
            preview.layer.cornerCurve = .continuous
            // A tile says itself what is wrong with it.
            preview.hasRoomForWords = isTile
            trouble.font = .scaled(.caption1)
            trouble.textColor = ui.orange
            trouble.numberOfLines = 0
            trouble.isHidden = true
            preview.onTrouble = { [weak self] reason in
                self?.trouble.text = reason?.words
                self?.trouble.isHidden = isTile || reason == nil
                self?.accessibilityValue = reason?.words
            }
            var content: UIView = preview
            if !isTile {
                let words = ControlRowViews.stack([
                    ControlRowViews.label(artifact.name, style: .subheadline, color: ui.fg, lines: 2),
                    ControlRowViews.label(artifact.about, style: .footnote, color: ui.comment), trouble,
                ], spacing: 2)
                content = ControlRowViews.stack([preview, words], axis: .horizontal, spacing: 12, alignment: .center)
            }
            content.isUserInteractionEnabled = false
            content.translatesAutoresizingMaskIntoConstraints = false
            addSubview(content)
            NSLayoutConstraint.activate([
                preview.widthAnchor.constraint(equalToConstant: side),
                preview.heightAnchor.constraint(equalToConstant: side),
                content.topAnchor.constraint(equalTo: topAnchor),
                content.bottomAnchor.constraint(equalTo: bottomAnchor),
                content.leadingAnchor.constraint(equalTo: leadingAnchor),
                content.trailingAnchor.constraint(equalTo: trailingAnchor),
            ])
            isAccessibilityElement = true
            accessibilityTraits = .button
            accessibilityLabel = [artifact.name, artifact.about].joined(separator: ", ")
            preview.apply(artifact.shared, side: side, from: loader, look: AskStyle.preview(ComposerThemeColors(palette: palette)))
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override var isHighlighted: Bool {
            didSet { alpha = isHighlighted ? 0.6 : 1 }
        }

        /// Reads one again whose read failed; false when there is nothing to try again.
        func retry() -> Bool {
            guard preview.trouble?.canRetry == true else { return false }
            preview.retry()
            return true
        }
    }
}

extension PluginScreenViewController {
    /// The lock of the chat `artifact` is in.
    private func lockTarget(of artifact: PluginScreenRow.Artifact) -> ScopedLockTarget? {
        guard let session = artifact.session, let serverId = scopedServerId else { return nil }
        return lockTarget(ofChat: session, on: serverId, home: locks.homes[session].map { .init(session: session, workspace: $0) })
    }

    /// Whether the chat `artifact` is in is locked on this phone now: then nothing of it shows, here either.
    func isLocked(_ artifact: PluginScreenRow.Artifact) -> Bool { lockTarget(of: artifact).map(scopedLocks.isLocked) == true }

    /// In place of a locked chat's files: opens its lock, and the files show.
    func unlockButton(for artifact: PluginScreenRow.Artifact, identifier: String) -> UIButton {
        PageButtonStyle.button(PageButton(
            title: String(localized: "Unlock to See the Files"), image: .icon(.statusSignIn), meaning: .normal, identifier: identifier
        ) { [weak self] in
            guard let self, let target = lockTarget(of: artifact) else { return }
            _ = scopedLocks.gate(target) { [weak self] in self?.setNeedsUpdateProperties() }
        }, on: .content)
    }

    /// How `artifact` is read: as the signed-in person, from its chat's folder or the server's host.
    func access(to artifact: PluginScreenRow.Artifact) -> MarkdownResourceAccess {
        guard !isLocked(artifact), let connection, let api = connection.apiClient else { return .empty }
        return FileViewerFileAccess(
            source: artifact.session.map { .sessionFile(sessionId: $0) } ?? .hostFile, serverId: connection.currentServerId,
            workspaceId: "", worktreeId: nil, sessionId: artifact.session, workspaceRuntime: nil
        ).markdownResourceAccess(api: api, audioPlayer: connection.audioPlayer)
    }

    /// Opens `artifact`, which `row` shows, in the app's own viewer.
    func open(_ artifact: PluginScreenRow.Artifact, of row: String) {
        let lock = ScopedLockTarget.joined([lockTarget(of: artifact), lockTarget(ofRow: row)])
        if let lock, !scopedLocks.gate(lock, onUnlock: { [weak self] in self?.open(artifact, of: row) }) { return }
        guard let session = artifact.session else { return openFile(artifact.file, about: lock) }
        guard let serverId = connection?.currentServerId else { return }
        var target = WorkspaceLinkedFileNavTarget.sessionFile(
            serverId: serverId, workspaceId: "", sessionId: session, path: artifact.file, fileName: artifact.name
        )
        target.lock = lock
        Router.push(WorkspaceLinkedFileViewController(target: target, root: root), from: self)
    }

    /// The previews of `row`'s files, kept while the page shows them: a card drawn again reads none anew.
    func artifactsView(of row: PluginScreenRow, width: CGFloat, identifier: String) -> PluginScreenArtifactsView? {
        guard let all = row.artifacts, !all.isEmpty else { return nil }
        let artifacts = all.filter { !isLocked($0) }
        let key = AnyHashable([
            AnyHashable(all), AnyHashable(artifacts), AnyHashable(width), AnyHashable(ThemeRuntimeState.currentThemeID()),
            AnyHashable(drawsLargeText), AnyHashable(connection?.apiClient != nil),
        ])
        if let kept = artifactViews[row.id], kept.key == key { return kept.view }
        let view = PluginScreenArtifactsView(
            artifacts, width: width, identifier: identifier, palette: palette,
            loader: { access(to: $0).artifacts }, open: { [weak self] in self?.open($0, of: row.id) }
        )
        if let locked = all.first(where: isLocked) { view.add(unlockButton(for: locked, identifier: "\(identifier).unlock")) }
        artifactViews[row.id] = (key, view)
        return view
    }
}
