import Foundation

// Render preview's wire between a device and the server's broker
// (`protocol/render-preview.json`, v1). A paired device's app offers to draw
// with `render_provider` on its app-event stream; the server sends the device
// it chose `render_requested` (an `AppEventMessage`), the device reads the
// request over HTTP, posts what it does, and uploads PNG pages. Nobody is
// asked on the device: it draws at once or refuses. What it posts with
// `done` is the export's `RenderPreviewDeviceReport`.

/// `render_provider`: whether this app can draw a preview now. Sent on the
/// app-event stream after `app_events_connected` and again on every change;
/// the server keeps the last one, and a closed socket withdraws it. Fits the
/// stream's 1,024-byte client frame.
struct RenderProviderFrame: Codable, Equatable, Sendable {
    var type = "render_provider"
    var v = 1
    /// Settings > Privacy & Security > Draw Previews for Agents
    /// (`SettingsCatalog.renderPreviews`).
    var available: Bool
    var phase: Phase
    /// App Lock is on.
    var locked: Bool
    var idiom: RenderPreviewDeviceReport.Idiom
    /// The app's window, `[width, height]` in points.
    var window: [Double]
    /// `<version> (<build>)`.
    var build: String

    enum Phase: String, Codable, Sendable {
        case active, inactive, background
    }
}

/// What the chosen device reads: `GET /render/requests/{id}`.
struct RenderPreviewRequest: Decodable, Equatable, Sendable {
    var v: Int
    var id: String
    var caller: Caller
    var subject: Subject
    var page: Page

    /// Who asked, named from the server's own records.
    struct Caller: Decodable, Equatable, Sendable {
        var kind: Kind
        var sessionId: String?
        var sessionName: String?
        var agentId: String?
        var agentName: String?
        var workspaceId: String?
        var workspaceName: String?

        enum Kind: String, Decodable, Sendable {
            /// An agent's tool call in this session.
            case session
            /// A shell on the server's host.
            case cli
        }
    }

    /// What to draw. A kind this build does not know is answered with
    /// `refused: unsupported_subject`.
    enum Subject: Decodable, Equatable, Sendable {
        case document(Document)
        case unsupported(kind: String)

        struct Document: Decodable, Equatable, Sendable {
            var markdown: String
            /// Relative to the workspace's folder when inside it, else a
            /// host path; absent for a document read from stdin.
            var sourceFilePath: String?
            /// The workspace the document's relative paths read from.
            var workspaceId: String?
            var surface: RenderPreviewDeviceReport.Surface
        }

        private enum CodingKeys: String, CodingKey {
            case kind
        }

        init(from decoder: Decoder) throws {
            let kind = try decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .kind)
            self = kind == "document" ? .document(try Document(from: decoder)) : .unsupported(kind: kind)
        }
    }

    /// The page to draw: `window` is a window width in points, from which the
    /// device subtracts the surface's own insets.
    struct Page: Decodable, Equatable, Sendable {
        var window: Double
        var scale: Double
        /// In points.
        var pageHeight: Double
        var maxPages: Int
    }
}

/// A machine refusal: the server asks the next device.
enum RenderPreviewRefusal: String, Encodable, Sendable {
    case notActive = "not_active"
    case locked
    case switchedOff = "switched_off"
    case busy
    case unsupportedSubject = "unsupported_subject"
}

/// What the chosen device posts: `POST /render/requests/{id}/state`.
/// `drawing` comes first; `done`, `refused` and `failed` end the device's part.
enum RenderPreviewStatePost: Encodable, Sendable {
    /// Drawing: the server's drawing clock starts.
    case drawing
    /// Drawn, and every page the report names is uploaded.
    case done(report: RenderPreviewDeviceReport)
    case refused(RenderPreviewRefusal)
    case failed(message: String)

    private enum CodingKeys: String, CodingKey {
        case state, report, reason, message
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .drawing:
            try c.encode("drawing", forKey: .state)
        case .done(let report):
            try c.encode("done", forKey: .state)
            try c.encode(report, forKey: .report)
        case .refused(let reason):
            try c.encode("refused", forKey: .state)
            try c.encode(reason, forKey: .reason)
        case .failed(let message):
            try c.encode("failed", forKey: .state)
            try c.encode(message, forKey: .message)
        }
    }
}

/// Why the server ended or moved the request this device holds
/// (`render_settled`): the device drops its drawing.
enum RenderPreviewSettledOutcome: String, Decodable, Sendable {
    /// The owner cancelled it, or the device did not answer within 3 s and
    /// the server moved on.
    case cancelled
    /// The drawing took longer than its limit.
    case failed
}
