import Foundation
import Testing
@testable import Plume

struct ClaudePromotionTests {
    private let label = "2x usage until Jan 3, 4pm PT"
    private let firstSeen = Date(timeIntervalSince1970: 1_798_329_600) // Dec 27, 2026 UTC
    private let end = Date(timeIntervalSince1970: 1_799_020_800) // Jan 4, 2027 UTC

    private func config(_ text: String, cache: String = "cachedGrowthBookFeatures",
                        bar: String = "seven_day", variant: String = "suggestion") throws -> Data {
        try JSONSerialization.data(withJSONObject: [cache: ["tengu_rate_limit_promo_notices": [
            ["bar": bar, "text": text, "variant": variant]
        ]]])
    }

    @Test func decodesCachesAndPreservesFirstObservation() throws {
        for cache in ["cachedGrowthBookFeatures", "cachedFeatureFlags"] {
            let data = try config("Up to " + label + " · Terms apply: clau.de/2x-terms", cache: cache)
            let promotion = try #require(ClaudePromotion.decode(data, now: firstSeen, previous: nil))
            #expect(promotion.startsAt == firstSeen)
            #expect(promotion.endsAt == end)
            #expect(promotion.multiplier == 2)
            #expect(promotion.label == label)
            #expect(ClaudePromotion.decode(data, now: firstSeen + 86400, previous: promotion) == promotion)
            #expect(ClaudePromotion.decode(data, now: end, previous: nil) == nil)
            #expect(ClaudePromotion.decode(data, now: firstSeen + 365 * 86400, previous: promotion) == nil)
        }
    }

    @Test func fallsBackWhenGrowthBookHasNoUsableNotice() throws {
        let data = try config("Up to " + label, cache: "cachedFeatureFlags")
        var root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        for unusable in [[], "invalid", [["text": "unknown"]]] as [Any] {
            root["cachedGrowthBookFeatures"] = ["tengu_rate_limit_promo_notices": unusable]
            let combined = try JSONSerialization.data(withJSONObject: root)
            #expect(ClaudePromotion.decode(combined, now: firstSeen, previous: nil)?.label == label)
        }
    }

    @Test func rejectsUnknownAndMalformedNotices() throws {
        let text = "Up to " + label
        let inputs = try [
            config(text, cache: "unknown"), config(text, bar: "fable"), config(text, variant: "other"),
            config("1x usage until Jan 3, 4pm PT"), config(text + " every weekend"),
            config("Up to 2x usage until Jan 3, 14pm PT"), Data("{}".utf8), Data("[".utf8)
        ]
        for data in inputs {
            #expect(ClaudePromotion.decode(data, now: firstSeen, previous: nil) == nil)
        }
    }

    @Test func respectsWindowBoundaries() {
        let promotion = ClaudePromotion(startsAt: firstSeen, endsAt: end, multiplier: 2, label: label)
        for length in [5.0 * 3600, 7.0 * 86400] {
            func reading(_ reset: Date?, _ now: Date, used: Double = 0.8) -> ClaudePromotion.Presentation? {
                promotion.presentation(window: .init(utilization: used, resetsAt: reset), length: length, now: now)
            }
            #expect(reading(firstSeen + length, firstSeen) == .init(text: label, notchFraction: 0.5))
            #expect(reading(end, end - 1)?.notchFraction == 0.5)
            #expect(reading(end + 1, end - 1) == .init(text: "Up to " + label, notchFraction: nil))
            #expect(reading(firstSeen + length - 1, firstSeen) == nil)
            #expect(reading(firstSeen + length, firstSeen - 1) == nil)
            #expect(reading(firstSeen + length, firstSeen, used: 1) == nil)
            #expect(reading(firstSeen + length, firstSeen + length) == nil)
            #expect(reading(end + length, end) == nil)
            #expect(reading(nil, firstSeen) == nil)
        }
    }
}
