import Foundation

nonisolated struct ClaudePromotion: Codable, Equatable, Sendable {
    let startsAt: Date
    let endsAt: Date
    let multiplier: Double
    let label: String

    struct Presentation: Equatable, Sendable {
        let text: String
        let notchFraction: Double?
    }

    func presentation(window: RateLimitInfo.Window?, length: TimeInterval, now: Date) -> Presentation? {
        guard startsAt <= now, now < endsAt, multiplier.isFinite, multiplier > 1,
              let window, (0..<1).contains(window.utilization), let reset = window.resetsAt,
              now < reset, length > 0 else { return nil }
        let start = reset.addingTimeInterval(-length)
        guard startsAt <= start, start <= now else { return nil }
        if reset <= endsAt {
            return Presentation(text: label, notchFraction: 1 / multiplier)
        }
        return Presentation(text: "Up to " + label, notchFraction: nil)
    }

    static func decode(_ data: Data, now: Date, previous: Self?) -> Self? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let key = "tengu_rate_limit_promo_notices"
        for name in ["cachedGrowthBookFeatures", "cachedFeatureFlags"] {
            guard let cache = root[name] as? [String: Any], let notices = cache[key] as? [Any] else { continue }
            for case let notice as [String: Any] in notices {
                guard notice["bar"] as? String == "seven_day", notice["variant"] as? String == "suggestion",
                      let text = notice["text"] as? String else { continue }
                if let promotion = parse(text, now: now, previous: previous) { return promotion }
            }
        }
        return nil
    }

    private static func parse(_ text: String, now: Date, previous: Self?) -> Self? {
        let pattern = /^Up to (([1-9][0-9]*(?:\.[0-9]+)?)x usage until ([A-Z][a-z]{2} [1-9][0-9]?, [1-9][0-9]?(?:am|pm)) PT)(?: · Terms apply: \S+)?$/
        guard let match = text.wholeMatch(of: pattern),
              let rate = Double(match.2), rate.isFinite, rate > 1 else { return nil }
        let label = String(match.1)
        if let previous, previous.label == label {
            return previous.startsAt <= now && now < previous.endsAt && previous.multiplier == rate ? previous : nil
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(identifier: "America/Los_Angeles")
        formatter.dateFormat = "yyyy MMM d, ha"
        formatter.amSymbol = "am"
        formatter.pmSymbol = "pm"
        var calendar = formatter.calendar!
        calendar.timeZone = formatter.timeZone
        let year = calendar.component(.year, from: now)
        // A yearless date only identifies a nearby deadline, including one across New Year's.
        for candidate in year...(year + 1) {
            let dateText = "\(candidate) \(match.3)"
            guard let end = formatter.date(from: dateText), formatter.string(from: end) == dateText,
                  end > now, end.timeIntervalSince(now) <= 31 * 86400 else { continue }
            return Self(startsAt: now, endsAt: end, multiplier: rate, label: label)
        }
        return nil
    }
}
