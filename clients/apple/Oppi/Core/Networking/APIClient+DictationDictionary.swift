import Foundation

struct DictationDictionaryList: Decodable, Sendable {
    let revision: Int
    let phrases: [String]
    let provider: String?
}

extension APIClient {
    /// A take's phrases and the server's speech provider. The lists are edited on the server's
    /// Dictation Dictionary plugin page, never here.
    func dictationDictionary(workspaceId: String?) async throws -> DictationDictionaryList {
        try await get(dictionaryPath(workspaceId), as: DictationDictionaryList.self)
    }

    private func dictionaryPath(_ workspaceId: String?) -> String {
        guard let workspaceId else { return "/dictation/dictionary/global" }
        let escaped = workspaceId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? ""
        return "/dictation/dictionary/workspaces/\(escaped)"
    }
}
