import Foundation

nonisolated struct QuotaReport: Codable, Equatable, Sendable {
    struct Window: Codable, Equatable, Sendable {
        var label: String?
        var percentUsed: Int
        var resetsAt: Date?
        var percentElapsed: Int?
        var heardAt: Date?
        var isStale: Bool?
    }

    struct Provider: Codable, Equatable, Sendable {
        var available: Bool
        var heardAt: Date?
        var isStale: Bool?
        var windows: [Window]
        var remainingCredits: Int64?
    }

    struct Credit: Codable, Equatable, Sendable {
        var usedCents: Int?
        var limitCents: Int?
        var remainingCents: Int?
        var currency: String?
        var resetsAt: Date?
        var heardAt: Date?
        var isStale: Bool?
    }

    // Older tools decode Claude directly from the top level.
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
    var claudeInstalled: Bool?
    var isStale: Bool?
    var codex: Provider?
    var antigravity: Provider?

    static let empty = QuotaReport(available: false, isUsingOverage: false)

    func jsonData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    func text(now: Date = Date(), timeZone: TimeZone = .current) -> String {
        var sections: [String] = []
        if claudeInstalled != false {
            sections.append(claudeText(now: now, timeZone: timeZone))
        }
        for (name, provider) in [("Codex", codex), ("Antigravity", antigravity)] {
            guard let provider else { continue }
            guard provider.available else {
                sections.append("No \(name) quota reading yet.")
                continue
            }
            var header = "\(name) quota"
            if let date = provider.heardAt {
                header += ", last heard \(Self.age(date, stale: provider.isStale, now: now))"
            }
            var lines = [header]
            for window in provider.windows {
                lines.append(Self.windowLine(window, label: window.label ?? name, heardAt: provider.heardAt, now: now, timeZone: timeZone))
            }
            if let credits = provider.remainingCredits { lines.append("Credits remaining: \(credits)") }
            sections.append(lines.joined(separator: "\n"))
        }
        return sections.isEmpty ? "No provider CLIs installed." : sections.joined(separator: "\n\n")
    }

    private func claudeText(now: Date, timeZone: TimeZone) -> String {
        guard available, let heardAt else { return "No Claude quota reading yet." }
        let date = windowsHeardAt ?? heardAt
        let subject = fiveHour == nil && sevenDay == nil ? "last heard" : "windows last heard"
        var lines = ["Claude quota, \(subject) \(Self.age(date, stale: isStale, now: now))"]
        for (label, window) in [("5h", fiveHour), ("7d", sevenDay), ("Fable 7d", fable)] {
            guard let window else { continue }
            lines.append(Self.windowLine(window, label: label, heardAt: date, now: now, timeZone: timeZone))
        }
        if isUsingOverage { lines.append("Using overage: yes") }
        if let credit, credit.usedCents != nil || credit.limitCents != nil {
            lines.append(Self.creditLine(credit, now: now, timeZone: timeZone))
        }
        return lines.joined(separator: "\n")
    }

    private static func age(_ date: Date, stale: Bool?, now: Date) -> String {
        duration(now.timeIntervalSince(date)) + " ago" + (stale == true ? " (stale)" : "")
    }

    private static func windowLine(_ window: Window, label: String, heardAt: Date?, now: Date, timeZone: TimeZone) -> String {
        var line = "\(label): \(window.percentUsed)% used"
        if let elapsed = window.percentElapsed { line += ", \(elapsed)% elapsed" }
        line += resetSuffix(window.resetsAt, now: now, timeZone: timeZone)
        if let date = window.heardAt, date != heardAt {
            line += ", heard \(age(date, stale: window.isStale, now: now))"
        }
        return line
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
        if let heardAt = credit.heardAt {
            let stale = credit.isStale == true ? ", stale" : ""
            line += " (heard \(duration(now.timeIntervalSince(heardAt))) ago\(stale))"
        } else if credit.isStale == true {
            line += " (stale)"
        }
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

    static func resetSuffix(_ resetsAt: Date?, now: Date, timeZone: TimeZone) -> String {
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
