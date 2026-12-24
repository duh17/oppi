import Foundation

/// The app's own folders in Application Support and Caches: the container's.
enum AppLibrary {
    static func applicationSupport(fileManager: FileManager = .default) -> URL {
        fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }

    static func caches(fileManager: FileManager = .default) -> URL {
        fileManager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    }
}
