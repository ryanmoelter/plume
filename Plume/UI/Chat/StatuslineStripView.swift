import SwiftUI
import Foundation

/// The statusline strip's meters: context-window use, 5h/7d quota and session
/// cost — a native equivalent of `~/.scripts/.claude/statusline.sh`.
///
/// Context and cost are plain parameters, per session. Quota is not: it
/// belongs to the account, so it comes from `QuotaStore.shared` and reads the
/// same in every chat. `contextMaxTokens` may be a measured value or the
/// model's assumed window — the label makes no distinction, by design. Cost
/// only reaches a headless session, so that segment renders only when the
/// stream has pushed it.
///
/// Each meter stacks its reading over its bar. Side by side the two ran the
/// full width of the panel for what is a percentage; stacked, the bar can be
/// no wider than the number above it.
///
/// The strip hugs its content: `ChatTabView.statuslineFooter` puts the
/// workspace group on the row's leading edge and Remote Control on its
/// trailing one, so the whole row reads left to right as where this runs,
/// then what it has spent.
///
/// Which of the two layouts to draw is the caller's decision, not this
/// view's: `ChatTabView.statuslineFooter` runs one `ViewThatFits` over the
/// whole row, so the branch name and the meters give way in a single
/// ordering rather than shrinking against each other.
///
/// What a message will do next — permission mode, model, effort — lives in
/// `ChatComposer` instead: those describe the *next* turn, not the session as
/// a whole, and reading them at the point of sending is more useful than
/// reading them above the transcript. Both rows share the segment styling
/// `ComposerControlsRow.swift` defines (`ComposerSegmentLabel`,
/// `StatuslineColors`).
struct StatuslineStripView: View, ThemedView {
    @Environment(\.theme) var theme

    let layout: StatuslineStripLayout
    let provider: AgentProviderKind
    /// The Fable and credit glyphs, under the sidebar row's rules for when
    /// they show. The last stage of `StatuslineStage` drops them.
    let showsQuotaGlyphs: Bool

    // Transcript-derived, so available on either transport.
    let contextUsedTokens: Int?
    let contextMaxTokens: Int?

    // Stream-derived, headless only — nil segments are simply omitted.
    let sessionCostUSD: Double?

    /// Drawn only by the stacked layout, which gathers every bar into one
    /// control; the wide layout leaves Codex quota to `CodexQuotaStrip`.
    let codexWindows: [CodexQuotaWindow]

    /// Drawn only by the stacked layout; the wide layout leaves Antigravity
    /// quota to `AntigravityQuotaStrip`.
    let antigravityWindows: [AntigravityQuotaWindow]
    let antigravityCredits: AntigravityCredits?

    /// Supplies the context breakdown in the context popovers. Nil
    /// on every tab but a headless Claude one.
    let headlessSession: HeadlessSession?
    let compact: CompactAction?
    /// The tab whose agent the quota popovers can alert, or nil to offer none.
    let alertTab: TaskTab?

    @State private var showingUsage = false
    @State private var showingContext = false

    /// Account-wide, so it comes from the shared store rather than from the
    /// session this strip belongs to: a chat that has not taken a turn in an
    /// hour still shows what the account heard a moment ago.
    @State private var quota: QuotaStore
    @State private var settings: AppSettings
    @State private var poller: ClaudeUsagePoller

    init(
        layout: StatuslineStripLayout = .wide,
        provider: AgentProviderKind = .claudeCode,
        showsQuotaGlyphs: Bool = true,
        contextUsedTokens: Int? = nil,
        contextMaxTokens: Int? = nil,
        sessionCostUSD: Double? = nil,
        codexWindows: [CodexQuotaWindow] = [],
        antigravityWindows: [AntigravityQuotaWindow] = [],
        antigravityCredits: AntigravityCredits? = nil,
        headlessSession: HeadlessSession? = nil,
        compact: CompactAction? = nil,
        alertTab: TaskTab? = nil,
        quota: QuotaStore = .shared,
        settings: AppSettings = .shared,
        poller: ClaudeUsagePoller = .shared
    ) {
        self.layout = layout
        self.provider = provider
        self.showsQuotaGlyphs = showsQuotaGlyphs
        _quota = State(initialValue: quota)
        _settings = State(initialValue: settings)
        _poller = State(initialValue: poller)
        self.contextUsedTokens = contextUsedTokens
        self.contextMaxTokens = contextMaxTokens
        self.sessionCostUSD = sessionCostUSD
        self.codexWindows = codexWindows
        self.antigravityWindows = antigravityWindows
        self.antigravityCredits = antigravityCredits
        self.headlessSession = headlessSession
        self.compact = compact
        self.alertTab = alertTab
    }

    var body: some View {
        Group {
            switch layout {
            case .wide: wideLayout
            case .stacked: stackedLayout
            }
        }
        .font(typography.caption.font)
        .onAppear { quota.startTicking() }
    }

    private var rateLimit: RateLimitInfo? { provider == .claudeCode ? quota.snapshot?.rateLimit : nil }

    /// Drives the appear/disappear transition on each meter, which is now a
    /// question of whether the window exists at all — a Claude quota at 0%
    /// still renders, only a missing window does not.
    private var quotaPresence: [Bool] {
        [rateLimit?.fiveHour != nil, rateLimit?.sevenDay != nil]
    }

    private var isStale: Bool {
        guard let snapshot = quota.snapshot else { return false }
        return QuotaFreshness.isStale(receivedAt: snapshot.receivedAt, now: quota.now)
    }

    private var receivedAt: Date? { quota.snapshot?.receivedAt }

    private var extras: SidebarQuotaExtras? {
        guard provider == .claudeCode else { return nil }
        return SidebarQuotaExtras(
            snapshot: quota.snapshot, alwaysShows: settings.alwaysShowsCreditAndFableQuota,
            readsUsage: settings.readsClaudeUsage, now: quota.now
        )
    }

    private var extrasPresence: [Bool] { [extras?.showsFable ?? false, extras?.showsCredit ?? false] }

    @ViewBuilder
    private var quotaGlyphs: some View {
        if showsQuotaGlyphs, let extras {
            ClaudeQuotaGlyphs(
                snapshot: quota.snapshot,
                extras: extras,
                now: quota.now,
                isChecking: poller.status == .checking,
                ids: .statusline,
                alertTab: alertTab
            )
        }
    }

    // MARK: - Layouts

    private var wideLayout: some View {
        // Top-aligned: a meter's reading is its first line, so the meters line
        // up along it whether or not a bar follows. The cost opts back out.
        HStack(alignment: .top, spacing: dimensions.statuslineSegmentSpacing) {
            contextSegment(showsReading: true, isInteractive: true)
            if let fiveHour = rateLimit?.fiveHour {
                StatuslineMeterSegment(
                    label: "5h",
                    utilization: fiveHour.utilization,
                    resetsAt: fiveHour.resetsAt,
                    now: quota.now,
                    isStale: isStale,
                    receivedAt: receivedAt,
                    barWidth: StatuslineMeterWidth.shortQuota,
                    windowLength: QuotaWindowLength.fiveHour,
                    promotion: quota.promotion?.presentation(window: fiveHour, length: QuotaWindowLength.fiveHour, now: quota.now),
                    meterID: AccessibilityID.statuslineFiveHourMeter,
                    alertTab: alertTab
                )
                .transition(.opacity)
            }
            if let sevenDay = rateLimit?.sevenDay {
                StatuslineMeterSegment(
                    label: "7d",
                    utilization: sevenDay.utilization,
                    resetsAt: sevenDay.resetsAt,
                    now: quota.now,
                    isStale: isStale,
                    receivedAt: receivedAt,
                    barWidth: StatuslineMeterWidth.quota,
                    windowLength: QuotaWindowLength.sevenDay,
                    promotion: quota.promotion?.presentation(window: sevenDay, length: QuotaWindowLength.sevenDay, now: quota.now),
                    meterID: AccessibilityID.statuslineSevenDayMeter,
                    alertTab: alertTab
                )
                .transition(.opacity)
            }
            quotaGlyphs
                .frame(maxHeight: .infinity)
            if let sessionCostUSD {
                costSegment(sessionCostUSD)
                    .plumeID(AccessibilityID.statuslineCost)
            }
        }
        .fixedSize()
        .animation(QuotaTransition.animation, value: quotaPresence)
        .animation(QuotaTransition.animation, value: extrasPresence)
    }

    /// Bars only, stacked top to bottom instead of side by side, and no cost
    /// — what the row falls back to once `wideLayout` no longer fits.
    /// `statuslineStackedBarSpacing` keeps the three bars within the height
    /// one reading-over-bar meter already takes.
    ///
    /// Bars this small are too close together to click apart, so the whole
    /// stack is one control, opening every reading at once.
    ///
    /// The glyphs sit beside the stack, each its own control, since they are
    /// big enough to click apart.
    private var stackedLayout: some View {
        HStack(alignment: .center, spacing: dimensions.statuslineTrailingGap) {
            stackedBars
            quotaGlyphs
        }
        .animation(QuotaTransition.animation, value: extrasPresence)
    }

    private var stackedBars: some View {
        Button {
            showingUsage = true
        } label: {
            HStack(alignment: .top, spacing: dimensions.statuslineTrailingGap) {
                VStack(alignment: .leading, spacing: dimensions.statuslineStackedBarSpacing) {
                    contextSegment(showsReading: false, isInteractive: false)
                    if let fiveHour = rateLimit?.fiveHour {
                        StatuslineMeterSegment(
                            label: "5h",
                            utilization: fiveHour.utilization,
                            resetsAt: fiveHour.resetsAt,
                            now: quota.now,
                            isStale: isStale,
                            receivedAt: receivedAt,
                            barWidth: StatuslineMeterWidth.shortQuota,
                            showsReading: false,
                            windowLength: QuotaWindowLength.fiveHour,
                            promotion: quota.promotion?.presentation(window: fiveHour, length: QuotaWindowLength.fiveHour, now: quota.now),
                            meterID: AccessibilityID.statuslineFiveHourMeter,
                            isInteractive: false
                        )
                        .transition(.opacity)
                    }
                    if let sevenDay = rateLimit?.sevenDay {
                        StatuslineMeterSegment(
                            label: "7d",
                            utilization: sevenDay.utilization,
                            resetsAt: sevenDay.resetsAt,
                            now: quota.now,
                            isStale: isStale,
                            receivedAt: receivedAt,
                            barWidth: StatuslineMeterWidth.quota,
                            showsReading: false,
                            windowLength: QuotaWindowLength.sevenDay,
                            promotion: quota.promotion?.presentation(window: sevenDay, length: QuotaWindowLength.sevenDay, now: quota.now),
                            meterID: AccessibilityID.statuslineSevenDayMeter,
                            isInteractive: false
                        )
                        .transition(.opacity)
                    }
                }
                if !visibleCodexWindows.isEmpty {
                    CodexQuotaStrip(windows: codexWindows, layout: .stacked, isInteractive: false)
                        .transition(.opacity)
                }
                if !visibleAntigravityWindows.isEmpty {
                    AntigravityQuotaStrip(
                        windows: antigravityWindows,
                        credits: antigravityCredits,
                        receivedAt: AntigravityQuotaStore.shared.receivedAt,
                        layout: .stacked,
                        isInteractive: false
                    )
                    .transition(.opacity)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Usage")
        .plumeID(AccessibilityID.statuslineUsageButton, invoke: { showingUsage = true })
        .popover(isPresented: $showingUsage) {
            StatuslineUsagePopover(
                contextUsedTokens: contextUsedTokens,
                contextMaxTokens: contextMaxTokens,
                sections: usagePopoverSections,
                credit: settings.readsClaudeUsage ? quota.snapshot?.credit : nil,
                isCreditStale: QuotaFreshness.isCreditStale(quota.snapshot, now: quota.now),
                antigravityCredits: antigravityCredits,
                headlessSession: headlessSession,
                compact: compact,
                alertTab: alertTab
            )
            .environment(\.theme, theme)
        }
        .animation(QuotaTransition.animation, value: quotaPresence)
        .animation(QuotaTransition.animation, value: visibleCodexWindows.map(\.id))
        .animation(QuotaTransition.animation, value: visibleAntigravityWindows.map(\.id))
    }

    private var visibleCodexWindows: [CodexQuotaWindow] { codexWindows.filter { $0.usedPercent > 0 } }
    private var visibleAntigravityWindows: [AntigravityQuotaWindow] { antigravityWindows.filter { $0.usedPercent > 0 } }

    private var usagePopoverSections: [UsagePopoverSection] {
        let claude: [(String, RateLimitInfo.Window?, TimeInterval)] = [
            ("5h", rateLimit?.fiveHour, QuotaWindowLength.fiveHour),
            ("7d", rateLimit?.sevenDay, QuotaWindowLength.sevenDay)
        ]
        let claudeSummaries = claude.compactMap { label, window, length in
            window.map {
                QuotaDescription.summary(
                    provider: "Claude",
                    timeframe: label,
                    utilization: $0.utilization,
                    resetsAt: $0.resetsAt,
                    windowLength: length,
                    receivedAt: receivedAt,
                    now: quota.now,
                    promotion: quota.promotion?.presentation(window: $0, length: length, now: quota.now)
                )
            }
        }
        let codexSummaries = visibleCodexWindows.map {
            CodexQuotaStrip.summary($0, store: .shared, now: quota.now)
        }
        let antigravitySummaries = visibleAntigravityWindows.map {
            AntigravityQuotaStrip.summary($0, receivedAt: AntigravityQuotaStore.shared.receivedAt, now: quota.now)
        }
        return UsagePopoverSection.ordered(
            claude: claudeSummaries,
            fable: fableSummaryWithoutGlyph,
            showsCredit: Self.showsCreditInPopover(showsQuotaGlyphs: showsQuotaGlyphs, extras: extras),
            codex: codexSummaries,
            antigravity: antigravitySummaries
        )
    }

    /// The credit reading joins the stack's popover once the glyphs are
    /// dropped, so collapsing never hides it outright.
    static func showsCreditInPopover(showsQuotaGlyphs: Bool, extras: SidebarQuotaExtras?) -> Bool {
        !showsQuotaGlyphs && extras?.showsCredit == true
    }

    /// The Fable reading joins the stack's popover once its glyph is dropped,
    /// so collapsing never hides it outright.
    private var fableSummaryWithoutGlyph: QuotaWindowSummary? {
        guard !showsQuotaGlyphs, extras?.showsFable == true, let snapshot = quota.snapshot, let fable = snapshot.rateLimit.fable
        else { return nil }
        return QuotaDescription.summary(
            provider: "Claude",
            timeframe: "Fable",
            utilization: fable.utilization,
            resetsAt: fable.resetsAt,
            windowLength: QuotaWindowLength.sevenDay,
            receivedAt: snapshot.fableHeardAt,
            now: quota.now
        )
    }

    // MARK: - Segments

    @ViewBuilder
    private func contextSegment(showsReading: Bool, isInteractive: Bool) -> some View {
        let percent = percentage(used: contextUsedTokens, max: contextMaxTokens)

        if contextUsedTokens != nil || percent != nil {
            let attention = StatuslineAttention.attention(contextTokens: contextUsedTokens, percent: percent)
            let meter = StackedMeter(
                reading: tokenLabel(used: contextUsedTokens, max: contextMaxTokens),
                fraction: StatuslineMeterMath.fraction(percent: percent),
                barWidth: StatuslineMeterWidth.context,
                attention: attention,
                showsReading: showsReading
            )
            if isInteractive {
                Button {
                    showingContext = true
                } label: {
                    meter
                }
                .buttonStyle(.plain)
                .contentShape(Rectangle())
                .help("Context window used")
                .accessibilityLabel("Context window")
                .plumeID(AccessibilityID.statuslineContextMeter, invoke: { showingContext = true })
                .popover(isPresented: $showingContext) {
                    ContextDetailsPopover(
                        contextUsedTokens: contextUsedTokens,
                        contextMaxTokens: contextMaxTokens,
                        headlessSession: headlessSession,
                        compact: compact
                    )
                    .environment(\.theme, theme)
                }
            } else {
                meter
                    .help("Context window used")
                    .accessibilityLabel("Context window")
                    .plumeID(AccessibilityID.statuslineContextMeter)
            }
        }
    }

    /// Centred rather than top-aligned with the readings beside it: the cost
    /// is not a measurement of a limit, it is how much this would cost at API
    /// prices. Centring is what says that — sharing the meters' reading line
    /// would file it as one more quota.
    private func costSegment(_ cost: Double) -> some View {
        Text(String(format: "$%.2f", cost))
            .foregroundStyle(StatuslineColors.statuslineText(for: .neutral, colors: colors))
            .help("What this session has cost so far")
            .frame(maxHeight: .infinity)
    }

    // MARK: - Helpers

    private func percentage(used: Int?, max: Int?) -> Double? {
        guard let used, let max, max > 0 else { return nil }
        return Double(used) / Double(max) * 100
    }

    private func tokenLabel(used: Int?, max: Int?) -> String {
        let usedText = used.map(formatTokenCount) ?? "0"
        let maxText = max.map(formatTokenCount) ?? "—"
        return "\(usedText)/\(maxText)"
    }

    private func formatTokenCount(_ count: Int) -> String {
        TokenCount.formatted(count)
    }
}

/// Which shape the strip draws. `ChatTabView.statuslineFooter` picks one per
/// `ViewThatFits` candidate: `wide` is the full row of side-by-side meters
/// with their readings and the session cost, `stacked` is the same meters as
/// bars alone, one above the next.
enum StatuslineStripLayout {
    case wide
    case stacked
}

/// How the statusline row gives way as it narrows, widest first. The branch
/// name truncates first, then the meters stack, and only then do the Fable
/// and credit glyphs go.
enum StatuslineStage: CaseIterable {
    case wide
    case wideWithTruncatedBranch
    case stacked
    case stackedWithoutGlyphs

    var branchWidth: BranchWidth { self == .wide ? .natural : .flexible }
    var meters: StatuslineStripLayout { self == .wide || self == .wideWithTruncatedBranch ? .wide : .stacked }
    var showsQuotaGlyphs: Bool { self != .stackedWithoutGlyphs }
}

/// One `ViewThatFits` over every `StatuslineStage`, in order.
struct StatuslineStages<Content: View>: View {
    @ViewBuilder let content: (StatuslineStage) -> Content

    var body: some View {
        ViewThatFits(in: .horizontal) {
            content(.wide)
            content(.wideWithTruncatedBranch)
            content(.stacked)
            content(.stackedWithoutGlyphs)
        }
    }
}

/// Bar lengths: the context window and the seven-day quota read most
/// precisely, the five-hour quota less so. The row lays out from each
/// segment's own intrinsic size rather than squeezing to fit, so these can run
/// a bit longer than a reading needs and still cost nothing but the branch
/// chip's own truncation room. The stacked layout reuses the same widths, so a
/// bar means the same thing whichever layout is showing.
enum StatuslineMeterWidth {
    static let context: CGFloat = 50
    static let quota: CGFloat = 50
    static let shortQuota: CGFloat = 36

    /// The sidebar footer has width the statusline does not — it is not
    /// competing with a branch chip — so its quota bars run longer. Kept apart
    /// from the strip's own widths so the two can be tuned independently.
    static let sidebarQuota: CGFloat = 54
    static let sidebarShortQuota: CGFloat = 42
    static let sidebarFableQuota: CGFloat = 30
}

/// How long each quota window runs, for deriving how far through it the clock
/// is: the stream reports only when a window resets, never when it opened.
enum QuotaTransition {
    static let animation: Animation = .easeInOut(duration: 0.25)
}

enum QuotaWindowLength {
    static let fiveHour: TimeInterval = 5 * 3600
    static let sevenDay: TimeInterval = 7 * 86400
}

/// A reading over its bar — the shape every meter in the strip takes.
struct StackedMeter: View, ThemedView {
    @Environment(\.theme) var theme

    let reading: String
    let fraction: Double
    let barWidth: CGFloat
    let attention: StatuslineAttention
    /// The stacked statusline layout drops the reading and keeps only the
    /// bar; the reading still reaches VoiceOver, as the bar's
    /// `accessibilityValue`, rather than disappearing with the label.
    var showsReading: Bool = true
    var pacing: Double?
    var notchFraction: Double?
    /// Leading rather than centered, for a row whose bars have to line up
    /// with content below them.
    var readingAlignment: HorizontalAlignment = .center
    /// Steps the fill and the reading back one emphasis level. Deliberately
    /// not an opacity over the whole meter: the track and the pacing mark are
    /// already faint by design, and dimming them too would fade the frame the
    /// reading is measured against rather than the reading itself.
    var isStale: Bool = false

    var body: some View {
        let bar = MeterView(
            fraction: fraction,
            color: StatuslineColors.meter(for: attention, colors: colors),
            attention: attention,
            pacing: pacing,
            notchFraction: notchFraction,
            isStale: isStale
        )
        .frame(width: barWidth)
        if showsReading {
            // Centered rather than leading: the reading and the bar rarely
            // share a width (a short reading over a long bar, or the
            // reverse), and centering is what keeps whichever is narrower
            // looking placed rather than merely left-aligned with the other.
            VStack(alignment: readingAlignment, spacing: dimensions.statuslineMeterSpacing) {
                Text(reading)
                    .foregroundStyle(StatuslineColors.statuslineText(for: attention, colors: colors))
                    .opacity(isStale ? colors.emphasis[.secondary] : 1)
                    .lineLimit(1)
                    .contentTransition(.numericText())
                    .animation(QuotaTransition.animation, value: reading)
                bar
            }
        } else {
            bar.accessibilityValue(reading)
        }
    }
}

/// A quota window's compact meter: the reset countdown and the percentage —
/// `5d 15%` — over its bar.
struct StatuslineMeterSegment: View, ThemedView {
    @Environment(\.theme) var theme
    @State private var showingDetails = false

    let label: String
    /// 0–1, matching the stream's own `utilization` — scaled to a percent
    /// once, here, rather than by each caller.
    let utilization: Double
    let resetsAt: Date?
    /// Supplied by `QuotaStore`'s tick rather than read as `Date()`, so the
    /// countdown re-renders every minute instead of at whatever else happens
    /// to invalidate the view.
    var now: Date = Date()
    /// Dims the whole meter once the reading is old enough that presenting it
    /// at full strength would overstate what is known.
    var isStale: Bool = false
    /// When the current reading arrived, for the tooltip's "last heard" line.
    var receivedAt: Date?
    /// Bar length carries how finely the number is worth reading. Context
    /// deserves the most precision, then the seven-day window; the five-hour
    /// quota moves fast enough that its exact percent matters least.
    var barWidth: CGFloat = StatuslineMeterWidth.quota
    var showsReading: Bool = true
    /// The window's own length, which turns `resetsAt` into how far through
    /// it the clock is. Nil draws no pacing band.
    var windowLength: TimeInterval?
    var promotion: ClaudePromotion.Presentation?
    var meterID: String = "quota-meter"
    var readingAlignment: HorizontalAlignment = .center
    /// False inside a control that opens its own popover for every meter.
    var isInteractive: Bool = true
    var alertTab: TaskTab?

    var body: some View {
        if isInteractive {
            Button {
                showingDetails = true
            } label: {
                meter
            }
            .buttonStyle(.plain)
            .contentShape(Rectangle())
            .help(summary.text)
            .accessibilityLabel("\(label) quota")
            .accessibilityValue(summary.lines.joined(separator: ", "))
            .plumeID(meterID, value: summary.text, invoke: { showingDetails = true })
            .popover(isPresented: $showingDetails) {
                QuotaDetailsPopover(summaries: [summary], alertTab: alertTab)
                    .plumeID(meterID + "-popover", value: summary.text)
                    .environment(\.theme, theme)
            }
        } else {
            meter
                .plumeID(meterID, value: summary.text)
                .help(summary.text)
                .accessibilityLabel("\(label) quota")
                .accessibilityValue(summary.lines.joined(separator: ", "))
        }
    }

    private var meter: some View {
        let percent = utilization * 100
        let pacing = windowLength.flatMap {
            QuotaFreshness.pacing(resetsAt: resetsAt, now: now, window: $0)
        }
        return StackedMeter(
            reading: "\(resetLabel) \(Int(percent.rounded()))%",
            fraction: StatuslineMeterMath.fraction(percent: percent),
            barWidth: barWidth,
            attention: StatuslineAttention.quotaAttention(percent: percent, pacing: pacing),
            showsReading: showsReading,
            pacing: pacing,
            notchFraction: promotion?.notchFraction,
            readingAlignment: readingAlignment,
            isStale: isStale
        )
    }

    private var summary: QuotaWindowSummary {
        QuotaDescription.summary(
            provider: "Claude",
            timeframe: label,
            utilization: utilization,
            resetsAt: resetsAt,
            windowLength: windowLength,
            receivedAt: receivedAt,
            now: now,
            promotion: promotion
        )
    }

    private var resetLabel: String {
        QuotaFreshness.resetLabel(resetsAt: resetsAt, now: now, fallback: label)
    }
}

/// A quota meter's click-through, in the same words as its tooltip — except
/// where a native tooltip cannot bold, this can.
struct QuotaDetailsPopover: View, ThemedView {
    @Environment(\.theme) var theme

    let summaries: [QuotaWindowSummary]
    var alertTab: TaskTab?

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            ForEach(Array(summaries.enumerated()), id: \.offset) { index, summary in
                if index > 0 { Divider() }
                QuotaSummarySection(summary: summary)
            }
            if let alertTab {
                Divider()
                QuotaAlertToggle(tab: alertTab)
            }
        }
        .usagePopoverStyle(typography: typography)
    }
}

/// One quota window's section of a usage popover.
struct QuotaSummarySection: View, ThemedView {
    @Environment(\.theme) var theme

    let summary: QuotaWindowSummary

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xxxs) {
            Text(summary.title).font(.headline)
            bar(for: summary)
                .padding(.vertical, Spacing.xxs)
            Text("\(summary.usagePercent)%").bold() + Text(" used")
            if let elapsedPercent = summary.elapsedPercent {
                Text("\(elapsedPercent)%").bold() + Text(" of time elapsed")
            }
            if let lastHeard = summary.lastHeard {
                Text(lastHeard)
            }
            if let reset = summary.reset {
                Text("Resets ") + Text(reset).bold()
            }
            if let promotion = summary.promotion {
                Text(promotion.text)
            }
        }
    }

    /// Drawn from the summary's whole percents, which at popover width is
    /// finer than a pixel matters.
    private func bar(for summary: QuotaWindowSummary) -> some View {
        let percent = Double(summary.usagePercent)
        let pacing = summary.elapsedPercent.map { Double($0) / 100 }
        let attention = StatuslineAttention.quotaAttention(percent: percent, pacing: pacing)
        return MeterView(
            fraction: StatuslineMeterMath.fraction(percent: percent),
            color: StatuslineColors.meter(for: attention, colors: colors),
            attention: attention,
            pacing: pacing,
            notchFraction: summary.promotion?.notchFraction,
            isStale: summary.lastHeard != nil,
            height: PacingMark.barHeight * 2
        )
        .frame(maxWidth: .infinity)
    }
}

extension View {
    func usagePopoverStyle(typography: Typography) -> some View {
        font(typography.caption.font)
            .padding(Spacing.s)
            .frame(minWidth: 200, alignment: .leading)
    }
}

/// Pure percent-to-fraction arithmetic shared by every meter, kept apart from
/// any view so it can be tested without SwiftUI.
enum StatuslineMeterMath {
    /// Clamps a percent (0–100, or nil) to the 0–1 fraction `MeterView` fills.
    static func fraction(percent: Double?) -> Double {
        guard let percent else { return 0 }
        return Swift.min(Swift.max(percent / 100, 0), 1)
    }

    /// The fill's width in points, clamped to the track's own width so a
    /// fraction at or past 1 can never draw the fill past the track —
    /// `MeterView` clips to the track's shape too, as a second line of
    /// defense against rendering quirks at narrow track widths.
    static func fillWidth(trackWidth: CGFloat, fraction: Double) -> CGFloat {
        guard trackWidth > 0 else { return 0 }
        let width = trackWidth * fraction
        return Swift.min(Swift.max(width, 0), trackWidth)
    }
}

/// Attention-to-color mapping shared by the strip and the composer's
/// controls row, so a segment moved between them keeps its meaning.
enum StatuslineColors {
    /// The meter's own fill, which is a graphic rather than text — so a
    /// neutral meter dims the theme foreground instead of borrowing the text
    /// hierarchy, which a `Capsule` fill cannot use.
    static func meter(for attention: StatuslineAttention, colors: Palette) -> Color {
        switch attention {
        case .neutral: return colors.foreground.opacity(colors.emphasis[.secondary])
        case .yellow: return colors.warning
        case .red: return colors.danger
        }
    }

    static func foreground(for attention: StatuslineAttention, colors: Palette) -> Color {
        switch attention {
        case .neutral: return colors.foreground
        case .yellow: return colors.warning
        case .red: return colors.danger
        }
    }

    /// The strip's own text: neutral dims to secondary so the eye lands on
    /// the box content and the composer's model/effort/permission dropdowns
    /// instead, while yellow and red keep `foreground`'s full-strength
    /// attention hue — that is the one signal this row still needs to win.
    /// `ComposerControlsRow` keeps calling `foreground` directly, since its
    /// dropdowns are next-turn controls the row is not trying to de-emphasize.
    static func statuslineText(for attention: StatuslineAttention, colors: Palette) -> Color {
        switch attention {
        case .neutral: return colors.foreground.opacity(colors.emphasis[.secondary])
        case .yellow, .red: return foreground(for: attention, colors: colors)
        }
    }
}

/// A small capsule meter — the native stand-in for the shell script's braille
/// bars, not a reproduction of them.
struct MeterView: View, ThemedView {
    @Environment(\.theme) var theme

    let fraction: Double
    let color: Color
    /// Drives the pacing dot's own tint via `StatuslineColors.foreground`,
    /// kept apart from `color` because that one carries a baked-in opacity
    /// for the neutral case that the dot's own emphasis levels already
    /// apply.
    let attention: StatuslineAttention
    /// How far through the window the clock is, 0–1. Drawn as a dot on the
    /// bar, so the fill's position against it reads the same whether the fill
    /// is short of it or past it. Nil draws nothing, which is what every
    /// non-quota meter wants — a context window does not refill on a clock.
    var pacing: Double?
    var notchFraction: Double?
    /// Dims the fill alone. The track stays put — see `StackedMeter.isStale`.
    var isStale: Bool = false
    var height: CGFloat = PacingMark.barHeight

    private var dotSize: CGFloat { PacingMark.width * height / PacingMark.barHeight }

    /// Tracks `fraction` through an explicit animation rather than an
    /// `.animation(value:)` modifier, so a bar that has just mounted — the
    /// meter's first reading — grows from empty instead of appearing already
    /// full: a freshly inserted view has no prior `fraction` to diff against.
    @State private var animatedFraction: Double = 0

    private var trackOpacity: Double {
        colors.emphasis[.divider]
    }

    var body: some View {
        GeometryReader { geometry in
            let fillWidth = StatuslineMeterMath.fillWidth(trackWidth: geometry.size.width, fraction: animatedFraction)
            let mark = pacing.map {
                PacingMark.offset(pacing: $0, barWidth: geometry.size.width, dotWidth: dotSize)
            }

            // Centred vertically as well as leading, so the dot sits on the
            // bar's midline rather than its top edge. Clipped to the track's
            // own shape: at narrow track widths a capsule's rounded caps can
            // otherwise render past the nominal frame, spilling the fill past
            // the track it sits over.
            let bar = ZStack(alignment: Alignment(horizontal: .leading, vertical: .center)) {
                Capsule()
                    .fill(color.opacity(trackOpacity))

                // The dot is drawn twice at the one position: once here, over
                // the track, and once clipped to the fill. Each copy carries
                // the contrast its own ground needs, so a dot straddling the
                // fill's edge reads whole instead of changing shape there —
                // which is exactly where the comparison matters most.
                if let mark {
                    dot(at: mark, isOverFill: false)
                }

                Capsule()
                    .fill(color)
                    .opacity(isStale ? colors.emphasis[.secondary] : 1)
                    .frame(width: fillWidth)

                if let mark {
                    dot(at: mark, isOverFill: true)
                        .frame(width: fillWidth, alignment: .leading)
                        .clipped()
                }
            }
            if let notchFraction {
                bar.overlay {
                    Canvas { context, size in
                        if let mark {
                            let dot = CGRect(x: mark, y: (size.height - dotSize) / 2, width: dotSize, height: dotSize)
                            context.clip(to: Path(ellipseIn: dot), options: .inverse)
                        }
                        let center = size.width * notchFraction
                        let depth = min(size.height * 0.3, 2)
                        var cuts = Path()
                        for (edge, tip) in [(CGFloat.zero, depth), (size.height, size.height - depth)] {
                            cuts.move(to: CGPoint(x: center - depth, y: edge))
                            cuts.addLine(to: CGPoint(x: center, y: tip))
                            cuts.addLine(to: CGPoint(x: center + depth, y: edge))
                            cuts.closeSubpath()
                        }
                        context.fill(cuts, with: .color(.black))
                    }
                    .blendMode(.destinationOut)
                    .allowsHitTesting(false)
                }
                .compositingGroup()
                .clipShape(Capsule())
            } else {
                bar.clipShape(Capsule())
            }
        }
        .frame(height: height)
        .onAppear { animateToCurrentFraction() }
        .onChange(of: fraction) { animateToCurrentFraction() }
    }

    private func animateToCurrentFraction() {
        withAnimation(QuotaTransition.animation) { animatedFraction = fraction }
    }

    /// One copy of the dot, colored for the ground it lands on. Over the
    /// fill it is a hole punched in the bar; over the bare track, which is
    /// itself a wash on that same ground, a hole would vanish, so it draws
    /// as content instead, in the same warning/danger tint the fill wears
    /// once utilization crosses into those bands. Both sit at secondary
    /// emphasis, which is what keeps the mark from outweighing the fill it
    /// annotates.
    private func dot(at offset: CGFloat, isOverFill: Bool) -> some View {
        let ground = isOverFill
            ? colors.background ?? Color(nsColor: .windowBackgroundColor)
            : StatuslineColors.foreground(for: attention, colors: colors)
        return Circle()
            .fill(ground.opacity(colors.emphasis[isOverFill ? .secondary : .subtle]))
            .frame(width: dotSize, height: dotSize)
            .offset(x: offset)
    }
}

/// The pacing mark's look, shared so the sidebar and the statusline draw the
/// same thing at different bar lengths.
enum PacingMark {
    /// The meter's own height, which the dot is sized against.
    static let barHeight: CGFloat = 5

    /// A dot rather than a full-height line, so the track shows above and
    /// below it. That margin is what keeps the mark reading as a position
    /// once the pacing nears the end of the bar, where a full-height mark
    /// merges into the bar's own rounded cap.
    ///
    /// Sized to leave a ring of track either side; a dot as tall as the bar
    /// would read as a fat line with rounded ends instead.
    static let width: CGFloat = 3.5

    /// The leading edge of a dot whose *center* sits at the pacing fraction,
    /// which is the position being compared against the fill's own edge.
    ///
    /// The travel is not inset by the dot's width: insetting would buy a
    /// whole dot at either end at the cost of reading early everywhere in
    /// between. The ends clip instead.
    static func offset(pacing: Double, barWidth: CGFloat, dotWidth: CGFloat = width) -> CGFloat {
        barWidth * pacing - dotWidth / 2
    }
}

#Preview("Terminal transport") {
    StatuslineStripView(
        contextUsedTokens: 82_000,
        contextMaxTokens: 200_000
    )
    .frame(width: 640)
}

#Preview("Headless transport") {
    StatuslineStripView(
        contextUsedTokens: 620_000,
        contextMaxTokens: 1_000_000,
        sessionCostUSD: 4.32
    )
    .frame(width: 640)
}

#Preview("Stacked fallback") {
    StatuslineStripView(
        layout: .stacked,
        contextUsedTokens: 620_000,
        contextMaxTokens: 1_000_000,
        sessionCostUSD: 4.32
    )
    .frame(width: 100)
}
