import Foundation

// The Models page's wire types (`ModelJob*` in `server/src/shared/types/protocol.ts`): `GET /model-jobs`
// and `PUT /model-jobs/{id}`. The host words every section, row and option; a client renders them
// from these fields alone and never branches on a job's or an option's id.

/// A job's value: one option's value, a list of them (`multi`; empty is the job's "all"), or none
/// (nothing set, or no single value, as "Mixed").
enum ModelJobValue: Codable, Sendable, Hashable {
    case none
    case one(String)
    case many([String])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .none
        } else if let value = try? container.decode(String.self) {
            self = .one(value)
        } else {
            self = .many(try container.decode([String].self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .none: try container.encodeNil()
        case .one(let value): try container.encode(value)
        case .many(let values): try container.encode(values)
        }
    }

    /// The option values this value chooses.
    var chosen: Set<String> {
        switch self {
        case .none: []
        case .one(let value): [value]
        case .many(let values): Set(values)
        }
    }
}

/// One choice of a model job; the host already left out what is not connected.
struct ModelJobOption: Codable, Sendable, Hashable {
    /// What `PUT /model-jobs/{id}` takes, and what the job's value holds when chosen.
    let value: String
    let title: String
    let subtitle: String?
    /// Where the data goes, worded for display ("On this Mac", "OpenRouter → Google").
    let destination: String?
    /// The heading the option is listed under, such as its provider's name.
    let group: String?

    init(value: String, title: String, subtitle: String? = nil, destination: String? = nil, group: String? = nil) {
        self.value = value
        self.title = title
        self.subtitle = subtitle
        self.destination = destination
        self.group = group
    }
}

/// One job a model does on a host, read from and written to the job's own home file.
struct ModelJob: Codable, Sendable, Hashable, Identifiable {
    /// `single` takes one option's value, `multi` a list of them, `info` only lists what is
    /// available. A kind this build does not know reads as `info`: shown, never written.
    enum Kind: String, Codable, Sendable, Hashable {
        case single, multi, info

        init(from decoder: Decoder) throws {
            self = Kind(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .info
        }
    }

    let id: String
    let title: String
    let detail: String?
    let kind: Kind
    let value: ModelJobValue
    /// What the row shows for the value: a model's title, "Automatic", "Mixed", "All models".
    let valueLabel: String
    /// Where the chosen option sends data, worded for display.
    let destination: String?
    let options: [ModelJobOption]
    let writable: Bool
    /// A saved value applies only after the host restarts.
    let restartRequired: Bool?
    /// A line under the row, such as why the value is not among the options.
    let note: String?

    init(
        id: String,
        title: String,
        detail: String? = nil,
        kind: Kind,
        value: ModelJobValue,
        valueLabel: String,
        destination: String? = nil,
        options: [ModelJobOption],
        writable: Bool,
        restartRequired: Bool? = nil,
        note: String? = nil
    ) {
        self.id = id
        self.title = title
        self.detail = detail
        self.kind = kind
        self.value = value
        self.valueLabel = valueLabel
        self.destination = destination
        self.options = options
        self.writable = writable
        self.restartRequired = restartRequired
        self.note = note
    }

    // `value` is on the wire as `null` when nothing is set, so it is decoded even when absent.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        detail = try container.decodeIfPresent(String.self, forKey: .detail)
        kind = try container.decode(Kind.self, forKey: .kind)
        value = try container.decodeIfPresent(ModelJobValue.self, forKey: .value) ?? .none
        valueLabel = try container.decode(String.self, forKey: .valueLabel)
        destination = try container.decodeIfPresent(String.self, forKey: .destination)
        options = try container.decode([ModelJobOption].self, forKey: .options)
        writable = try container.decode(Bool.self, forKey: .writable)
        restartRequired = try container.decodeIfPresent(Bool.self, forKey: .restartRequired)
        note = try container.decodeIfPresent(String.self, forKey: .note)
    }
}

/// A titled group of jobs; a client keys its folded state by `id`.
struct ModelJobSection: Codable, Sendable, Hashable, Identifiable {
    let id: String
    let title: String
    let jobs: [ModelJob]
}

/// `GET /model-jobs`.
struct ModelJobsResponse: Codable, Sendable, Hashable {
    let sections: [ModelJobSection]
}

/// `PUT /model-jobs/{id}` body; answered with the updated `ModelJob`.
struct PutModelJobRequest: Codable, Sendable, Hashable {
    let value: ModelJobValue
}
