import SwiftUI

/// Antigravity account quota windows using the shared meter styling while
/// retaining group/bucket identity and an optional credits summary.
struct AntigravityQuotaStrip: View, ThemedView {
    @Environment(\.theme) var theme
    @State private var showingDetails = false
    @State private var clock = QuotaStore.shared

    enum Layout { case wide, stacked }
    let windows: [AntigravityQuotaWindow]
    var credits: AntigravityCredits? = nil
    var receivedAt: Date? = nil
    var layout: Layout = .wide
    var sidebar = false
    /// False inside a control that opens its own popover for every meter.
    var isInteractive = true
    var alertTab: TaskTab?

    private var visibleWindows: [AntigravityQuotaWindow] { windows.filter { $0.usedPercent > 0 } }
    private var isStale: Bool {
        guard let receivedAt else { return false }
        return QuotaFreshness.isStale(receivedAt: receivedAt, now: clock.now)
    }

    var body: some View {
        if isInteractive {
            interactiveBody
        } else {
            meters
                .font(typography.caption.font)
                .onAppear { clock.startTicking() }
        }
    }

    private var meters: some View {
        Group {
            switch layout {
            case .wide:
                HStack(alignment: .top, spacing: dimensions.statuslineSegmentSpacing) {
                    ForEach(visibleWindows) { window in meter(window, showsReading: true).transition(.opacity) }
                }
                .fixedSize()
            case .stacked:
                VStack(alignment: .leading, spacing: dimensions.statuslineStackedBarSpacing) {
                    ForEach(visibleWindows) { window in meter(window, showsReading: false).transition(.opacity) }
                }
                .frame(minHeight: 22)
            }
        }
        .contentShape(Rectangle())
        .animation(QuotaTransition.animation, value: visibleWindows.map(\.id))
    }

    private var interactiveBody: some View {
        let summaries = visibleWindows.map(summary)
        return Button { showingDetails = true } label: {
            meters
        }
        .buttonStyle(.plain)
        .font(typography.caption.font)
        .help(tooltip(summaries: summaries))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Antigravity account quota")
        .accessibilityValue(accessibilityValue(summaries: summaries))
        .plumeID(sidebar ? "sidebar.antigravity-quota" : "statusline.antigravity-quota")
        .onAppear { clock.startTicking() }
        .popover(isPresented: $showingDetails) {
            AntigravityQuotaPopover(summaries: summaries, credits: credits, alertTab: alertTab)
                .environment(\.theme, theme)
        }
    }

    private func meter(_ window: AntigravityQuotaWindow, showsReading: Bool) -> some View {
        let short = (window.durationMinutes ?? .max) <= 300
        let width = sidebar
            ? (short ? StatuslineMeterWidth.sidebarShortQuota : StatuslineMeterWidth.sidebarQuota)
            : (short ? StatuslineMeterWidth.shortQuota : StatuslineMeterWidth.quota)
        let pacing = window.windowLength.flatMap {
            QuotaFreshness.pacing(resetsAt: window.resetsAt, now: clock.now, window: $0)
        }
        return StackedMeter(
            reading: "\(QuotaFreshness.resetLabel(resetsAt: window.resetsAt, now: clock.now, fallback: window.windowLabel)) \(window.usedPercent)%",
            fraction: StatuslineMeterMath.fraction(percent: Double(window.usedPercent)),
            barWidth: width,
            attention: StatuslineAttention.quotaAttention(percent: Double(window.usedPercent), pacing: pacing),
            showsReading: showsReading,
            pacing: pacing,
            readingAlignment: sidebar ? .leading : .center,
            isStale: isStale
        )
        .help(summary(window).text)
    }

    private func summary(_ window: AntigravityQuotaWindow) -> QuotaWindowSummary {
        Self.summary(window, receivedAt: receivedAt, now: clock.now)
    }

    private func tooltip(summaries: [QuotaWindowSummary]) -> String {
        var text = QuotaDescription.tooltip(summaries)
        if let creditsLine = AntigravityCreditsFormat.summaryLine(credits) {
            text = text.isEmpty ? creditsLine : "\(text)\n\(creditsLine)"
        }
        return text
    }

    private func accessibilityValue(summaries: [QuotaWindowSummary]) -> String {
        var lines = summaries.flatMap(\.lines)
        if let creditsLine = AntigravityCreditsFormat.summaryLine(credits) {
            lines.append(creditsLine)
        }
        return lines.joined(separator: "; ")
    }

    static func summary(_ window: AntigravityQuotaWindow, receivedAt: Date?, now: Date) -> QuotaWindowSummary {
        QuotaDescription.summary(
            provider: "Antigravity",
            timeframe: window.timeframe,
            utilization: window.utilization,
            resetsAt: window.resetsAt,
            windowLength: window.windowLength,
            receivedAt: receivedAt,
            now: now
        )
    }
}

/// The dash a quota row shows with no meter in use, clickable when the
/// reading carries credits.
struct AntigravityCreditsDash: View, ThemedView {
    @Environment(\.theme) var theme
    @State private var showingDetails = false

    let credits: AntigravityCredits
    var sidebar = false
    var alertTab: TaskTab?

    var body: some View {
        Button(action: showDetails) {
            Text("\u{2014}")
                .foregroundStyle(colors.foreground.opacity(colors.emphasis[.secondary]))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .font(typography.caption.font)
        .help(AntigravityCreditsFormat.summaryLine(credits) ?? "")
        .accessibilityLabel("Antigravity credits")
        .accessibilityValue(AntigravityCreditsFormat.summaryLine(credits) ?? "")
        .popover(isPresented: $showingDetails) {
            AntigravityQuotaPopover(summaries: [], credits: credits, alertTab: alertTab)
                .environment(\.theme, theme)
                .plumeID(
                    sidebar ? "sidebar.antigravity-credits-popover" : "statusline.antigravity-credits-popover",
                    value: [AntigravityCreditsFormat.summaryLine(credits), credits.upgradeURI]
                        .compactMap { $0 }
                        .joined(separator: "\n")
                )
        }
        .plumeID(
            sidebar ? "sidebar.antigravity-credits" : "statusline.antigravity-credits",
            value: AntigravityCreditsFormat.summaryLine(credits) ?? "",
            invoke: showDetails
        )
    }

    private func showDetails() {
        showingDetails = true
    }
}

/// Shared formatting for Antigravity credit & plan metadata.
enum AntigravityCreditsFormat {
    static func summaryLine(_ credits: AntigravityCredits?) -> String? {
        guard let credits else { return nil }
        let remaining = "\(credits.remainingCredits.formatted()) credits remaining"
        if let plan = credits.planName, !plan.isEmpty {
            return "\(plan): \(remaining)"
        }
        return remaining
    }
}

/// Click-through popover for `AntigravityQuotaStrip`.
struct AntigravityQuotaPopover: View, ThemedView {
    @Environment(\.theme) var theme

    let summaries: [QuotaWindowSummary]
    var credits: AntigravityCredits? = nil
    var alertTab: TaskTab?

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            ForEach(Array(summaries.enumerated()), id: \.offset) { index, summary in
                if index > 0 { Divider() }
                QuotaSummarySection(summary: summary)
            }
            if let credits {
                if !summaries.isEmpty { Divider() }
                AntigravityCreditsSection(credits: credits)
            }
            if let alertTab {
                Divider()
                QuotaAlertToggle(tab: alertTab)
            }
        }
        .usagePopoverStyle(typography: typography)
    }
}

/// Credits and plan section shared by `AntigravityQuotaPopover` and `StatuslineUsagePopover`.
struct AntigravityCreditsSection: View, ThemedView {
    @Environment(\.theme) var theme

    let credits: AntigravityCredits

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xxxs) {
            Text("Credits").font(.headline)
            if let plan = credits.planName, !plan.isEmpty {
                Text("Plan: ") + Text(plan).bold()
            }
            Text("\(credits.remainingCredits.formatted())").bold() + Text(" remaining")
            if let upgrade = credits.upgradeURI.flatMap(URL.init(string:)) {
                Link("Upgrade plan", destination: upgrade)
                    .plumeID("antigravity.credits-upgrade", value: upgrade.absoluteString)
            }
        }
    }
}
