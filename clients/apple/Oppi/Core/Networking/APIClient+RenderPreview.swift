import Foundation

/// The chosen device's half of render preview (`protocol/render-preview.json`): it reads the
/// request the server sent it `render_requested` for, posts what it does, and uploads each
/// drawn page before it posts `done`. Every route answers this device alone; any other gets 404.
extension APIClient {
    /// `GET /render/requests/{id}`: the request, read within 3 s of `render_requested`.
    func renderPreviewRequest(id: String) async throws -> RenderPreviewRequest {
        try await get("/render/requests/\(try percentEncodePathSegment(id))", as: RenderPreviewRequest.self)
    }

    /// `POST /render/requests/{id}/state`.
    func postRenderPreviewState(id: String, _ state: RenderPreviewStatePost) async throws {
        _ = try await post("/render/requests/\(try percentEncodePathSegment(id))/state", body: state)
    }

    /// `PUT /render/requests/{id}/pages/{n}`: one drawn page, `image/png`, while drawing.
    func putRenderPreviewPage(id: String, n: Int, png: Data) async throws {
        let path = "/render/requests/\(try percentEncodePathSegment(id))/pages/\(n)"
        let (data, response) = try await request("PUT", path: path, body: png, contentType: "image/png")
        try checkStatus(response, data: data)
    }
}
