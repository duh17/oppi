import Foundation

/// What a form held when the app asked who may get its answer (`AISharingGate`). Until the person
/// says so the words are nowhere but in the app, and iOS may end it while the question is up. So
/// they are on the device from the question until its answer; a page that opens again after such an
/// end takes them back. One nobody comes back for goes once its page says it is settled, or when the
/// app opens a day later (`forgetOld`). Device backups leave it out. One question shows at a time, so
/// there is one file.
struct PluginScreenKeptForm: Codable, Equatable {
    let server: String
    let entry: String
    let scope: String
    let page: String
    var values: [String: JSONValue] = [:]

    static let fileURL = AppLibrary.applicationSupport().appendingPathComponent("PluginScreenForm.json", isDirectory: false)

    func keep() {
        do {
            try FileManager.default.createDirectory(
                at: Self.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try JSONEncoder().encode(self).write(to: Self.fileURL, options: [.atomic, .completeFileProtectionUnlessOpen])
            var url = Self.fileURL
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
        } catch {
            // None at all rather than one that a backup takes along.
            Self.forget()
            ClientLog.error("PluginScreen", "Could not keep a form during its question", metadata: ["error": error.localizedDescription])
        }
    }

    /// The kept values of this form, which then are the page's alone; nil when none of its are kept.
    @discardableResult
    func take() -> [String: JSONValue]? {
        Self.forgetOld()
        guard var kept = Self.kept else { return nil }
        let values = kept.values
        kept.values = self.values
        guard kept == self else { return nil }
        Self.forget()
        return values
    }

    static func forget() {
        try? FileManager.default.removeItem(at: fileURL)
    }

    private static let longest: TimeInterval = 24 * 60 * 60

    /// Deletes one kept for a day or longer: the app runs it as it opens.
    static func forgetOld(now: Date = Date()) {
        guard let kept = try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.modificationDate] as? Date,
              now.timeIntervalSince(kept) >= longest else { return }
        forget()
    }

    /// The server is removed from this device.
    static func forget(server: String) {
        if kept?.server == server { forget() }
    }

    private static var kept: Self? {
        (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    }
}

extension PluginScreenViewController {
    /// This form, without its values.
    var keptForm: PluginScreenKeptForm? {
        connection?.currentServerId.map { PluginScreenKeptForm(server: $0, entry: entry, scope: scope, page: shownPage) }
    }

    /// Sends the page's action. A form's draft is on the device while the app asks who may get it.
    func act(
        on stream: PluginScreenStream, watch: String, action: String, row: String?, section: String?, values: [PluginScreenValue]?
    ) async -> PluginScreenStream.Result {
        var form = isForm ? keptForm : nil
        // By the page as it is sent: it may have changed or ended once the question shows.
        let secrets = Set(content?.sections.flatMap(\.rows).filter { $0.input == "secret" }.map(\.id) ?? [])
        form?.values = draft.filter { !secrets.contains($0.key) }
        let kept = form
        let result = await stream.act(watch: watch, action: action, row: row, section: section, values: values) {
            kept?.keep()
        }
        kept?.take()
        return result
    }

    /// Once the page asks for nothing any more, what was kept for it is settled.
    func settleKeptForm(from before: PluginScreenPage?, to next: PluginScreenPage?) {
        guard let next, next.submit == nil, next.state?.kind != "loading",
              before == nil || before?.submit != nil || before?.state != nil else { return }
        keptForm?.take()
    }

    /// A form starts from the values its rows carry; the person's edits win from then on.
    func seedDraft(_ page: PluginScreenPage) {
        guard page.submit != nil else { return }
        if draft.isEmpty, let kept = keptForm?.take() { draft = kept }
        for row in page.sections.flatMap(\.rows) where draft[row.id] == nil {
            switch row.kind {
            case "choice" where row.several == true:
                // A switch for each option, as the server gets them.
                for option in row.options ?? [] where draft[option.value] == nil {
                    draft[option.value] = .bool(row.pickedValues?.contains(option.value) == true)
                }
            case "toggle", "choice", "field": draft[row.id] = row.value ?? (row.kind == "field" ? .string("") : nil)
            default: break
            }
        }
    }
}
