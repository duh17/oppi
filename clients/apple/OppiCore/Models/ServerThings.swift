import Foundation

// A thing of a server by its id alone (`capabilities.things`, `oppi://thing/<id>`). Ids are the server's:
// handed back, never read.

/// What a server says of a thing before anything else (`GET /things/<id>`): what kind it is and where it
/// lives, never its name.
struct ServerThing: Decodable, Equatable, Sendable {
    /// The chat it lives in and the project of that, or the place alone; neither for a place this device
    /// does not list.
    struct Home: Decodable, Equatable, Sendable {
        let session: String?
        let workspace: String?
    }

    let id: String
    /// The word a person reads for its kind, in the server's words ("Board").
    let type: String
    let home: Home

    /// `type` as one short line, for a sentence; nil when the server sent none.
    var kind: String? {
        let line = type.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        return line.isEmpty ? nil : String(line.prefix(40))
    }
}
