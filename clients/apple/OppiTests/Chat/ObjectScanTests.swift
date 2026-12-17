import Foundation
#if !targetEnvironment(macCatalyst)
// ObjectCaptureSession lives in RealityKit's SwiftUI cross-import overlay.
import RealityKit
import SwiftUI
#endif
import Testing
@testable import Oppi

@Suite("Object scan")
@MainActor
struct ObjectScanTests {
    @Test func noteRoundsToWholeMillimetresInWidthHeightDepthOrder() {
        let note = ObjectScanText.note(
            fileName: "scan-2026-12-17-142305.usdz",
            sizeMillimetres: SIMD3(119.6, 80.4, 45.5)
        )
        #expect(note == "Scanned object scan-2026-12-17-142305.usdz, about 120 × 80 × 46 mm (W × H × D), real-world scale.")
    }

    @Test func noteNeverSaysZeroMillimetres() {
        let note = ObjectScanText.note(fileName: "scan.usdz", sizeMillimetres: SIMD3(0.3, 1520.2, 2.49))
        #expect(note.contains("about 1 × 1520 × 2 mm"))
    }

    @Test func fileNameIsTheBuildTimeInTheGivenZone() throws {
        let date = try #require(ISO8601DateFormatter().date(from: "2026-12-17T14:23:05Z"))
        #expect(ObjectScanText.fileName(for: date, timeZone: try #require(TimeZone(identifier: "UTC")))
            == "scan-2026-12-17-142305.usdz")
        #expect(ObjectScanText.fileName(for: date, timeZone: try #require(TimeZone(identifier: "America/Los_Angeles")))
            == "scan-2026-12-17-062305.usdz")
    }

    @Test func firstFolderSweepsAnEarlierProcessesLeftoversAndLaterOnesKeepLiveScans() throws {
        let parent = try makeParent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let stale = parent.appending(path: ObjectScanFolder.namePrefix + "quit-mid-scan", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: stale.appending(path: "IMG_0001.HEIC"))
        let unrelated = parent.appending(path: "keep.txt")
        try Data([0]).write(to: unrelated)

        let first = try ObjectScanFolder.make(in: parent)
        try Data([4]).write(to: first.images.appending(path: "IMG_0001.HEIC"))
        let second = try ObjectScanFolder.make(in: parent)

        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
        #expect(FileManager.default.fileExists(atPath: first.images.appending(path: "IMG_0001.HEIC").path))
        for url in [second.images, second.checkpoint, second.model] {
            #expect(FileManager.default.fileExists(atPath: url.path))
        }
    }

    @Test func scannedModelAttachesAsAPickedFileWithItsSizeNoteAndLeavesNoScanFiles() async throws {
        let parent = try makeParent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let draft = try DraftFixture()
        defer { draft.remove() }
        let store = draft.makeStore()
        let scan = try makeScan(in: parent)
        var text = "What is this part?"
        var pending: [PendingAttachment] = []
        var failure: String?

        let attached = await ComposerShared.importSelectedFiles(
            .success([scan.modelURL]),
            getAttachments: { pending },
            setAttachments: { pending = $0 },
            store: store,
            shouldAccept: { true },
            onFailure: { failure = $0 }
        )
        ComposerShared.finishObjectScanImport(scan, attached: attached, getText: { text }, setText: { text = $0 })

        #expect(attached)
        #expect(failure == nil)
        let file = try #require(pending.first)
        #expect(pending.count == 1)
        #expect(file.source == .localFile)
        #expect(file.displayName == "scan-2026-12-17-142305.usdz")
        #expect(file.localMimeType == "model/vnd.usdz+zip")
        let draftURL = try #require(file.localFileURL)
        #expect(store.isImportedAttachmentFile(draftURL))
        #expect(try Data(contentsOf: draftURL) == Data("usdz".utf8))
        #expect(text == "What is this part?\n\n\(scan.note)")
        #expect(!FileManager.default.fileExists(atPath: scan.folder.root.path))
    }

    @Test func refusedScanAddsNoNoteAndLeavesNoScanFiles() async throws {
        let parent = try makeParent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let draft = try DraftFixture()
        defer { draft.remove() }
        let scan = try makeScan(in: parent)
        var text = ""
        var pending: [PendingAttachment] = []
        var failure: String?

        let attached = await ComposerShared.importSelectedFiles(
            .success([scan.modelURL]),
            getAttachments: { pending },
            setAttachments: { pending = $0 },
            store: draft.makeStore(),
            shouldAccept: { false },
            onFailure: { failure = $0 }
        )
        ComposerShared.finishObjectScanImport(scan, attached: attached, getText: { text }, setText: { text = $0 })

        #expect(!attached)
        #expect(pending.isEmpty)
        #expect(text.isEmpty)
        #expect(failure == ComposerShared.photoLibraryImportRefusedMessage)
        #expect(!FileManager.default.fileExists(atPath: scan.folder.root.path))
    }

    #if !targetEnvironment(macCatalyst)
    @Test func cancelledScanRemovesItsFolderAndReportsCancel() throws {
        let parent = try makeParent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let folder = try ObjectScanFolder.make(in: parent)
        try Data([1]).write(to: folder.images.appending(path: "IMG_0001.HEIC"))
        var outcomes: [ObjectScanModel.Outcome] = []
        let model = ObjectScanModel(folder: folder) { outcomes.append($0) }

        model.cancel()
        model.cancel()

        #expect(!FileManager.default.fileExists(atPath: folder.root.path))
        #expect(outcomes.count == 1)
        if case .cancelled? = outcomes.first {} else { Issue.record("expected cancelled, got \(outcomes)") }
    }

    @Test func failedScanRemovesItsFolderAndReportsTheMessage() throws {
        let parent = try makeParent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let folder = try ObjectScanFolder.make(in: parent)
        try Data([1]).write(to: folder.checkpoint.appending(path: "state"))
        var outcomes: [ObjectScanModel.Outcome] = []
        let model = ObjectScanModel(folder: folder) { outcomes.append($0) }

        model.finish(.failed("Tracking failed."))
        model.finish(.cancelled)

        #expect(!FileManager.default.fileExists(atPath: folder.root.path))
        #expect(outcomes.count == 1)
        if case .failed("Tracking failed.")? = outcomes.first {} else { Issue.record("expected failed, got \(outcomes)") }
    }

    @Test func failureMessagesNameTheReasonForAppleErrorsAndKeepOthersOwnText() {
        #expect(ObjectScanModel.message(for: ObjectCaptureSession.Error.trackingFailed)
            == "The scan lost its position. Move slowly, keep the object in view and in good light, and try again.")
        #expect(ObjectScanModel.message(for: PhotogrammetrySession.Error.invalidImages(URL(filePath: "/tmp/Images")))
            == "The photos couldn't be turned into a model. Try again with the object in good light.")
        let other = NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Disk is on fire."])
        #expect(ObjectScanModel.message(for: other) == "Disk is on fire.")
    }

    @Test func scannedResultKeepsItsFolderForTheComposer() throws {
        let parent = try makeParent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let scan = try makeScan(in: parent)
        var outcomes: [ObjectScanModel.Outcome] = []
        let model = ObjectScanModel(folder: scan.folder) { outcomes.append($0) }

        model.finish(.scanned(scan))

        #expect(FileManager.default.fileExists(atPath: scan.modelURL.path))
        if case .scanned? = outcomes.first {} else { Issue.record("expected scanned, got \(outcomes)") }
    }
    #endif

    // MARK: - Fixtures

    private func makeParent() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "ObjectScanTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeScan(in parent: URL) throws -> ObjectScanResult {
        let folder = try ObjectScanFolder.make(in: parent)
        try Data([9, 9]).write(to: folder.images.appending(path: "IMG_0001.HEIC"))
        let fileName = "scan-2026-12-17-142305.usdz"
        let modelURL = folder.model.appending(path: fileName)
        try Data("usdz".utf8).write(to: modelURL)
        return ObjectScanResult(
            modelURL: modelURL,
            note: ObjectScanText.note(fileName: fileName, sizeMillimetres: SIMD3(120, 80, 45)),
            folder: folder
        )
    }

    private struct DraftFixture {
        let rootURL: URL

        init() throws {
            rootURL = FileManager.default.temporaryDirectory
                .appending(path: "ObjectScanDrafts-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        }

        @MainActor
        func makeStore() -> ComposerDraftStore {
            ComposerDraftStore(fileURL: rootURL.appending(path: "drafts.json"), saveDelay: .seconds(60))
        }

        func remove() {
            try? FileManager.default.removeItem(at: rootURL)
        }
    }
}
