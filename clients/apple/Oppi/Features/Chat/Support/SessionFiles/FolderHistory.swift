/// The folders the Files tab was in, for the chat's Back and the page's Forward. Unlike the folder's parent, the
/// place before a tap on the path's first piece is where that tap was made.
struct FolderHistory: Equatable {
    /// The folder on screen, "" for the root.
    private(set) var current = ""
    private(set) var back: [String] = []
    private(set) var forward: [String] = []

    /// The browser shows `path` now. The folder just left by Back keeps the way ahead of it.
    mutating func visit(_ path: String) {
        guard path != current else { return }
        if path == forward.last { return goForward() }
        back.append(current)
        forward = []
        current = path
    }

    mutating func goBack() {
        guard let path = back.popLast() else { return }
        forward.append(current)
        current = path
    }

    mutating func goForward() {
        guard let path = forward.popLast() else { return }
        back.append(current)
        current = path
    }
}
