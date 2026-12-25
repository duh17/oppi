import Foundation

/// The lock of a project of a server's tree, in the menu of its page and of its sidebar row: the one Project
/// Settings and a chat's menu set (`ScopedLockService`). Locking never asks and covers at once; opening it
/// for now and taking it off both ask for device authentication.
@MainActor
enum ProjectLock {
    static func items(_ place: ServerPlaceNavTarget, locks: ScopedLockService = .shared) -> [PaneMenuItem] {
        let target = place.lockTarget
        let scope = target.scope
        var items: [PaneMenuItem] = []
        if locks.isLocked(target) {
            // The cover's button, whichever lock holds the project.
            items.append(item(String(localized: "Unlock for Now"), symbol: locks.authenticationMethod.systemImage, id: "unlock") {
                Task { _ = await locks.authorize(target) }
            })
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

    private static func item(_ title: String, symbol: String, id: String, run: @escaping @MainActor () -> Void) -> PaneMenuItem {
        PaneMenuItem(title: title, symbol: symbol, actionName: title, identifier: "project.\(id)", run: run)
    }
}
