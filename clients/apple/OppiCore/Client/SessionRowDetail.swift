import Foundation

/// What a compact row shows beside its status: the person's choice in Settings › Session Rows › Row
/// Detail. A compact row is a thread's child listed under a lead's card, one level past the lead
/// (`SessionRowView.Layout.compact`); every compact row reads the same choice. Full rows keep every
/// detail the Details switches allow.
enum SessionRowDetail: String, CaseIterable, Sendable, Codable {
    case context
    case cost
    case model
    case workspace
    case time
    case files

    var displayName: String {
        switch self {
        case .context: String(localized: "Context Usage")
        case .cost: String(localized: "Cost")
        case .model: String(localized: "Model")
        case .workspace: String(localized: "Workspace")
        case .time: String(localized: "Time")
        case .files: String(localized: "Files Touched")
        }
    }
}
