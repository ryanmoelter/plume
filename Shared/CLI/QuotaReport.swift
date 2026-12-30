import Foundation

nonisolated struct QuotaReport: Codable, Equatable, Sendable {
    struct Window: Codable, Equatable, Sendable {
        var label: String?
        var percentUsed: Int
        var resetsAt: Date?
        var percentElapsed: Int?
        var heardAt: Date?
        var isStale: Bool?
        var windowLength: TimeInterval?
        var nearlyFull: Bool?
        var resetsSoon: Bool?

        var isNearlyFull: Bool { (95..<100).contains(percentUsed) }

        func resetFractionRemaining(now: Date) -> Double? {
            guard let resetsAt, resetsAt > now, let percentElapsed, (90...100).contains(percentElapsed) else { return nil }
            let remaining = resetsAt.timeIntervalSince(now)
            guard remaining <= 3600 else { return nil }
            if let windowLength, windowLength > 0 {
                let interval = min(windowLength / 10, 3600)
                return remaining <= interval ? remaining / interval : nil
            }
            // Older apps send only a rounded percentage and a reset date.
            return max(Double(100 - percentElapsed) / 10, remaining / 3600)
        }

        func isFresh(date: Date?, stale: Bool?, now: Date) -> Bool {
            guard isStale != true, heardAt != nil || stale != true, let heard = heardAt ?? date else { return false }
            return (0...1800).contains(now.timeIntervalSince(heard))
        }

        func annotated(date: Date?, stale: Bool?, now: Date) -> Self {
            var copy = self
            let current = isFresh(date: date, stale: stale, now: now) && (resetsAt.map { $0 > now } ?? false)
            copy.nearlyFull = current && isNearlyFull
            copy.resetsSoon = current && resetFractionRemaining(now: now) != nil
            return copy
        }
    }

    struct Provider: Codable, Equatable, Sendable {
        var available: Bool
        var heardAt: Date?
        var isStale: Bool?
        var windows: [Window]
        var remainingCredits: Int64?

        mutating func annotate(now: Date) {
            windows = windows.map { $0.annotated(date: heardAt, stale: isStale, now: now) }
        }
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
    var claudeLimitHit: Bool?
    var claudeWindowMissing: Bool?
    var isStale: Bool?
    var codex: Provider?
    var antigravity: Provider?
    var suggestion: QuotaSuggestion?

    static let empty = QuotaReport(available: false, isUsingOverage: false)

    func jsonData(now: Date = Date()) throws -> Data {
        var report = annotated(now: now)
        report.suggestion = QuotaSuggestion.evaluate(self, now: now)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(report)
    }

    private func annotated(now: Date) -> Self {
        var report = self
        let date = windowsHeardAt ?? heardAt
        report.fiveHour = fiveHour?.annotated(date: date, stale: isStale, now: now)
        report.sevenDay = sevenDay?.annotated(date: date, stale: isStale, now: now)
        report.fable = fable?.annotated(date: date, stale: isStale, now: now)
        report.codex?.annotate(now: now)
        report.antigravity?.annotate(now: now)
        return report
    }

    func text(now: Date = Date(), timeZone: TimeZone = .current) -> String {
        let report = annotated(now: now)
        var sections: [String] = []
        if claudeInstalled != false {
            var lines = ["Claude:"]
            if !available { lines.append("Quota unknown (no reading).") }
            for (label, window) in [("5h", report.fiveHour), ("7d", report.sevenDay), ("Fable 7d", report.fable)] {
                guard let window else { continue }
                lines.append(Self.windowLine(window, label: label, date: windowsHeardAt ?? heardAt,
                                             stale: isStale, now: now, timeZone: timeZone))
            }
            if isUsingOverage { lines.append("Using overage: yes") }
            if let credit, credit.usedCents != nil || credit.limitCents != nil {
                lines.append(Self.creditLine(credit, now: now, timeZone: timeZone))
            }
            sections.append(lines.joined(separator: "\n"))
        }
        for (name, provider) in [("Codex", report.codex), ("Antigravity", report.antigravity)] {
            guard let provider else { continue }
            var lines = [name == "Antigravity" ? "Antigravity (beta, not recommended yet):" : "Codex:"]
            if !provider.available { lines.append("Quota unknown (no reading).") }
            for window in provider.windows {
                lines.append(Self.windowLine(window, label: window.label ?? name, date: provider.heardAt,
                                             stale: provider.isStale, now: now, timeZone: timeZone))
            }
            if let credits = provider.remainingCredits { lines.append("Credits remaining: \(credits)") }
            sections.append(lines.joined(separator: "\n"))
        }
        if sections.isEmpty { sections.append("No provider CLIs installed.") }
        sections.append(QuotaSuggestion.evaluate(self, now: now).line)
        return sections.joined(separator: "\n\n")
    }

    private static func windowLine(_ window: Window, label: String, date: Date?, stale: Bool?,
                                   now: Date, timeZone: TimeZone) -> String {
        let name = label.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        var line = "\(name): \(window.percentUsed)% used"
        if window.nearlyFull == true { line += " (nearly full)" }
        if window.percentUsed == 100 { line += " (full)" }
        if let elapsed = window.percentElapsed { line += ", \(elapsed)% elapsed" }
        if window.resetsSoon == true { line += " (resets soon)" }
        line += resetSuffix(window.resetsAt, now: now, timeZone: timeZone, relative: false)
        if !window.isFresh(date: date, stale: stale, now: now) {
            if let heard = window.heardAt ?? date, heard <= now {
                line += ", heard \(duration(now.timeIntervalSince(heard))) ago (stale)"
            } else {
                line += " (unknown)"
            }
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
        line += resetSuffix(credit.resetsAt, now: now, timeZone: timeZone, relative: false)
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

    static func resetSuffix(_ resetsAt: Date?, now: Date, timeZone: TimeZone, relative: Bool = true) -> String {
        guard let resetsAt else { return "" }
        guard resetsAt > now else { return ", reset time has passed" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        if relative {
            formatter.dateFormat = "EEE h:mm a"
            return ", resets in \(duration(resetsAt.timeIntervalSince(now))) (\(formatter.string(from: resetsAt)))"
        }
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return ", resets \(formatter.string(from: resetsAt))"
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
