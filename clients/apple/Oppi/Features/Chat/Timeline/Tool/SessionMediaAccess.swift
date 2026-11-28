import Foundation

/// Stored-attachment and session-file media for one session's tool rows.
///
/// The timeline controller builds one value per row, beside its
/// `MarkdownResourceAccess`, from its bound session, workspace, and route scope;
/// the row configuration carries it unchanged to the hosted media views. Leaf
/// views (inline image, video, voice message) take only the provider they need.
///
/// It carries functions only, never a connection, client, or store: each provider
/// calls a `SessionContentAccess` operation, which resolves the client and the
/// session's workspace when the provider runs, so a row built before either exists
/// can still load once they arrive.
///
/// A `nil` provider means that origin is unavailable, and the view shows its own
/// fallback (the read tool's text, "Image unavailable"). Availability is per
/// provider.
struct SessionMediaAccess {
    /// Bytes of a stored session attachment, by attachment id.
    let fetchAttachment: ((_ attachmentId: String) async throws -> Data)?
    /// A range-request source for a stored attachment (video, voice audio).
    let makeAttachmentMediaSource: (
        (_ attachmentId: String, _ mimeType: String?, _ sourceFileExtension: String?) async throws
            -> AuthenticatedMediaSource
    )?
    /// Bytes of a file the session read, by the path the tool reported.
    let fetchSessionFile: ((_ path: String) async throws -> Data)?
    /// A range-request source for a file the session read (video).
    let makeSessionFileMediaSource: ((_ path: String) async throws -> AuthenticatedMediaSource)?

    init(
        fetchAttachment: ((_ attachmentId: String) async throws -> Data)? = nil,
        makeAttachmentMediaSource: (
            (_ attachmentId: String, _ mimeType: String?, _ sourceFileExtension: String?) async throws
                -> AuthenticatedMediaSource
        )? = nil,
        fetchSessionFile: ((_ path: String) async throws -> Data)? = nil,
        makeSessionFileMediaSource: ((_ path: String) async throws -> AuthenticatedMediaSource)? = nil
    ) {
        self.fetchAttachment = fetchAttachment
        self.makeAttachmentMediaSource = makeAttachmentMediaSource
        self.fetchSessionFile = fetchSessionFile
        self.makeSessionFileMediaSource = makeSessionFileMediaSource
    }

    /// No session content: rows outside a timeline, or a timeline without a content owner.
    static var unavailable: Self { Self() }
}
