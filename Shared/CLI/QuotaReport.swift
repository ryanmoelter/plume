import Foundation

/// What `plume quota` prints: the app's last reading of the account's Claude
/// quota. Nothing here is fetched for the request, so `heardAt` says how old
/// the reading is.
nonisolated struct QuotaReport: Codable, Equatable, Sendable {
    struct Window: Codable, Equatable, Sendable {
        /// 0–100.
        var percentUsed: Int
        var resetsAt: Date?
    }

    struct Credit: Codable, Equatable, Sendable {
        var usedCents: Int?
        var limitCents: Int?
        var remainingCents: Int?
        var currency: String?
        var resetsAt: Date?
        var heardAt: Date?
    }

    /// False when the app has heard nothing yet, in which case every other
    /// value is empty.
    var available: Bool
    /// When the newest reading arrived.
    var heardAt: Date?
    /// When the 5h and 7d windows arrived, which can be older than `heardAt`.
    var windowsHeardAt: Date?
    var fiveHour: Window?
    var sevenDay: Window?
    var fable: Window?
    var isUsingOverage: Bool
    var credit: Credit?

    static let empty = QuotaReport(available: false, isUsingOverage: false)

    func jsonData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    func text(now: Date = Date(), timeZone: TimeZone = .current) -> String {
        guard available, let heardAt else {
            return "No Claude quota reading yet: Plume has not heard from Claude since it launched."
        }
        let windowsHeardAt = windowsHeardAt ?? heardAt
        var lines = ["Claude quota, windows last heard \(Self.duration(now.timeIntervalSince(windowsHeardAt))) ago"]
        for (label, window) in [("5h", fiveHour), ("7d", sevenDay), ("Fable 7d", fable)] {
            guard let window else { continue }
            lines.append("\(label): \(window.percentUsed)% used\(Self.resetSuffix(window.resetsAt, now: now, timeZone: timeZone))")
        }
        if isUsingOverage { lines.append("Using overage: yes") }
        if let credit, credit.usedCents != nil || credit.limitCents != nil {
            lines.append(Self.creditLine(credit, now: now, timeZone: timeZone))
        }
        return lines.joined(separator: "\n")
    }

    private static func creditLine(_ credit: Credit, now: Date, timeZone: TimeZone) -> String {
        let code = credit.currency?.uppercased() ?? "USD"
        let style = Decimal.FormatStyle.Currency(code: code, locale: Locale(identifier: "en_US"))
        let digits = Self.minorUnitDigits(currency: code)
        func money(_ minorUnits: Int) -> String {
            (Decimal(minorUnits) / pow(Decimal(10), digits)).formatted(style)
        }
        var line = "Usage credits:"
        switch (credit.usedCents, credit.limitCents) {
        case let (used?, limit?): line += " \(money(used)) of \(money(limit)) used"
        case let (used?, nil): line += " \(money(used)) used"
        case let (nil, limit?): line += " limit \(money(limit))"
        case (nil, nil): break
        }
        if let remaining = credit.remainingCents { line += ", \(money(remaining)) left" }
        line += resetSuffix(credit.resetsAt, now: now, timeZone: timeZone)
        if let heardAt = credit.heardAt { line += " (heard \(duration(now.timeIntervalSince(heardAt))) ago)" }
        return line
    }

    /// ISO 4217's minor-unit exponent: 2 for USD, 0 for JPY.
    private static func minorUnitDigits(currency: String) -> Int {
        let probe = NumberFormatter()
        probe.locale = Locale(identifier: "en_US_POSIX")
        probe.numberStyle = .currencyISOCode
        probe.currencyCode = currency
        return probe.maximumFractionDigits
    }

    private static func resetSuffix(_ resetsAt: Date?, now: Date, timeZone: TimeZone) -> String {
        guard let resetsAt else { return "" }
        guard resetsAt > now else { return ", reset time has passed" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "EEE h:mm a"
        return ", resets in \(duration(resetsAt.timeIntervalSince(now))) (\(formatter.string(from: resetsAt)))"
    }

    /// The two largest whole units: `2h 15m`, `3d 4h`, `5m`.
    static func duration(_ seconds: TimeInterval) -> String {
        let minutes = max(Int(seconds / 60), 0)
        if minutes < 1 { return "under a minute" }
        let (days, hours, mins) = (minutes / 1440, minutes % 1440 / 60, minutes % 60)
        if days > 0 { return hours > 0 ? "\(days)d \(hours)h" : "\(days)d" }
        if hours > 0 { return mins > 0 ? "\(hours)h \(mins)m" : "\(hours)h" }
        return "\(mins)m"
    }
}
