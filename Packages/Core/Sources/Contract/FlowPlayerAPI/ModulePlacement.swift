/// Where a third-party module goes in the preference order, relative to module ids; from its manifest's `placement`.
/// Encoded as the manifest writes it: `"first"`, `"last"`, `{"before": id}`, or `{"after": id}`.
public enum ModulePlacement: Sendable, Equatable, Encodable {
    case first
    case last
    case before(String)
    case after(String)

    private enum CodingKeys: String, CodingKey {
        case before
        case after
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .first:
            var container = encoder.singleValueContainer()
            try container.encode("first")
        case .last:
            var container = encoder.singleValueContainer()
            try container.encode("last")
        case .before(let id):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(id, forKey: .before)
        case .after(let id):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(id, forKey: .after)
        }
    }
}
