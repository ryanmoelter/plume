import Foundation
import Observation

/// One Antigravity account quota window parsed from `agy usage --json`.
nonisolated struct AntigravityQuotaWindow: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let groupName: String
    let bucketName: String
    let description: String?
    let windowLabel: String
    let usedPercent: Int
    let remainingAmount: Int64?
    let durationMinutes: Int?
    let resetsAt: Date?

    var utilization: Double { Double(usedPercent) / 100 }
    var windowLength: TimeInterval? { durationMinutes.map { TimeInterval($0) * 60 } }

    /// Compact timeframe name for tooltips and popovers (e.g. `"Gemini 5h"`).
    var timeframe: String? {
        if !groupName.isEmpty && !windowLabel.isEmpty && groupName.caseInsensitiveCompare(windowLabel) != .orderedSame {
            return "\(groupName) \(windowLabel)"
        }
        if !groupName.isEmpty { return groupName }
        if !windowLabel.isEmpty { return windowLabel }
        if !bucketName.isEmpty { return bucketName }
        return nil
    }
}

/// Optional credit and plan metadata reported alongside quota windows.
nonisolated struct AntigravityCredits: Codable, Equatable, Sendable {
    let remainingCredits: Int64
    let planName: String?
    let upgradeURI: String?
}

/// Persisted snapshot of `AntigravityQuotaStore`.
nonisolated struct AntigravityQuotaSnapshot: Codable, Equatable, Sendable {
    let windows: [AntigravityQuotaWindow]
    let credits: AntigravityCredits?
    let receivedAt: Date

    /// Any window that has reset since it was saved reads 0%, with no reset
    /// time until a live reading brings one.
    @MainActor
    func restored(now: Date) -> AntigravityQuotaSnapshot {
        let restoredWindows = windows.map { window in
            let refilled = QuotaFreshness.hasRefilled(
                resetsAt: window.resetsAt,
                receivedAt: receivedAt,
                windowLength: window.windowLength,
                now: now
            )
            guard refilled else { return window }
            return AntigravityQuotaWindow(
                id: window.id,
                groupName: window.groupName,
                bucketName: window.bucketName,
                description: window.description,
                windowLabel: window.windowLabel,
                usedPercent: 0,
                remainingAmount: window.remainingAmount,
                durationMinutes: window.durationMinutes,
                resetsAt: nil
            )
        }
        return AntigravityQuotaSnapshot(windows: restoredWindows, credits: credits, receivedAt: receivedAt)
    }
}

/// Parses `agy usage --json` output into normalized quota windows and credits.
nonisolated enum AntigravityQuotaParser {
    private struct RawResponse: Decodable {
        let command: RawCommand?
        let quota: RawQuota?
        let groups: [RawGroup]?
        let credits: RawCredits?

        var resolvedGroups: [RawGroup]? { command?.data?.groups ?? quota?.groups ?? groups }
        var resolvedCredits: RawCredits? { command?.data?.credits ?? credits }
        var hasPayload: Bool { resolvedGroups != nil || resolvedCredits?.remainingCredits != nil }
    }

    private struct RawCommand: Decodable {
        let name: String?
        let data: RawCommandData?
    }

    private struct RawCommandData: Decodable {
        let description: String?
        let groups: [RawGroup]?
        let credits: RawCredits?
    }

    private struct RawQuota: Decodable {
        let description: String?
        let groups: [RawGroup]?
    }

    private struct RawGroup: Decodable {
        let name: String?
        let description: String?
        let buckets: [RawBucket]?
    }

    private struct RawBucket: Decodable {
        let id: String?
        let name: String?
        let description: String?
        let window: String?
        let disabled: Bool?
        let remainingFraction: Double?
        let remainingAmount: Int64?
        let resetTime: String?

        enum CodingKeys: String, CodingKey {
            case id
            case name
            case description
            case window
            case disabled
            case remainingFraction = "remaining_fraction"
            case remainingAmount = "remaining_amount"
            case resetTime = "reset_time"
        }
    }

    private struct RawCredits: Decodable {
        let remainingCredits: Int64?
        let planName: String?
        let upgradeURI: String?

        enum CodingKeys: String, CodingKey {
            case remainingCredits = "remaining_credits"
            case planName = "plan_name"
            case upgradeURI = "upgrade_uri"
        }
    }

    static func parse(data: Data) -> (windows: [AntigravityQuotaWindow], credits: AntigravityCredits?)? {
        guard let raw = decodeRawResponse(from: data) else { return nil }

        let groups = raw.resolvedGroups
        let credits: AntigravityCredits? = raw.resolvedCredits.flatMap { rawCredits in
            guard let remaining = rawCredits.remainingCredits else { return nil }
            return AntigravityCredits(
                remainingCredits: remaining,
                planName: trimmedNonEmpty(rawCredits.planName),
                upgradeURI: trimmedNonEmpty(rawCredits.upgradeURI)
            )
        }

        // Reject unrelated JSON objects that contain neither quota groups nor credits.
        guard groups != nil || credits != nil else { return nil }

        var windows: [AntigravityQuotaWindow] = []
        var seenIDs = Set<String>()

        for group in groups ?? [] {
            let groupName = trimmedNonEmpty(group.name) ?? ""
            for bucket in group.buckets ?? [] {
                if bucket.disabled == true { continue }
                guard let remainingFraction = bucket.remainingFraction, remainingFraction.isFinite else {
                    continue
                }
                let clampedRemaining = min(max(remainingFraction, 0), 1)
                let usedPercent = min(max(Int(((1.0 - clampedRemaining) * 100).rounded()), 0), 100)
                let bucketName = trimmedNonEmpty(bucket.name) ?? ""
                let description = trimmedNonEmpty(bucket.description)
                let (parsedLabel, durationMinutes) = parseWindowSpec(bucket.window)
                let windowLabel = parsedLabel
                    ?? (!bucketName.isEmpty ? bucketName : (!groupName.isEmpty ? groupName : "quota"))
                let id = trimmedNonEmpty(bucket.id) ?? "\(groupName)/\(bucketName)/\(windowLabel)"
                guard seenIDs.insert(id).inserted else { continue }

                windows.append(
                    AntigravityQuotaWindow(
                        id: id,
                        groupName: groupName,
                        bucketName: bucketName,
                        description: description,
                        windowLabel: windowLabel,
                        usedPercent: usedPercent,
                        remainingAmount: bucket.remainingAmount,
                        durationMinutes: durationMinutes,
                        resetsAt: parseResetTime(bucket.resetTime)
                    )
                )
            }
        }

        // Shorter windows first (e.g. 5h before 7d), preserving server order on ties.
        let sorted = windows.enumerated()
            .sorted { lhs, rhs in
                let lhsDuration = lhs.element.durationMinutes ?? Int.max
                let rhsDuration = rhs.element.durationMinutes ?? Int.max
                if lhsDuration != rhsDuration { return lhsDuration < rhsDuration }
                return lhs.offset < rhs.offset
            }
            .map(\.element)

        return (windows: sorted, credits: credits)
    }

    /// Parses a window spec such as `"5h"`, `"7d"`, `"24h"`, `"weekly"`, `"daily"`,
    /// or `"<N>m"` / `"<N>h"` / `"<N>d"` / `"<N>w"` into a canonical short label and duration.
    static func parseWindowSpec(_ raw: String?) -> (label: String?, durationMinutes: Int?) {
        guard let trimmed = trimmedNonEmpty(raw) else { return (nil, nil) }
        let lowered = trimmed.lowercased()

        switch lowered {
        case "weekly", "week":
            return ("7d", 10_080)
        case "daily", "day":
            return ("24h", 1_440)
        case "hourly", "hour":
            return ("1h", 60)
        default:
            break
        }

        let digits = lowered.prefix { $0.isNumber && $0.isASCII }
        let unit = lowered.dropFirst(digits.count)
            .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "-")))
        if !digits.isEmpty, let count = Int(digits), count > 0 {
            switch unit {
            case "m", "min", "mins", "minute", "minutes":
                if count == 300 { return ("5h", 300) }
                return ("\(count)m", count)
            case "h", "hr", "hrs", "hour", "hours":
                if count == 168 { return ("7d", 10_080) }
                return ("\(count)h", count * 60)
            case "d", "day", "days":
                return ("\(count)d", count * 1_440)
            case "w", "wk", "wks", "week", "weeks":
                return (count == 1 ? "7d" : "\(count)w", count * 10_080)
            default:
                break
            }
        }

        return (trimmed, nil)
    }

    private static func parseResetTime(_ raw: String?) -> Date? {
        guard let trimmed = trimmedNonEmpty(raw) else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: trimmed) { return date }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: trimmed)
    }

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    /// Extracts and decodes the usage JSON object, ignoring non-JSON preamble,
    /// trailing lines, or preceding unrelated JSON objects.
    private static func decodeRawResponse(from data: Data) -> RawResponse? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let decoder = JSONDecoder()

        if trimmed.first == "{", trimmed.last == "}",
           let raw = try? decoder.decode(RawResponse.self, from: Data(trimmed.utf8)),
           raw.hasPayload {
            return raw
        }

        var searchStart = trimmed.startIndex
        while searchStart < trimmed.endIndex,
              let openIndex = trimmed[searchStart...].firstIndex(of: "{") {
            if let closeIndex = matchingCloseBrace(in: trimmed, startingAt: openIndex) {
                let candidate = Data(trimmed[openIndex...closeIndex].utf8)
                if let raw = try? decoder.decode(RawResponse.self, from: candidate),
                   raw.hasPayload {
                    return raw
                }
                if (try? JSONSerialization.jsonObject(with: candidate)) is [String: Any] {
                    searchStart = trimmed.index(after: closeIndex)
                    continue
                }
            }
            searchStart = trimmed.index(after: openIndex)
        }
        return nil
    }

    private static func matchingCloseBrace(in text: String, startingAt start: String.Index) -> String.Index? {
        var depth = 0
        var inString = false
        var isEscaped = false
        var index = start

        while index < text.endIndex {
            let char = text[index]
            if inString {
                if isEscaped {
                    isEscaped = false
                } else if char == "\\" {
                    isEscaped = true
                } else if char == "\"" {
                    inString = false
                }
            } else {
                if char == "\"" {
                    inString = true
                } else if char == "{" {
                    depth += 1
                } else if char == "}" {
                    depth -= 1
                    if depth == 0 { return index }
                }
            }
            index = text.index(after: index)
        }
        return nil
    }
}

/// Account quota shared across Antigravity chats, persisted across launches.
@MainActor
@Observable
final class AntigravityQuotaStore {
    static let shared = AntigravityQuotaStore(defaults: QuotaPersistence.sharedDefaults())
    static let defaultsKey = "antigravityQuotaSnapshot"

    private(set) var windows: [AntigravityQuotaWindow] = []
    private(set) var credits: AntigravityCredits?
    private(set) var receivedAt: Date?

    @ObservationIgnored var onReading: ((QuotaReadingEvent) -> Void)?

    var hasDisplayableUsage: Bool { windows.contains { $0.usedPercent > 0 } }
    var visibleWindows: [AntigravityQuotaWindow] { windows.filter { $0.usedPercent > 0 } }
    /// No meter to click, so the dash opens the credits instead.
    var showsCreditsOnly: Bool { !hasDisplayableUsage && credits != nil }

    /// Nil keeps the store in memory only, which is what tests want.
    @ObservationIgnored private let defaults: UserDefaults?

    init(defaults: UserDefaults? = nil, now: Date = .now) {
        self.defaults = defaults
        guard let data = defaults?.data(forKey: Self.defaultsKey),
              let stored = try? JSONDecoder().decode(AntigravityQuotaSnapshot.self, from: data)
        else { return }
        let restored = stored.restored(now: now)
        windows = restored.windows
        credits = restored.credits
        receivedAt = restored.receivedAt
    }

    func record(windows: [AntigravityQuotaWindow], credits: AntigravityCredits?, at now: Date = .now) {
        let snapshot = AntigravityQuotaSnapshot(windows: windows, credits: credits, receivedAt: now)
        persist(snapshot)
#if DEBUG
        if realReadings != nil {
            realReadings = .some(snapshot)
            return
        }
#endif
        show(snapshot)
        onReading?(.recorded(at: now))
    }

    private func show(_ snapshot: AntigravityQuotaSnapshot?) {
        windows = snapshot?.windows ?? []
        credits = snapshot?.credits
        receivedAt = snapshot?.receivedAt
    }

    @discardableResult
    func record(jsonData: Data, at now: Date = .now) -> Bool {
        guard let parsed = AntigravityQuotaParser.parse(data: jsonData) else { return false }
        record(windows: parsed.windows, credits: parsed.credits, at: now)
        return true
    }

    func isStale(now: Date = .now) -> Bool {
        guard let receivedAt else { return false }
        return QuotaFreshness.isStale(receivedAt: receivedAt, now: now)
    }

    private func persist(_ snapshot: AntigravityQuotaSnapshot) {
        guard let defaults, let data = try? JSONEncoder().encode(snapshot) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }

#if DEBUG
    /// The readings an injection stands in for, which keep taking what `agy`
    /// reports. The inner nil means there were none yet.
    @ObservationIgnored private var realReadings: AntigravityQuotaSnapshot??

    func inject(windows: [AntigravityQuotaWindow], credits: AntigravityCredits? = nil, at now: Date = .now) {
        if realReadings == nil {
            realReadings = .some(receivedAt.map { .init(windows: self.windows, credits: self.credits, receivedAt: $0) })
        }
        show(.init(windows: windows, credits: credits, receivedAt: now))
        onReading?(.recorded(at: now))
    }

    func endInjection() {
        guard let realReadings else { return }
        show(realReadings)
        self.realReadings = nil
        onReading?(.injectionEnded)
    }

    func clear() {
        realReadings = nil
        show(nil)
        defaults?.removeObject(forKey: Self.defaultsKey)
    }
#endif
}
