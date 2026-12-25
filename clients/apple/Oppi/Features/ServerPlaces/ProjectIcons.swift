import UIKit

/// Which icon has a workspace: the one place that says it for every screen. On a server that keeps
/// projects' icons (`ServerConnection.hasPlaceIcons`) it is its place's in the server's tree, which
/// follows every change; on any other the workspace's own.
///
/// A screen keeps one of these and calls `follow` in each `updateProperties()`, ahead of what draws the
/// icons, so the tree is there whether or not the sidebar is. It asks any other server for nothing.
@MainActor
final class ProjectIcons {
    private var trees: [ScreenWatch<PlaceTree>] = []

    func follow(_ connections: [ServerConnection?]) {
        trees = connections.compactMap { $0 }.filter(\.hasPlaceIcons).map(\.placeTree)
        trees.forEach { $0.resume() }
    }

    /// The icon chosen for the project `id`, else the server's own symbol for it (Global's); nil without
    /// either, and on a server that keeps no icons.
    static func icon(of id: String?, on connection: ServerConnection?) -> IconChoice? {
        guard let id, let connection, connection.hasPlaceIcons, let place = connection.heldPlaceTree?.value?[id] else { return nil }
        return icon(of: place)
    }

    static func icon(of place: PlaceTree.Node) -> IconChoice? {
        if let icon = place.icon, icon != .defaultValue { return icon }
        return place.symbol.map { .symbol($0) }
    }

    /// Whether to offer an icon for the project `id`. Whether this person may change it only the server
    /// knows: it says so when they save one.
    static func offersChoice(of id: String, on connection: ServerConnection?) -> Bool {
        connection?.hasPlaceIcons == true && connection?.heldPlaceTree?.value?.takesIcon(id) == true
    }

    static var choiceTitle: String { String(localized: "Icon…") }
    static let choiceIcon = IconRole.fileImage

    /// What a picker, a pill or a card draws for `workspace`.
    static func entity(of workspace: Workspace?, on connection: ServerConnection?) -> IconEntity {
        guard let workspace, connection?.hasPlaceIcons == true else {
            return .workspace(workspace?.icon, sandbox: workspace?.runtime == .sandbox)
        }
        return .project(icon(of: workspace.id, on: connection))
    }
}

// MARK: - Choosing one

extension IconPickerViewController {
    /// Opens the picker on a project's icon. The folder stands for none: choosing it takes the icon away.
    static func chooseIcon(ofProject place: ServerPlaceNavTarget, from presenter: UIViewController, root: AppRootEnvironment) {
        guard let connection = PaneEntries.connection(place.serverId, root.coordinator) else { return }
        Router.present(
            IconPickerViewController(source: .project(place.placeId, on: connection)),
            presentation: .iconPicker(for: presenter.traitCollection), from: presenter, theme: root.themeStore
        )
    }
}

extension IconPickerViewController.Source {
    @MainActor
    static func project(_ id: String, on connection: ServerConnection) -> Self {
        let folder = IconChoice.symbol(IconRole.entityWorkspace.appleName)
        // One this app cannot read is not the folder it draws as, so choosing the folder takes it away.
        let isUnreadable = connection.heldPlaceTree?.value?[id]?.icon == .defaultValue
        let client: () throws -> APIClient = { [weak connection] in
            guard let client = connection?.apiClient else { throw IconPickerViewController.offlineError }
            return client
        }
        return Self(
            purpose: .project,
            savedValue: isUnreadable ? .defaultValue : ProjectIcons.icon(of: id, on: connection) ?? folder,
            assetCache: connection.iconAssetCache,
            uploadAsset: { picture, contentType in
                try await saying { try await client().setProjectIcon(id, picture: picture, contentType: contentType) }
            },
            commit: { icon in
                // A picture's upload has set it.
                guard icon.assetId == nil else { return }
                try await saying { try await client().setProjectIcon(id, icon == folder ? .defaultValue : icon) }
            }
        )
    }

    /// A project that is gone and one this person may not change get the same bare 404.
    @MainActor
    private static func saying<Answer>(_ ask: () async throws -> Answer) async throws -> Answer {
        do {
            return try await ask()
        } catch APIError.server(status: 404, _) {
            throw APIError.server(status: 404, message: String(localized: "This project isn’t there any more, or you may not change it."))
        }
    }
}
