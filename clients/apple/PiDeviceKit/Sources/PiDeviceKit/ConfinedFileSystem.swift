import Darwin
import Foundation

/// File operations for the agent, confined to one workspace folder. Every path is resolved lexically against the
/// working directory, then through the real file system (symbolic links included); a path that lands outside the
/// workspace either way fails with `permission_denied`.
struct ConfinedFileSystem {
    struct Failure: Error {
        let code: String
        let message: String
    }

    struct Resolved {
        /// The absolute path as written, with `.` and `..` applied.
        let lexical: String
        /// The same path with every existing symbolic link resolved.
        let real: String
    }

    /// The workspace's canonical path, symbolic links resolved.
    let root: String

    init(workspace: URL) throws {
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        guard let real = Self.realpath(workspace.path) else {
            throw Failure(code: "not_found", message: "workspace \(workspace.path) cannot be resolved")
        }
        root = real
    }

    // MARK: Paths

    func resolve(_ path: String, cwd: String) throws -> Resolved {
        if path.contains("\0") { throw Failure(code: "invalid", message: "path contains a NUL byte") }
        let joined = path.hasPrefix("/") ? path : "\(cwd)/\(path)"
        var components: [Substring] = []
        for component in joined.split(separator: "/", omittingEmptySubsequences: true) {
            if component == "." { continue }
            if component == ".." {
                if components.popLast() == nil { throw escape(path) }
                continue
            }
            components.append(component)
        }
        let lexical = "/" + components.joined(separator: "/")
        guard inside(lexical) else { throw escape(path) }
        let real = try realPath(lexical, components: components, original: path)
        guard inside(real) else { throw escape(path) }
        return Resolved(lexical: lexical, real: real)
    }

    private func inside(_ path: String) -> Bool {
        path == root || path.hasPrefix(root + "/")
    }

    private func escape(_ path: String) -> Failure {
        Failure(code: "permission_denied", message: "\(path) is outside the workspace")
    }

    /// Resolves symbolic links through the deepest existing ancestor; the missing rest cannot hold links.
    private func realPath(_ lexical: String, components: [Substring], original: String) throws -> String {
        var info = stat()
        if lstat(lexical, &info) == 0 {
            guard let real = Self.realpath(lexical) else {
                // A dangling symbolic link: refuse rather than follow it somewhere unknown.
                throw Failure(code: "permission_denied", message: "\(original) is a link that cannot be resolved")
            }
            return real
        }
        var existing = components.count - 1
        while existing > 0 {
            let ancestor = "/" + components[..<existing].joined(separator: "/")
            if lstat(ancestor, &info) == 0 {
                guard let real = Self.realpath(ancestor) else {
                    throw Failure(code: "permission_denied", message: "\(original) passes a link that cannot be resolved")
                }
                return real + "/" + components[existing...].joined(separator: "/")
            }
            existing -= 1
        }
        return lexical
    }

    static func realpath(_ path: String) -> String? {
        guard let resolved = Darwin.realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    // MARK: Operations

    func read(_ path: String, cwd: String) throws -> Data {
        let target = try resolve(path, cwd: cwd).real
        try requireKind(target, original: path, directoryIsError: true)
        do {
            return try Data(contentsOf: URL(fileURLWithPath: target), options: .mappedIfSafe)
        } catch {
            throw Self.failure(error, path: path)
        }
    }

    func write(_ path: String, cwd: String, bytes: UnsafeRawBufferPointer, append: Bool) throws {
        let target = try resolve(path, cwd: cwd).real
        let parent = (target as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let flags = O_WRONLY | O_CREAT | (append ? O_APPEND : O_TRUNC) | O_CLOEXEC
        let fd = Darwin.open(target, flags, 0o644)
        guard fd >= 0 else { throw Self.posix(path) }
        defer { close(fd) }
        var offset = 0
        while offset < bytes.count {
            let written = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
            if written < 0 {
                if errno == EINTR { continue }
                throw Self.posix(path)
            }
            offset += written
        }
    }

    func truncate(_ path: String, cwd: String, size: Int) throws {
        let target = try resolve(path, cwd: cwd).real
        guard Darwin.truncate(target, off_t(size)) == 0 else { throw Self.posix(path) }
    }

    func flush(_ path: String, cwd: String) throws {
        let target = try resolve(path, cwd: cwd).real
        let fd = Darwin.open(target, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw Self.posix(path) }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw Self.posix(path) }
    }

    func rename(_ source: String, to destination: String, cwd: String) throws {
        // The source's own name moves, not what a link at it points to.
        let from = try resolve(source, cwd: cwd)
        let to = try resolve(destination, cwd: cwd)
        guard Darwin.rename(from.lexical, to.real) == 0 else { throw Self.posix(source) }
    }

    func info(_ path: String, cwd: String) throws -> FileInfo {
        let resolved = try resolve(path, cwd: cwd)
        return try Self.info(at: resolved.lexical, original: path)
    }

    func list(_ path: String, cwd: String) throws -> [FileInfo] {
        let target = try resolve(path, cwd: cwd).real
        try requireKind(target, original: path, directoryIsError: false)
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: target)
        } catch {
            throw Self.failure(error, path: path)
        }
        return names.compactMap { try? Self.info(at: target + "/" + $0, original: $0) }
    }

    func exists(_ path: String, cwd: String) throws -> Bool {
        let resolved = try resolve(path, cwd: cwd)
        var info = stat()
        return lstat(resolved.lexical, &info) == 0
    }

    func makeDirectory(_ path: String, cwd: String, recursive: Bool) throws {
        let target = try resolve(path, cwd: cwd).real
        do {
            try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: recursive)
        } catch {
            throw Self.failure(error, path: path)
        }
    }

    func remove(_ path: String, cwd: String, recursive: Bool, force: Bool) throws {
        let resolved = try resolve(path, cwd: cwd)
        if resolved.lexical == root { throw Failure(code: "permission_denied", message: "the workspace itself cannot be removed") }
        var info = stat()
        guard lstat(resolved.lexical, &info) == 0 else {
            if force { return }
            throw Failure(code: "not_found", message: "\(path) does not exist")
        }
        if (info.st_mode & S_IFMT) == S_IFDIR, !recursive {
            guard rmdir(resolved.lexical) == 0 else { throw Self.posix(path) }
            return
        }
        do {
            try FileManager.default.removeItem(atPath: resolved.lexical)
        } catch {
            throw Self.failure(error, path: path)
        }
    }

    /// A new temporary file or folder under the workspace's `.tmp`.
    func temporary(prefix: String, suffix: String, directory: Bool) throws -> String {
        let safePrefix = prefix.replacingOccurrences(of: "/", with: "-")
        let safeSuffix = suffix.replacingOccurrences(of: "/", with: "-")
        let folder = root + "/.tmp"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let path = folder + "/" + safePrefix + UUID().uuidString.lowercased() + safeSuffix
        if directory {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
        } else {
            let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw Self.posix(path) }
            close(fd)
        }
        return path
    }

    /// Opens a regular file for positional reads; `noFollow` refuses a link as the last component.
    func open(_ path: String, cwd: String, noFollow: Bool) throws -> Int32 {
        let resolved = try resolve(path, cwd: cwd)
        var info = stat()
        if noFollow, lstat(resolved.lexical, &info) == 0, (info.st_mode & S_IFMT) == S_IFLNK {
            throw Failure(code: "invalid", message: "\(path) is a symbolic link")
        }
        try requireKind(resolved.real, original: path, directoryIsError: true)
        let fd = Darwin.open(resolved.real, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw Self.posix(path) }
        return fd
    }

    // MARK: Helpers

    struct FileInfo {
        let name: String
        let path: String
        let kind: String
        let size: Int
        let mtimeMs: Double
    }

    static func info(at path: String, original: String) throws -> FileInfo {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw posix(original) }
        return fileInfo(info, path: path)
    }

    static func fileInfo(_ info: stat, path: String) -> FileInfo {
        let kind: String
        switch info.st_mode & S_IFMT {
        case S_IFDIR: kind = "directory"
        case S_IFLNK: kind = "symlink"
        default: kind = "file"
        }
        let mtime = Double(info.st_mtimespec.tv_sec) * 1000 + Double(info.st_mtimespec.tv_nsec) / 1_000_000
        return FileInfo(name: (path as NSString).lastPathComponent, path: path, kind: kind, size: Int(info.st_size), mtimeMs: mtime)
    }

    private func requireKind(_ path: String, original: String, directoryIsError: Bool) throws {
        var info = stat()
        guard stat(path, &info) == 0 else { throw Self.posix(original) }
        let isDirectory = (info.st_mode & S_IFMT) == S_IFDIR
        if directoryIsError, isDirectory { throw Failure(code: "is_directory", message: "\(original) is a directory") }
        if !directoryIsError, !isDirectory { throw Failure(code: "not_directory", message: "\(original) is not a directory") }
        if directoryIsError, (info.st_mode & S_IFMT) != S_IFREG {
            throw Failure(code: "invalid", message: "\(original) is not a regular file")
        }
    }

    static func posix(_ path: String, _ code: Int32 = errno) -> Failure {
        let name: String
        switch code {
        case ENOENT: name = "not_found"
        case EACCES, EPERM: name = "permission_denied"
        case ENOTDIR: name = "not_directory"
        case EISDIR: name = "is_directory"
        case EINVAL, ELOOP, ENAMETOOLONG: name = "invalid"
        default: name = "unknown"
        }
        return Failure(code: name, message: "\(path): \(String(cString: strerror(code)))")
    }

    static func failure(_ error: Error, path: String) -> Failure {
        let nsError = error as NSError
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == NSPOSIXErrorDomain {
            return posix(path, Int32(underlying.code))
        }
        switch nsError.code {
        case NSFileNoSuchFileError, NSFileReadNoSuchFileError: return Failure(code: "not_found", message: "\(path) does not exist")
        case NSFileReadNoPermissionError, NSFileWriteNoPermissionError: return Failure(code: "permission_denied", message: "\(path): permission denied")
        default: return Failure(code: "unknown", message: "\(path): \(nsError.localizedDescription)")
        }
    }
}
