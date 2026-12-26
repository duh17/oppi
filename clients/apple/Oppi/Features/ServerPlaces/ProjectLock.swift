import Foundation

/// The lock of a project of a server's tree, in the menu of its page and of its sidebar row: the one Project
/// Settings and a chat's menu set (`ScopedLockService`). Locking never asks and covers at once; opening it
/// for now and taking it off both ask for device authentication. One that is closed by the lock of a project
/// above says whose, and that lock comes off there; one that is closed as Private (`ScopedLockService.locksPrivate`)
/// says so, and only its server and the switch in Server Settings end that.
@MainActor
enum ProjectLock {
    /// `tree` has the projects' names, `server` is its server's.
    static func items(_ place: ServerPlaceNavTarget, tree: PlaceTree?, server: String?, locks: ScopedLockService = .shared) -> [PaneMenuItem] {
        let target = place.lockTarget
        let scope = target.scope
        var items: [PaneMenuItem] = []
        if locks.isLocked(target) {
            let holder = locks.projectHolding(target)
            let isPrivate = locks.isLockedAsPrivate(scope)
            let why: String? = if isPrivate {
                server.map { String(localized: "Locked: Private in \($0)") } ?? String(localized: "Locked: Private")
            } else {
                holder.map { holder in
                    tree?[holder].map { String(localized: "Locked with \($0.title)") } ?? String(localized: "Locked with the project above")
                }
            }
            // The cover's button, whichever lock holds the project.
            let symbol = locks.authenticationMethod.systemImage
            items.append(item(String(localized: "Unlock for Now"), subtitle: why, symbol: symbol, id: "unlock") {
                Task { _ = await locks.authorize(target) }
            })
            if holder != nil || isPrivate && !locks.isFlagged(scope) { return items }
        }
        if locks.isFlagged(scope) {
            items.append(item(String(localized: "Remove Lock"), symbol: IconRole.actionUnlock.appleName, id: "removeLock") {
                Task { _ = await locks.removeLock(scope) }
            })
        } else {
            items.append(item(String(localized: "Lock"), symbol: IconRole.actionLock.appleName, id: "lock") { locks.lock(scope) })
        }
        return items
    }

    private static func item(
        _ title: String, subtitle: String? = nil, symbol: String, id: String, run: @escaping @MainActor () -> Void
    ) -> PaneMenuItem {
        PaneMenuItem(title: title, subtitle: subtitle, symbol: symbol, actionName: title, identifier: "project.\(id)", run: run)
    }
}
