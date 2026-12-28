import Foundation

nonisolated extension Error {
    /// What went wrong in coding and where, without the value, which can be
    /// private. Any other error gives only its domain and code.
    var logSummary: String {
        switch self as any Error {
        case DecodingError.typeMismatch(_, let context): "type mismatch at \(Self.path(context.codingPath))"
        case DecodingError.valueNotFound(_, let context): "no value at \(Self.path(context.codingPath))"
        case DecodingError.keyNotFound(let key, let context): "no key \(key.stringValue) at \(Self.path(context.codingPath))"
        case DecodingError.dataCorrupted(let context): "bad data at \(Self.path(context.codingPath))"
        case EncodingError.invalidValue(_, let context):
            "invalid value at \(Self.path(context.codingPath))"
        default: "\((self as NSError).domain) \((self as NSError).code)"
        }
    }

    private static func path(_ keys: [any CodingKey]) -> String {
        keys.isEmpty ? "the top level" : keys.map(\.stringValue).joined(separator: ".")
    }
}
