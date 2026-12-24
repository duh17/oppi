import Foundation
import Testing
@testable import Oppi

/// The file-protection upgrade rewrites the protection class of every file it
/// walks, so the walk must cover Oppi's folders and nothing a symlink or
/// another owner's file leads to.
@Suite("Local data protection scope")
struct LocalDataProtectionScopeTests {
    private let fileManager = FileManager.default

    /// The app's container and app group, with a symlink out of the container.
    private func makeContainer() throws -> (home: URL, layout: LocalDataProtection.StorageLayout) {
        let home = fileManager.temporaryDirectory
            .appending(path: "data-protection-scope-\(UUID().uuidString)", directoryHint: .isDirectory)
        let library = home.appending(path: "Library", directoryHint: .isDirectory)
        let support = library.appending(path: "Application Support", directoryHint: .isDirectory)
        let caches = library.appending(path: "Caches", directoryHint: .isDirectory)
        let temporary = home.appending(path: "tmp", directoryHint: .isDirectory)
        let group = home.appending(path: "Group/group.oppi", directoryHint: .isDirectory)
        let outside = home.appending(path: "Outside", directoryHint: .isDirectory)

        let files = [
            support.appending(path: "cache/timeline.json"),
            caches.appending(path: "FileBrowser/tree.json"),
            temporary.appending(path: "scratch.tmp"),
            group.appending(path: "Inbox/shared.png"),
            group.appending(path: "Library/Preferences/group.oppi.plist"),
            outside.appending(path: "state.sqlite"),
        ]
        for file in files {
            try fileManager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: file)
        }
        try fileManager.createSymbolicLink(at: support.appending(path: "escape"), withDestinationURL: outside)

        return (home, LocalDataProtection.StorageLayout(
            applicationSupport: support, caches: caches, temporary: temporary, appGroup: group
        ))
    }

    @Test func theWalkCoversEveryFolderAndNeitherSymlinksNorSharedPreferences() throws {
        let (home, layout) = try makeContainer()
        defer { try? fileManager.removeItem(at: home) }

        var walked: Set<String> = []
        let failures = LocalDataProtection.walk(
            LocalDataProtection.storageRoots(layout),
            excluding: LocalDataProtection.excludedPaths(appGroup: layout.appGroup),
            fileManager: fileManager
        ) { walked.insert(URL(filePath: $0).lastPathComponent) }

        #expect(failures == 0)
        #expect(walked.isSuperset(of: ["timeline.json", "tree.json", "scratch.tmp", "shared.png", "escape"]))
        #expect(!walked.contains("state.sqlite"))
        #expect(!walked.contains("group.oppi.plist"))
    }
}
