import Foundation

/// The words and glyphs of one document's edit entry: the pencil that opens
/// our editor, and the "…" that holds Edit with Session. Workspace files,
/// Skill files, and the Agent, Schedule, and Pi readers say the same thing.
enum DocumentEditLabels {
    static let systemImage = "pencil"
    /// The pencil's word, and its VoiceOver name: the reader's bar also offers
    /// the …'s Edit, which customizes the bar, so this one says what it edits.
    static let editFile = String(localized: "Edit File")
    /// An Oppi session revises the document.
    static let editWithSession = String(localized: "Edit with Session")
    static let editWithSessionImage = "text.bubble"
}

/// Editing a document through an Oppi session instead of the editor.
struct DocumentAgentEditAction {
    let start: @MainActor () -> Void
}
