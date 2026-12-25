import Foundation

// A thing of a server by its id alone (`capabilities.things`, `oppi://thing/<id>`). Ids are the server's:
// handed back, never read.

/// What a server says of a thing before anything else (`GET /things/<id>`): what kind it is and where it
/// lives, never its name.
struct ServerThing: Decodable, Equatable, Sendable {
    /// The chat it lives in and the project of that, or the place alone; neither for a place this device
    /// does not list.
    struct Home: Decodable, Hashable, Sendable {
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

/// A thing as a message carries it: the chip in the message field, sent as the server gave it
/// (`GET /things/<id>/mention`), and the card in the chat, where `still` is its picture as it was then.
struct ThingCard: Codable, Equatable, Hashable, Sendable {
    let title: String
    let symbol: String
    /// The word a person reads for its kind, in the server's words ("Board").
    let type: String
    let link: String
    /// An attachment of the chat the card is in.
    var still: String?

    /// The thing and the server its link names; nil for a link that is none to a thing.
    var target: (id: String, server: String)? {
        guard let url = URL(string: link), case .success(let link)? = PaneLinkCodec.decode(url),
              case .thing(let id) = link.route, let server = link.server else { return nil }
        return (id, server)
    }
}

/// What a server offers behind "+" in one chat (`capabilities.chatOffers`): shown by its title and symbol, asked for by
/// its id. The app knows none of them.
struct ChatOffer: Decodable, Equatable, Hashable, Sendable {
    let id: String
    let title: String
    let symbol: String
}
