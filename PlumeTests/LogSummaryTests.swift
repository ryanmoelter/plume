import Foundation
import Testing
@testable import Plume

/// What Plume logs about data it could not read says what went wrong and
/// where, and never repeats the data.
struct LogSummaryTests {
    private struct Payload: Codable {
        struct Item: Codable { var count: Double }
        var items: [Item]
    }

    private func decodingError(_ json: String) throws -> any Error {
        try #require(throws: DecodingError.self) { try JSONDecoder().decode(Payload.self, from: Data(json.utf8)) }
    }

    @Test func aCodingErrorNamesThePlaceAndNotTheValue() throws {
        let mismatch = try decodingError(#"{"items":[{"count":"secret"}]}"#).logSummary
        #expect(mismatch.hasPrefix("type mismatch at items."))
        #expect(!mismatch.contains("secret"))
        #expect(try decodingError("{}").logSummary == "no key items at the top level")
        #expect(try decodingError("secret").logSummary == "bad data at the top level")

        let encoding = try #require(throws: EncodingError.self) {
            try JSONEncoder().encode(Payload(items: [.init(count: .nan)]))
        }
        #expect(encoding.logSummary.hasPrefix("invalid value at items."))
    }

    @Test func anUndecodableClaudeLineIsNamedByKindAndLength() {
        #expect(StreamJSONDecoder.undecodableSummary(of: "a secret") == "not JSON, 8 bytes")
        #expect(StreamJSONDecoder.undecodableSummary(of: #"{"a":"é"}"#) == "JSON missing a required field, 10 bytes")
    }
}
