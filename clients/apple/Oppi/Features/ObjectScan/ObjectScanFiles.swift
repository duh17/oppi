import Foundation
import simd

/// One scan's working folder in the app's temporary directory: the capture's
/// photos, the reconstruction checkpoint, and the built model. Nothing in it
/// outlives the scan: the composer removes the folder once it has copied the
/// model into the draft, and the scan screen removes it on cancel or failure.
struct ObjectScanFolder: Sendable, Equatable {
    static let namePrefix = "ObjectScan-"

    let root: URL

    var images: URL { root.appending(path: "Images", directoryHint: .isDirectory) }
    var checkpoint: URL { root.appending(path: "Checkpoint", directoryHint: .isDirectory) }
    var model: URL { root.appending(path: "Model", directoryHint: .isDirectory) }

    /// Parents already swept in this process.
    @MainActor private static var sweptParents: Set<URL> = []

    /// A new, empty folder under `parent`. The first scan of the process first
    /// removes the folders an earlier process left there (the app was quit
    /// mid-scan), so their photos do not stay on the device. Later scans sweep
    /// nothing: an earlier scan whose screen has closed may still be finishing
    /// or cancelling in this folder.
    @MainActor
    static func make(in parent: URL = FileManager.default.temporaryDirectory) throws -> Self {
        let fileManager = FileManager.default
        if sweptParents.insert(parent.standardizedFileURL).inserted {
            let leftovers = (try? fileManager.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? []
            for url in leftovers where url.lastPathComponent.hasPrefix(namePrefix) {
                try? fileManager.removeItem(at: url)
            }
        }
        let folder = Self(
            root: parent.appending(path: namePrefix + UUID().uuidString, directoryHint: .isDirectory)
        )
        for url in [folder.images, folder.checkpoint, folder.model] {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        }
        return folder
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

/// A finished scan: the USDZ in its scan folder, and the line the agent reads
/// about it.
struct ObjectScanResult: Sendable {
    let modelURL: URL
    let note: String
    let folder: ObjectScanFolder
}

enum ObjectScanText {
    /// `scan-2026-12-17-142305.usdz`: the local time the model was built.
    static func fileName(for date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return "scan-\(formatter.string(from: date)).usdz"
    }

    /// What the message says about the attached scan, so the agent knows its
    /// size without opening it. `size` is the model's bounding box in
    /// millimetres (x, y, z: width, height, depth, y up), rounded to whole
    /// millimetres and never below 1.
    static func note(fileName: String, sizeMillimetres size: SIMD3<Float>) -> String {
        let dimensions = [size.x, size.y, size.z]
            .map { String(max(1, Int($0.rounded()))) }
            .joined(separator: " × ")
        return "Scanned object \(fileName), about \(dimensions) mm (W × H × D), real-world scale."
    }
}
