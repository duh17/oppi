import Foundation
import Observation
import OSLog

private let composerDraftLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "dev.chenda.Oppi",
    category: "ComposerDraft"
)

private struct ComposerDraftDocument: Codable, Sendable {
    static let currentVersion = 1

    let version: Int
    let records: [ComposerDraftRecord]
}

private struct ComposerDraftClearTombstone: Codable, Equatable, Sendable {
    let key: ComposerDraftKey
    let clearedRevision: UInt64
    let clearedAt: Date
}

private struct ComposerDraftFallbackDocument: Codable, Sendable {
    static let currentVersion = 1

    var version = currentVersion
    var activeRecord: ComposerDraftRecord?
    var additionalActiveRecords: [ComposerDraftRecord]?
    var clearTombstones: [ComposerDraftClearTombstone]

    static let empty = Self(
        activeRecord: nil,
        additionalActiveRecords: nil,
        clearTombstones: []
    )

    var activeRecords: [ComposerDraftRecord] {
        get {
            guard let activeRecord else { return additionalActiveRecords ?? [] }
            return [activeRecord] + (additionalActiveRecords ?? [])
        }
        set {
            activeRecord = newValue.first
            let remaining = Array(newValue.dropFirst())
            additionalActiveRecords = remaining.isEmpty ? nil : remaining
        }
    }

    var isEmpty: Bool {
        activeRecords.isEmpty && clearTombstones.isEmpty
    }

    /// Folds in a document read from disk after this one gained its own entries:
    /// the newer record per key wins, the later clear wins, and a record a clear
    /// covers is dropped.
    mutating func merge(_ other: Self) {
        var tombstones = clearTombstones
        for tombstone in other.clearTombstones {
            if let index = tombstones.firstIndex(where: { $0.key == tombstone.key }) {
                if tombstones[index].clearedRevision < tombstone.clearedRevision {
                    tombstones[index] = tombstone
                }
            } else {
                tombstones.append(tombstone)
            }
        }
        var records = activeRecords
        for record in other.activeRecords {
            if let index = records.firstIndex(where: { $0.key == record.key }) {
                if composerDraftRecordIsNewer(record, than: records[index]) {
                    records[index] = record
                }
            } else {
                records.append(record)
            }
        }
        clearTombstones = tombstones
        activeRecords = records.filter { record in
            !tombstones.contains { $0.key == record.key && record.revision <= $0.clearedRevision }
        }
    }
}

private enum ComposerDraftPersistenceError: LocalizedError {
    case unsupportedVersion(Int)
    case invalidAttachmentSidecarPath
    case missingAttachmentData

    var errorDescription: String? {
        switch self {
        case .unsupportedVersion(let version):
            return "Unsupported composer draft schema version: \(version)"
        case .invalidAttachmentSidecarPath:
            return "Invalid composer draft attachment sidecar path."
        case .missingAttachmentData:
            return "Missing composer draft attachment sidecar data."
        }
    }
}

private let composerDraftSidecarDirectoryName = "draft-attachments"
private let composerDraftSidecarIOQueue = DispatchQueue(
    label: "dev.chenda.Oppi.composer-draft-sidecars",
    qos: .utility
)

/// Every chosen file except a photo stays a file: copied once at import, uploaded by
/// streaming it, never read into memory (a recording or archive can be gigabytes).
private func composerDraftAttachmentKeepsFileSidecar(_ attachment: ComposerDraftAttachment) -> Bool {
    attachment.source == .localFile && !attachment.mimeType.lowercased().hasPrefix("image/")
}

private func composerDraftSidecarDirectoryURL(for fileURL: URL) -> URL {
    fileURL.deletingLastPathComponent()
        .appending(path: composerDraftSidecarDirectoryName, directoryHint: .isDirectory)
}

private func composerDraftSidecarURL(fileURL: URL, relativePath: String) -> URL? {
    guard relativePath.hasPrefix("\(composerDraftSidecarDirectoryName)/"),
          !relativePath.contains("..") else {
        return nil
    }
    return fileURL.deletingLastPathComponent()
        .appending(path: relativePath, directoryHint: .notDirectory)
}

private func configureComposerDraftStorageURL(_ url: URL) throws {
    var mutableURL = url
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try mutableURL.setResourceValues(values)

    // Class B: closed drafts cannot be opened while locked; open files remain accessible.
    #if os(iOS)
    try FileManager.default.setAttributes(
        [FileAttributeKey.protectionKey: FileProtectionType.completeUnlessOpen],
        ofItemAtPath: url.path
    )
    #endif
}

/// Configure a temporary file before replacing the destination so a metadata
/// failure cannot destroy the last valid protected document.
private func writeProtectedComposerDraftData(_ data: Data, to destinationURL: URL) throws {
    let fileManager = FileManager.default
    let directoryURL = destinationURL.deletingLastPathComponent()
    try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
    try configureComposerDraftStorageURL(directoryURL)

    let temporaryURL = directoryURL.appending(
        path: ".\(destinationURL.lastPathComponent).\(UUID().uuidString).tmp",
        directoryHint: .notDirectory
    )
    defer { try? fileManager.removeItem(at: temporaryURL) }

    try data.write(to: temporaryURL, options: .atomic)
    try configureComposerDraftStorageURL(temporaryURL)

    if fileManager.fileExists(atPath: destinationURL.path) {
        _ = try fileManager.replaceItemAt(
            destinationURL,
            withItemAt: temporaryURL,
            backupItemName: nil,
            options: []
        )
    } else {
        try fileManager.moveItem(at: temporaryURL, to: destinationURL)
    }
}

private func copyProtectedComposerDraftFile(from sourceURL: URL, to destinationURL: URL) throws {
    let fileManager = FileManager.default
    let directoryURL = destinationURL.deletingLastPathComponent()
    try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
    try configureComposerDraftStorageURL(directoryURL)

    let temporaryURL = directoryURL.appending(
        path: ".\(destinationURL.lastPathComponent).\(UUID().uuidString).tmp",
        directoryHint: .notDirectory
    )
    defer { try? fileManager.removeItem(at: temporaryURL) }

    if fileManager.fileExists(atPath: temporaryURL.path) {
        try fileManager.removeItem(at: temporaryURL)
    }
    try fileManager.copyItem(at: sourceURL, to: temporaryURL)
    try configureComposerDraftStorageURL(temporaryURL)

    if fileManager.fileExists(atPath: destinationURL.path) {
        _ = try fileManager.replaceItemAt(
            destinationURL,
            withItemAt: temporaryURL,
            backupItemName: nil,
            options: []
        )
    } else {
        try fileManager.moveItem(at: temporaryURL, to: destinationURL)
    }
}

private func composerDraftAttachmentRelativePath(for url: URL, persistenceFileURL: URL) -> String? {
    let directory = composerDraftSidecarDirectoryURL(for: persistenceFileURL).standardizedFileURL
    let candidate = url.standardizedFileURL
    let directoryPath = directory.path
    let candidatePath = candidate.path
    let prefix = directoryPath.hasSuffix("/") ? directoryPath : directoryPath + "/"
    guard candidatePath.hasPrefix(prefix) else { return nil }
    let name = candidate.lastPathComponent
    guard !name.isEmpty, !name.contains(".."), name != ".", name != ".." else {
        return nil
    }
    return "\(composerDraftSidecarDirectoryName)/\(name)"
}

private func composerDraftAttachmentFileIsImported(
    _ url: URL,
    persistenceFileURL: URL
) -> Bool {
    composerDraftAttachmentRelativePath(for: url, persistenceFileURL: persistenceFileURL) != nil
}

private func writeAttachmentSidecars(
    oldPayload: ComposerDraftPayload?,
    newPayload: ComposerDraftPayload,
    blobs: [String: Data],
    files: [String: URL] = [:],
    fileURL: URL
) throws {
    let oldPaths = Set(oldPayload?.attachments.compactMap(\.relativePath) ?? [])
    let newPaths = Set(newPayload.attachments.compactMap(\.relativePath))
    let fileManager = FileManager.default

    for attachment in newPayload.attachments where attachment.source == .image || attachment.source == .localFile {
        guard let relativePath = attachment.relativePath,
              let url = composerDraftSidecarURL(fileURL: fileURL, relativePath: relativePath) else {
            throw ComposerDraftPersistenceError.invalidAttachmentSidecarPath
        }
        if oldPayload?.attachments.first(where: { $0.id == attachment.id })?.relativePath == relativePath,
           fileManager.fileExists(atPath: url.path) {
            continue
        }
        if let sourceURL = files[attachment.id] {
            if sourceURL.standardizedFileURL == url.standardizedFileURL {
                continue
            }
            if composerDraftAttachmentKeepsFileSidecar(attachment) {
                // Video bytes are copied at import time into the final Class B
                // URL. Never copy them on the JSON sidecar queue.
                throw ComposerDraftPersistenceError.missingAttachmentData
            }
            try copyProtectedComposerDraftFile(from: sourceURL, to: url)
            continue
        }
        if let data = blobs[attachment.id] {
            try writeProtectedComposerDraftData(data, to: url)
            continue
        }
        if fileManager.fileExists(atPath: url.path) {
            continue
        }
        throw ComposerDraftPersistenceError.missingAttachmentData
    }

    for relativePath in oldPaths.subtracting(newPaths) {
        if let url = composerDraftSidecarURL(fileURL: fileURL, relativePath: relativePath) {
            try? fileManager.removeItem(at: url)
        }
    }

    let sidecarDirectory = composerDraftSidecarDirectoryURL(for: fileURL)
    if newPayload.attachments.contains(where: { $0.relativePath != nil && ($0.source == .image || $0.source == .localFile) }) {
        try fileManager.createDirectory(at: sidecarDirectory, withIntermediateDirectories: true)
        try configureComposerDraftStorageURL(sidecarDirectory)
    }
}

private func deleteAttachmentSidecars(for payload: ComposerDraftPayload, fileURL: URL) {
    let fileManager = FileManager.default
    for relativePath in payload.attachments.compactMap(\.relativePath) {
        if let url = composerDraftSidecarURL(fileURL: fileURL, relativePath: relativePath) {
            try? fileManager.removeItem(at: url)
        }
    }
    let directory = composerDraftSidecarDirectoryURL(for: fileURL)
    guard fileManager.fileExists(atPath: directory.path) else { return }
    let hasFiles = (try? fileManager.contentsOfDirectory(atPath: directory.path).isEmpty == false) ?? false
    if !hasFiles {
        try? fileManager.removeItem(at: directory)
    }
}

private func composerDraftRecordIsNewer(
    _ candidate: ComposerDraftRecord,
    than current: ComposerDraftRecord
) -> Bool {
    if candidate.revision != current.revision {
        return candidate.revision > current.revision
    }
    return candidate.updatedAt > current.updatedAt
}

private actor ComposerDraftPersistence {
    private let fileURL: URL
    private let lifecycleFallbackURL: URL

    init(fileURL: URL, lifecycleFallbackURL: URL) {
        self.fileURL = fileURL
        self.lifecycleFallbackURL = lifecycleFallbackURL
    }

    func load() throws -> [ComposerDraftRecord] {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: fileURL.path) else { return [] }

        let data = try Data(contentsOf: fileURL)
        let document = try JSONDecoder().decode(ComposerDraftDocument.self, from: data)
        guard document.version == ComposerDraftDocument.currentVersion else {
            throw ComposerDraftPersistenceError.unsupportedVersion(document.version)
        }
        return document.records
    }

    func loadAttachmentSidecars(
        for records: [ComposerDraftRecord],
        fileURL: URL
    ) -> [ComposerDraftKey: [String: Data]] {
        var result: [ComposerDraftKey: [String: Data]] = [:]
        for record in records {
            var blobs: [String: Data] = [:]
            for attachment in record.payload.attachments where attachment.source == .image || attachment.source == .localFile {
                if composerDraftAttachmentKeepsFileSidecar(attachment) {
                    continue
                }
                guard let relativePath = attachment.relativePath,
                      let url = composerDraftSidecarURL(fileURL: fileURL, relativePath: relativePath),
                      let data = try? Data(contentsOf: url) else {
                    continue
                }
                blobs[attachment.id] = data
            }
            if !blobs.isEmpty {
                result[record.key] = blobs
            }
        }
        return result
    }

    func loadLifecycleFallback() throws -> ComposerDraftFallbackDocument? {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: lifecycleFallbackURL.path) else { return nil }

        let data = try Data(contentsOf: lifecycleFallbackURL)
        let document = try JSONDecoder().decode(ComposerDraftFallbackDocument.self, from: data)
        guard document.version == ComposerDraftFallbackDocument.currentVersion else {
            throw ComposerDraftPersistenceError.unsupportedVersion(document.version)
        }
        return document
    }

    func save(_ records: [ComposerDraftRecord]) throws {
        let fileManager = FileManager.default
        guard !records.isEmpty else {
            if fileManager.fileExists(atPath: fileURL.path) {
                try fileManager.removeItem(at: fileURL)
            }
            return
        }

        let document = ComposerDraftDocument(
            version: ComposerDraftDocument.currentVersion,
            records: records
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(document)
        try writeProtectedComposerDraftData(data, to: fileURL)
    }
}

@MainActor @Observable
final class ComposerDraftStore {
    private(set) var isLoaded = false
    private(set) var lastError: String?

    @ObservationIgnored private var records: [ComposerDraftKey: ComposerDraftRecord] = [:]
    @ObservationIgnored private var latestRevisionByKey: [ComposerDraftKey: UInt64] = [:]
    @ObservationIgnored private let persistence: ComposerDraftPersistence
    nonisolated private let persistenceFileURL: URL
    @ObservationIgnored private let lifecycleFallbackURL: URL
    @ObservationIgnored private let saveDelay: Duration
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var durableFileUnreadable = false
    /// Same guard for the lifecycle backup file: present but unreadable means it
    /// may hold drafts newer than the main file, so it is never overwritten or
    /// removed until it has been read and merged.
    @ObservationIgnored private var fallbackFileUnreadable = false
    @ObservationIgnored private var fallbackDocument = ComposerDraftFallbackDocument.empty
    @ObservationIgnored private var attachmentDataByKey: [ComposerDraftKey: [String: Data]] = [:]

    /// The Siri-to-app handoff has its own protected draft file, so it cannot
    /// race the app's in-memory composer store or put prompt text in preferences.
    static func intentSessionPromptFileURL(fileManager: FileManager = .default) -> URL {
        AppLibrary.applicationSupport(fileManager: fileManager)
            .appending(path: "ComposerDrafts", directoryHint: .isDirectory)
            .appending(path: "intent-session-prompt.json", directoryHint: .notDirectory)
    }

    static func saveIntentSessionPrompt(
        _ text: String,
        requestID: Int,
        for key: ComposerDraftKey,
        at url: URL
    ) throws {
        let record = ComposerDraftRecord(
            key: key,
            payload: ComposerDraftPayload(text: text, repoPointers: [], attachments: []),
            revision: UInt64(requestID),
            updatedAt: Date()
        )
        let data = try JSONEncoder().encode(
            ComposerDraftDocument(version: ComposerDraftDocument.currentVersion, records: [record])
        )
        try writeProtectedComposerDraftData(data, to: url)
    }

    /// Returns `nil` when the file is absent or holds no prompt for this request.
    /// Throws when the file exists but cannot be read (for example while the device
    /// is locked), so callers never mistake an unreadable prompt for no prompt.
    static func intentSessionPrompt(requestID: Int, for key: ComposerDraftKey, at url: URL) throws -> String? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
        guard let document = try? JSONDecoder().decode(ComposerDraftDocument.self, from: data),
              document.version == ComposerDraftDocument.currentVersion,
              let record = document.records.first(where: { $0.key == key && $0.revision == UInt64(requestID) }) else {
            return nil
        }
        return record.payload.text
    }

    static func clearIntentSessionPrompt(at url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    /// The local home's dictation text: one protected plain-text file beside the
    /// composer drafts, kept across launches.
    static func localDictationFileURL(fileManager: FileManager = .default) -> URL {
        AppLibrary.applicationSupport(fileManager: fileManager)
            .appending(path: "ComposerDrafts", directoryHint: .isDirectory)
            .appending(path: "local-dictation.txt", directoryHint: .notDirectory)
    }

    /// Empty when there is no file. Throws when the file exists but cannot be
    /// read (the device is locked), so the caller never saves over it.
    static func localDictation(at url: URL) throws -> String {
        do {
            return String(decoding: try Data(contentsOf: url), as: UTF8.self)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return ""
        }
    }

    /// Empty text removes the file.
    static func saveLocalDictation(_ text: String, at url: URL) throws {
        guard !text.isEmpty else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        try writeProtectedComposerDraftData(Data(text.utf8), to: url)
    }

    private static let quickSessionDraftKey = ComposerDraftKey(
        serverID: "__oppi_local__",
        workspaceID: "__quick_session__",
        sessionID: "__composer__"
    )

    init(
        fileURL: URL? = nil,
        fileManager: FileManager = .default,
        saveDelay: Duration = .milliseconds(250)
    ) {
        let resolvedFileURL = fileURL ?? Self.defaultFileURL(fileManager: fileManager)
        let fallbackURL = resolvedFileURL.deletingLastPathComponent()
            .appending(path: "active-draft-fallback-v2.json", directoryHint: .notDirectory)
        persistence = ComposerDraftPersistence(
            fileURL: resolvedFileURL,
            lifecycleFallbackURL: fallbackURL
        )
        persistenceFileURL = resolvedFileURL
        lifecycleFallbackURL = fallbackURL
        self.saveDelay = saveDelay
    }

    /// Reads the durable drafts file into memory. A file that exists but cannot
    /// be read (data protection while the device is locked) leaves
    /// `durableFileUnreadable` set so no save overwrites drafts that were never
    /// read; the next save reads again. A file that is corrupt or from another
    /// version is not protected: it stays replaceable.
    private func loadDurableRecords() async {
        do {
            let loadedRecords = try await persistence.load()
            for record in loadedRecords {
                mergeLoadedRecord(record)
            }
            mergeLoadedAttachmentSidecars(
                await persistence.loadAttachmentSidecars(
                    for: loadedRecords,
                    fileURL: persistenceFileURL
                )
            )
            durableFileUnreadable = false
        } catch {
            durableFileUnreadable = !(error is DecodingError || error is ComposerDraftPersistenceError)
            lastError = "Failed to load local message drafts."
            composerDraftLogger.error("Draft load failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Reads the lifecycle backup into memory, merging with what the store
    /// already holds (clears made while it was unreadable stay cleared).
    private func loadFallbackRecords() async {
        do {
            if let fallback = try await persistence.loadLifecycleFallback() {
                fallbackDocument.merge(fallback)
                applyLoadedFallback(fallback)
                mergeLoadedAttachmentSidecars(
                    await persistence.loadAttachmentSidecars(
                        for: Array(records.values),
                        fileURL: persistenceFileURL
                    )
                )
            }
            fallbackFileUnreadable = false
        } catch {
            fallbackFileUnreadable = !(error is DecodingError || error is ComposerDraftPersistenceError)
            lastError = "Failed to load the latest message draft fallback."
            composerDraftLogger.error("Draft fallback load failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func load() async {
        guard !isLoaded else { return }

        await loadDurableRecords()

        await loadFallbackRecords()

        isLoaded = true
        if !fallbackDocument.isEmpty {
            scheduleSave()
        }
    }

    func record(for key: ComposerDraftKey) -> ComposerDraftRecord? {
        records[key]
    }

    private func mergeLoadedAttachmentSidecars(_ loaded: [ComposerDraftKey: [String: Data]]) {
        for (key, blobs) in loaded {
            attachmentDataByKey[key] = blobs
        }
    }

    var quickSessionDraftText: String {
        quickSessionDraftPayload.text
    }

    var quickSessionDraftPayload: ComposerDraftPayload {
        guard let key = Self.quickSessionDraftKey else { return .empty }
        return records[key]?.payload ?? .empty
    }

    func quickSessionDraftAttachmentData() -> [String: Data] {
        guard let key = Self.quickSessionDraftKey else { return [:] }
        return attachmentDataByKey[key] ?? [:]
    }

    @discardableResult
    func setQuickSessionDraftText(_ text: String) -> ComposerDraftRecord? {
        guard let key = Self.quickSessionDraftKey else { return nil }
        var payload = quickSessionDraftPayload
        payload.text = text
        return setDraft(
            payload,
            attachmentData: quickSessionDraftAttachmentData(),
            for: key
        )
    }

    @discardableResult
    func setQuickSessionDraft(
        _ payload: ComposerDraftPayload,
        attachmentData: [String: Data] = [:],
        attachmentFiles: [String: URL] = [:]
    ) -> ComposerDraftRecord? {
        guard let key = Self.quickSessionDraftKey else { return nil }
        return setDraft(
            payload,
            attachmentData: attachmentData,
            attachmentFiles: attachmentFiles,
            for: key
        )
    }

    func saveQuickSessionLifecycleFallback() {
        guard let key = Self.quickSessionDraftKey else { return }
        saveLifecycleFallback(records[key])
    }

    /// Clears the Quick Session draft after a send when it still holds the sent
    /// message. Matching content, not the save revision: the composer can save the
    /// same text again between Send and the clear, and that copy must go too.
    /// Different text is newer typing and stays.
    @discardableResult
    func clearQuickSessionDraft(ifPayload payload: ComposerDraftPayload) -> Bool {
        guard let key = Self.quickSessionDraftKey,
              let current = records[key],
              current.payload == payload else { return false }
        return clearDraft(for: key, ifRevision: current.revision)
    }

    @discardableResult
    func setDraft(
        _ payload: ComposerDraftPayload,
        attachmentData: [String: Data] = [:],
        attachmentFiles: [String: URL] = [:],
        for key: ComposerDraftKey
    ) -> ComposerDraftRecord? {
        guard !payload.isEmpty else {
            clearDraft(for: key)
            return nil
        }

        let oldPayload = records[key]?.payload
        var normalizedPayload = payload
        for index in normalizedPayload.attachments.indices {
            guard normalizedPayload.attachments[index].source == .image
                    || normalizedPayload.attachments[index].source == .localFile else {
                continue
            }
            let attachmentID = normalizedPayload.attachments[index].id
            if let fileURL = attachmentFiles[attachmentID],
               let relativePath = composerDraftAttachmentRelativePath(
                for: fileURL,
                persistenceFileURL: persistenceFileURL
               ) {
                normalizedPayload.attachments[index].relativePath = relativePath
                continue
            }
            if normalizedPayload.attachments[index].relativePath == nil {
                normalizedPayload.attachments[index].relativePath = oldPayload?.attachments.first {
                    $0.id == attachmentID
                }?.relativePath ?? "\(composerDraftSidecarDirectoryName)/\(UUID().uuidString).blob"
            }
        }

        var blobs = attachmentDataByKey[key] ?? [:]
        for attachment in normalizedPayload.attachments {
            if let data = attachmentData[attachment.id] {
                blobs[attachment.id] = data
            }
        }
        for fileID in attachmentFiles.keys {
            blobs.removeValue(forKey: fileID)
        }
        let retainedIDs = Set(normalizedPayload.attachments.map(\.id))
        blobs = blobs.filter { retainedIDs.contains($0.key) }

        let revision = (latestRevisionByKey[key] ?? records[key]?.revision ?? 0) &+ 1
        let record = ComposerDraftRecord(
            key: key,
            payload: normalizedPayload,
            revision: revision,
            updatedAt: Date()
        )
        let persistenceFileURL = persistenceFileURL
        for attachment in normalizedPayload.attachments where composerDraftAttachmentKeepsFileSidecar(attachment) {
            // A small file held as data (from a Shortcut) is written below and
            // reads back as a file.
            if blobs[attachment.id] != nil, attachmentFiles[attachment.id] == nil { continue }
            guard let relativePath = attachment.relativePath,
                  let destination = composerDraftSidecarURL(
                    fileURL: persistenceFileURL,
                    relativePath: relativePath
                  ),
                  FileManager.default.fileExists(atPath: destination.path)
            else {
                lastError = "Failed to save local message draft attachments."
                return nil
            }
            if let sourceURL = attachmentFiles[attachment.id],
               sourceURL.standardizedFileURL != destination.standardizedFileURL {
                lastError = "Failed to save local message draft attachments."
                return nil
            }
        }

        do {
            try composerDraftSidecarIOQueue.sync {
                try writeAttachmentSidecars(
                    oldPayload: oldPayload,
                    newPayload: normalizedPayload,
                    blobs: blobs,
                    files: attachmentFiles,
                    fileURL: persistenceFileURL
                )
            }
        } catch {
            lastError = "Failed to save local message draft attachments."
            composerDraftLogger.error("Draft attachment write failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }

        latestRevisionByKey[key] = revision
        records[key] = record
        attachmentDataByKey[key] = blobs
        scheduleSave()
        return record
    }

    /// Keeps a message that was not sent as the draft of the session it was for.
    func keepUnsentMessage(_ text: String, serverID: String, workspaceID: String, sessionID: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty,
              let key = ComposerDraftKey(serverID: serverID, workspaceID: workspaceID, sessionID: sessionID) else { return }
        setDraft(ComposerDraftPayload(text: text, repoPointers: [], attachments: []), for: key)
    }

    func attachmentData(for key: ComposerDraftKey, attachmentID: String) -> Data? {
        attachmentDataByKey[key]?[attachmentID]
    }

    func attachmentFileURL(for key: ComposerDraftKey, attachmentID: String) -> URL? {
        guard let attachment = records[key]?.payload.attachments.first(where: { $0.id == attachmentID }) else {
            return nil
        }
        if let relativePath = attachment.relativePath,
           let url = composerDraftSidecarURL(fileURL: persistenceFileURL, relativePath: relativePath),
           FileManager.default.fileExists(atPath: url.path) {
            if composerDraftAttachmentKeepsFileSidecar(attachment) {
                return url
            }
            if attachmentDataByKey[key]?[attachmentID] == nil, attachment.source == .localFile {
                return url
            }
            return nil
        }
        return nil
    }

    /// Final Class B URL for a new file-backed draft attachment.
    func makeImportedAttachmentFileURL() -> URL {
        composerDraftSidecarDirectoryURL(for: persistenceFileURL)
            .appending(path: "\(UUID().uuidString).blob", directoryHint: .notDirectory)
    }

    /// Copy `sourceURL` into this store's Class B sidecar directory. Callers must
    /// run this off-main and finish before a Photos provider callback returns.
    /// Video copies never enter the JSON sidecar queue.
    func importAttachmentFile(from sourceURL: URL) throws -> URL {
        let destination = makeImportedAttachmentFileURL()
        let copy = {
            try Self.copyImportedAttachmentFile(from: sourceURL, to: destination)
        }
        if Thread.isMainThread {
            try DispatchQueue.global(qos: .userInitiated).sync(execute: copy)
        } else {
            try copy()
        }
        return destination
    }

    nonisolated static func copyImportedAttachmentFile(from sourceURL: URL, to destinationURL: URL) throws {
        try copyProtectedComposerDraftFile(from: sourceURL, to: destinationURL)
    }

    nonisolated func isImportedAttachmentFile(_ url: URL) -> Bool {
        composerDraftAttachmentFileIsImported(url, persistenceFileURL: persistenceFileURL)
    }

    nonisolated func deleteImportedAttachmentFile(_ url: URL) {
        guard composerDraftAttachmentFileIsImported(url, persistenceFileURL: persistenceFileURL) else {
            return
        }
        try? FileManager.default.removeItem(at: url)
    }

    func quickSessionDraftAttachmentFileURL(attachmentID: String) -> URL? {
        guard let key = Self.quickSessionDraftKey else { return nil }
        return attachmentFileURL(for: key, attachmentID: attachmentID)
    }

    @discardableResult
    func clearDraft(for key: ComposerDraftKey, ifRevision revision: UInt64? = nil) -> Bool {
        guard let current = records[key] else { return false }
        if let revision, current.revision != revision {
            return false
        }

        records.removeValue(forKey: key)
        attachmentDataByKey.removeValue(forKey: key)
        composerDraftSidecarIOQueue.sync {
            deleteAttachmentSidecars(for: current.payload, fileURL: persistenceFileURL)
        }
        latestRevisionByKey[key] = max(latestRevisionByKey[key] ?? 0, current.revision)
        recordClearTombstone(for: current)
        scheduleSave()
        return true
    }

    /// Clears what was written in a workspace deleted on this device, but for the sessions that left it
    /// (`moved`); returns the sessions it was for.
    func clearDrafts(serverID: String, workspaceID: String, except moved: Set<String> = []) -> Set<String> {
        let keys = records.keys.filter {
            $0.serverID == serverID && $0.workspaceID == workspaceID && !moved.contains($0.sessionID)
        }
        for key in keys { clearDraft(for: key) }
        return Set(keys.map(\.sessionID))
    }

    @discardableResult
    func clearDraft(serverID: String, workspaceID: String, sessionID: String) -> Bool {
        guard let key = ComposerDraftKey(
            serverID: serverID,
            workspaceID: workspaceID,
            sessionID: sessionID
        ) else { return false }
        return clearDraft(for: key)
    }

    /// Synchronously snapshots the active draft before iOS can suspend the process.
    /// The fallback is a separate protected, backup-excluded file so it cannot race
    /// the debounced main document write. Pending clear tombstones are preserved.
    /// True when the record, attachments included, is on disk.
    @discardableResult
    func saveLifecycleFallback(_ record: ComposerDraftRecord?) -> Bool {
        guard let record, !record.payload.isEmpty else { return false }
        var savedAttachments = true
        do {
            try composerDraftSidecarIOQueue.sync {
                try writeAttachmentSidecars(
                    oldPayload: nil,
                    newPayload: record.payload,
                    blobs: attachmentDataByKey[record.key] ?? [:],
                    fileURL: persistenceFileURL
                )
            }
        } catch {
            savedAttachments = false
            lastError = "Failed to save the latest message draft attachments before suspension."
            composerDraftLogger.error("Draft lifecycle attachment write failed: \(error.localizedDescription, privacy: .public)")
        }
        latestRevisionByKey[record.key] = max(latestRevisionByKey[record.key] ?? 0, record.revision)
        var activeRecords = fallbackDocument.activeRecords
        activeRecords.removeAll { $0.key == record.key }
        activeRecords.append(record)
        fallbackDocument.activeRecords = activeRecords
        fallbackDocument.clearTombstones.removeAll {
            $0.key == record.key && $0.clearedRevision < record.revision
        }
        guard !fallbackFileUnreadable else {
            // The snapshot stays in memory until the backup can be read and
            // merged; say so, because this is the before-suspension save.
            lastError = "Failed to save the latest message draft before suspension."
            composerDraftLogger.error("Draft lifecycle snapshot not written: the backup file is unreadable")
            return false
        }
        return persistFallbackDocumentReportingErrors(
            failureMessage: "Failed to save the latest message draft before suspension."
        ) && savedAttachments
    }

    func recoverDraft(_ record: ComposerDraftRecord?) {
        guard let record, !record.payload.isEmpty else { return }
        mergeLoadedRecord(record)
        scheduleSave()
    }

    func flush() async {
        saveTask?.cancel()
        saveTask = nil
        await withCheckedContinuation { continuation in
            composerDraftSidecarIOQueue.async {
                continuation.resume()
            }
        }
        await persistCurrentRecords()
    }

    private func mergeLoadedRecord(_ record: ComposerDraftRecord) {
        guard !record.payload.isEmpty else { return }
        latestRevisionByKey[record.key] = max(latestRevisionByKey[record.key] ?? 0, record.revision)
        // A draft the user cleared must not come back from a file read again
        // before the clear reached it.
        if fallbackDocument.clearTombstones.contains(where: {
            $0.key == record.key && record.revision <= $0.clearedRevision
        }) {
            return
        }
        if let current = records[record.key],
           !composerDraftRecordIsNewer(record, than: current) {
            return
        }
        records[record.key] = record
    }

    private func applyLoadedFallback(_ fallback: ComposerDraftFallbackDocument) {
        for activeRecord in fallback.activeRecords {
            mergeLoadedRecord(activeRecord)
        }
        for tombstone in fallback.clearTombstones {
            latestRevisionByKey[tombstone.key] = max(
                latestRevisionByKey[tombstone.key] ?? 0,
                tombstone.clearedRevision
            )
            if let current = records[tombstone.key],
               current.revision <= tombstone.clearedRevision {
                records.removeValue(forKey: tombstone.key)
            }
        }
    }

    private func recordClearTombstone(for record: ComposerDraftRecord) {
        var activeRecords = fallbackDocument.activeRecords
        activeRecords.removeAll { $0.key == record.key }
        fallbackDocument.activeRecords = activeRecords
        fallbackDocument.clearTombstones.removeAll { $0.key == record.key }
        fallbackDocument.clearTombstones.append(
            ComposerDraftClearTombstone(
                key: record.key,
                clearedRevision: record.revision,
                clearedAt: Date()
            )
        )
        persistFallbackDocumentReportingErrors(
            failureMessage: "Failed to save a cleared message draft marker."
        )
    }

    private func scheduleSave() {
        saveTask?.cancel()
        let delay = saveDelay
        saveTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.persistCurrentRecords()
        }
    }

    private func recordsForPersistence() -> [ComposerDraftRecord] {
        return records.values.sorted { lhs, rhs in
            if lhs.key.serverID != rhs.key.serverID {
                return lhs.key.serverID < rhs.key.serverID
            }
            if lhs.key.workspaceID != rhs.key.workspaceID {
                return lhs.key.workspaceID < rhs.key.workspaceID
            }
            return lhs.key.sessionID < rhs.key.sessionID
        }
    }

    private func persistCurrentRecords() async {
        // Before the first load the in-memory set is empty and writing it would
        // delete the saved drafts (a scene backgrounding while the launch waits
        // for protected data flushes here).
        guard isLoaded else { return }
        if durableFileUnreadable {
            await loadDurableRecords()
            guard !durableFileUnreadable else { return }
        }
        if fallbackFileUnreadable {
            await loadFallbackRecords()
        }
        let snapshot = recordsForPersistence()

        do {
            try await persistence.save(snapshot)
            // Pruning drops clear markers the unread backup may still need.
            if !fallbackFileUnreadable {
                pruneFallbackDocumentCovered(by: snapshot)
            }
            try persistFallbackDocument()
            lastError = nil
        } catch {
            lastError = "Failed to save local message drafts."
            composerDraftLogger.error("Draft save failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func pruneFallbackDocumentCovered(by snapshot: [ComposerDraftRecord]) {
        var activeRecords = fallbackDocument.activeRecords
        activeRecords.removeAll { activeRecord in
            if let durableRecord = snapshot.first(where: { $0.key == activeRecord.key }) {
                return !composerDraftRecordIsNewer(activeRecord, than: durableRecord)
            }
            return fallbackDocument.clearTombstones.contains { $0.key == activeRecord.key }
        }
        fallbackDocument.activeRecords = activeRecords

        fallbackDocument.clearTombstones.removeAll { tombstone in
            guard let durableRecord = snapshot.first(where: { $0.key == tombstone.key }) else {
                return true
            }
            return durableRecord.revision > tombstone.clearedRevision
        }
    }

    @discardableResult
    private func persistFallbackDocumentReportingErrors(failureMessage: String) -> Bool {
        do {
            try persistFallbackDocument()
            return true
        } catch {
            lastError = failureMessage
            composerDraftLogger.error("Draft fallback write failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private func persistFallbackDocument() throws {
        // Writing or removing a backup that was never read would drop its drafts.
        guard !fallbackFileUnreadable else { return }
        let fileManager = FileManager.default
        guard !fallbackDocument.isEmpty else {
            if fileManager.fileExists(atPath: lifecycleFallbackURL.path) {
                try fileManager.removeItem(at: lifecycleFallbackURL)
            }
            return
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(fallbackDocument)
        try writeProtectedComposerDraftData(data, to: lifecycleFallbackURL)
    }

    private static func defaultFileURL(fileManager: FileManager) -> URL {
        AppLibrary.applicationSupport(fileManager: fileManager)
            .appending(path: "ComposerDrafts", directoryHint: .isDirectory)
            .appending(path: "drafts-v1.json", directoryHint: .notDirectory)
    }
}
