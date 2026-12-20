import Foundation
import Observation

/// Who asks for a phone tool call, as the approval sheet names them. `machine` is this device's own name or the
/// paired server's name from the app's own server record, never a name the server sent.
struct PhoneToolCaller: Equatable, Sendable {
    struct Model: Equatable, Sendable {
        let provider: String
        let id: String
    }

    let kind: PhoneToolCallerKind
    let machine: String
    var sessionId: String?
    var sessionName: String?
    var workspaceName: String?
    /// The saved Agent the session runs, if any.
    var agent: String?
    var model: Model?
    /// The paired server's id in this app, for a server's call.
    var serverId: String?

    /// Whose idempotency keys a create's key is among: This iPhone's, or one paired server's.
    var idempotencyScope: String {
        switch kind {
        case .thisIPhone: kind.rawValue
        case .server: "\(kind.rawValue):\(serverId ?? "")"
        }
    }
}

/// One row of what the sheet shows: a label, its value, and the key of its accessibility id.
struct PhoneToolsApprovalDetail: Equatable, Sendable {
    let key: String
    let label: String
    let value: String
}

/// What the owner is asked: one call of one tool, by one caller.
struct PhoneToolsApprovalRequest: Identifiable, Equatable, Sendable {
    let id: UUID
    let tool: PhoneTool
    let caller: PhoneToolCaller
    /// What will be read or created, row by row.
    let details: [PhoneToolsApprovalDetail]
    let expiresAt: Date

    /// "Add an event to your calendar?", "Read your calendar events?", "List your calendars?"
    var title: String {
        switch tool {
        case .calendarList: String(localized: "List your calendars?")
        case .calendarEvents: String(localized: "Read your calendar events?")
        case .calendarCreateEvent: String(localized: "Add an event to your calendar?")
        }
    }
}
