import Foundation
import Testing

@testable import Plume

@MainActor
struct QuotaSuggestionTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func window(_ used: Int, _ elapsed: Int, resetsIn: TimeInterval = 3600) -> QuotaReport.Window {
        .init(label: "5h", percentUsed: used, resetsAt: now.addingTimeInterval(resetsIn), percentElapsed: elapsed)
    }

    private func report(_ claude: QuotaReport.Window, _ codex: QuotaReport.Window) -> QuotaReport {
        .init(available: true, heardAt: now, fiveHour: claude, isUsingOverage: false, claudeInstalled: true,
              codex: .init(available: true, heardAt: now, windows: [codex]))
    }

    private func evaluate(_ report: QuotaReport) -> QuotaSuggestion {
        QuotaSuggestion.evaluate(report, now: now)
    }

    @Test func comparesSmoothedRatiosThenSignedDifference() {
        let example = evaluate(report(window(30, 20), window(9, 3)))
        #expect(example.provider == "claude")
        #expect(example.line == "Recommendation: Use Claude for new work.")
        #expect(evaluate(report(window(90, 30), window(9, 3))).provider == "codex")
        #expect(evaluate(report(window(15, 5), window(35, 15))).provider == "claude")
        #expect(evaluate(report(window(5, 15), window(15, 35))).provider == "codex")
        #expect(evaluate(report(window(0, 10), window(4, 10))).provider == nil)
        #expect(evaluate(report(window(5, 10), window(4, 10))).provider == "codex")
    }

    @Test func fableAloneCannotEstablishAccountCapacity() {
        var value = report(window(0, 50), window(90, 30))
        value.fable = value.fiveHour
        value.fiveHour = nil
        #expect(evaluate(value).provider == "codex")
        #expect(evaluate(value).reason.contains("no account-wide reading"))
        value.isUsingOverage = true
        #expect(evaluate(value).reason.contains("overage"))
    }

    @Test func normalizedGapMatchesTheTiebreaker() {
        let tied = evaluate(report(window(4, 0), window(5, 5)))
        #expect(tied.provider == nil)
        #expect(tied.reason.contains("equal room"))
        #expect(tied.pace["claude"]?.percentUsed == 4)
        #expect(evaluate(report(window(2, 1), window(5, 5))).provider == "claude")
    }

    @Test func reportsAntigravityPaceWithoutRecommendingIt() throws {
        var value = report(window(30, 20), window(9, 3))
        value.antigravity = .init(available: true, heardAt: now, windows: [window(5, 50)])
        let result = evaluate(value)
        #expect(result.provider == "claude")
        #expect(result.pace["antigravity"]?.percentUsed == 5)
        #expect(result.pace["antigravity"]?.percentElapsed == 50)
        #expect(result.pace["claude"]?.percentUsed == 30)
        let encoded = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
        #expect(!encoded.contains("score"))
        #expect(!encoded.contains("point"))
        value.antigravity?.windows = [window(100, 80)]
        #expect(evaluate(value).pace["antigravity"]?.status == "full")
        #expect(evaluate(value).pace["antigravity"]?.percentUsed == 100)
        #expect(evaluate(value).pace["antigravity"]?.percentElapsed == 80)
        value.antigravity?.windows = []
        #expect(evaluate(value).pace["antigravity"]?.status == "unknown")
    }

    @Test func worstWindowIncludesModelLimits() {
        var value = report(window(10, 10), window(15, 10))
        value.fable = window(30, 10)
        #expect(evaluate(value).provider == "codex")
        #expect(evaluate(value).pace["claude"]?.window == "Fable 7d")
        var model = window(40, 10)
        model.label = "Model\n7d"
        value.codex?.windows.append(model)
        #expect(evaluate(value).provider == "claude")
        #expect(evaluate(value).pace["codex"]?.window == "Model 7d")
    }

    @Test func resetPreferenceRespectsTheOtherWindow() {
        var short = window(94, 92, resetsIn: 1440)
        short.windowLength = 18000
        var value = report(short, window(30, 40))
        value.sevenDay = window(15, 50)
        #expect(evaluate(value).line == "Recommendation: Use Claude for new work. Its 5h quota resets soon.")
        value.sevenDay = window(35, 50)
        #expect(evaluate(value).reason == "Its 5h quota resets soon.")
        value.sevenDay = window(80, 30)
        #expect(evaluate(value).provider == "codex")
        value.sevenDay = nil
        value.codex?.windows = [window(20, 40)]
        #expect(evaluate(value).provider == "codex")
        value.fiveHour = window(94, 95, resetsIn: 900)
        value.fiveHour?.windowLength = 18000
        #expect(evaluate(value).provider == "claude")
    }

    @Test func resetThresholdUsesTheExactDurationAndCapsLongWindows() {
        for (length, threshold) in [(18000.0, 1800.0), (604800.0, 3600.0)] {
            var reading = window(90, length == 18000 ? 90 : 99, resetsIn: threshold)
            reading.windowLength = length
            #expect(reading.resetFractionRemaining(now: now) == 1)
            #expect(reading.resetFractionRemaining(now: now.addingTimeInterval(-1)) == nil)
            #expect(reading.resetFractionRemaining(now: now.addingTimeInterval(threshold)) == nil)
        }
    }

    @Test func fullThresholdAndResetGrace() {
        let alternative = window(90, 5)
        for used in [95, 99] {
            #expect(evaluate(report(window(used, 99, resetsIn: 301), alternative)).provider == "codex")
            #expect(evaluate(report(window(used, 99, resetsIn: 300), alternative)).provider == "claude")
        }
        #expect(evaluate(report(window(94, 99), alternative)).provider == "claude")
        #expect(evaluate(report(window(100, 99, resetsIn: 1), alternative)).provider == "codex")
        var full = report(window(95, 10), window(100, 99))
        full.fiveHour?.percentElapsed = nil
        full.sevenDay = window(5, 5)
        full.sevenDay?.isStale = true
        #expect(evaluate(full).provider == nil)
        #expect(evaluate(full).reason.contains("Claude 5h quota is nearly full"))
        full.isUsingOverage = true
        #expect(evaluate(full).reason.contains("overage"))
    }

    @Test func missingStaleAndInvalidWindowsNeverImproveRank() {
        var value = report(window(4, 30), window(30, 20))
        value.windowsHeardAt = now.addingTimeInterval(-1800)
        #expect(evaluate(value).provider == "claude")
        value.windowsHeardAt = now.addingTimeInterval(-1801)
        #expect(evaluate(value).provider == "codex")
        value.windowsHeardAt = nil
        value.isStale = true
        #expect(evaluate(value).provider == "codex")
        value.isStale = false
        value.sevenDay = window(0, 10)
        value.sevenDay?.isStale = true
        #expect(evaluate(value).provider == "codex")
        value.sevenDay = nil
        value.heardAt = nil
        #expect(evaluate(value).provider == "codex")
        value.heardAt = now
        for invalid in [window(0, 0, resetsIn: 0), window(-1, 1), window(0, 101)] {
            value.fiveHour = invalid
            #expect(evaluate(value).provider == "codex")
        }
        value.fiveHour = window(0, 0)
        value.fiveHour?.percentElapsed = nil
        #expect(evaluate(value).reason.contains("elapsed time"))
    }

    @Test func distinguishesUninstalledFromMissingAndIgnoresAntigravity() {
        var value = report(window(0, 40), window(0, 40))
        value.antigravity = value.codex
        value.codex = nil
        value.claudeInstalled = false
        #expect(evaluate(value).provider == nil)
        #expect(evaluate(value).reason.contains("Codex is not installed"))
        value.codex = .init(available: false, windows: [])
        #expect(evaluate(value).reason.contains("Codex quota is unknown"))
        value.claudeInstalled = true
        #expect(evaluate(value).provider == "claude")
    }
}
