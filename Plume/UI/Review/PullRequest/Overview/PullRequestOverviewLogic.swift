import Foundation

// MARK: - Label pills

/// A label pill's colors: the label's own hue as a faint fill and a hairline
/// border, with text in that hue pushed toward white or black until it reads.
nonisolated enum LabelPillStyle {
    static let minimumContrast = 4.5

    static func fillOpacity(isDark: Bool) -> Double { isDark ? 0.18 : 0.14 }
    static func borderOpacity(isDark: Bool) -> Double { isDark ? 0.55 : 0.45 }

    static func textColor(for label: HexRGB, background: HexRGB, isDark: Bool) -> HexRGB {
        let ground = mix(background, label, fraction: fillOpacity(isDark: isDark))
        let target = isDark ? HexRGB(red: 1, green: 1, blue: 1) : HexRGB(red: 0, green: 0, blue: 0)
        for step in 0...10 {
            let candidate = mix(label, target, fraction: Double(step) / 10)
            if contrast(candidate, ground) >= minimumContrast { return candidate }
        }
        return target
    }

    /// WCAG contrast ratio, 1 to 21.
    static func contrast(_ a: HexRGB, _ b: HexRGB) -> Double {
        let (light, dark) = a.relativeLuminance > b.relativeLuminance
            ? (a.relativeLuminance, b.relativeLuminance)
            : (b.relativeLuminance, a.relativeLuminance)
        return (light + 0.05) / (dark + 0.05)
    }

    static func mix(_ a: HexRGB, _ b: HexRGB, fraction: Double) -> HexRGB {
        HexRGB(
            red: a.red + (b.red - a.red) * fraction,
            green: a.green + (b.green - a.green) * fraction,
            blue: a.blue + (b.blue - a.blue) * fraction
        )
    }
}

// MARK: - Timeline events

/// One event as a line of text: the actor's name goes before `verb`, and a
/// label event draws its label as a pill after it.
nonisolated struct TimelineEventPhrase: Equatable {
    let symbol: String
    let verb: String
    let object: String?
    let label: PullRequestDetail.Label?

    init(symbol: String, verb: String, object: String? = nil, label: PullRequestDetail.Label? = nil) {
        self.symbol = symbol
        self.verb = verb
        self.object = object
        self.label = label
    }

    static func phrase(for event: PullRequestDetail.Event) -> TimelineEventPhrase {
        let actor = event.actor?.login
        switch event.kind {
        case .labeled(let label):
            return TimelineEventPhrase(symbol: "tag", verb: "added", label: label)
        case .unlabeled(let label):
            return TimelineEventPhrase(symbol: "tag", verb: "removed", label: label)
        case .reviewRequested(let name):
            return TimelineEventPhrase(symbol: "eye", verb: "requested a review from", object: name)
        case .reviewRequestRemoved(let name):
            return TimelineEventPhrase(symbol: "eye.slash", verb: "removed the review request for", object: name)
        case .assigned(let login):
            return login == actor
                ? TimelineEventPhrase(symbol: "person", verb: "self-assigned this")
                : TimelineEventPhrase(symbol: "person", verb: "assigned", object: login)
        case .unassigned(let login):
            return login == actor
                ? TimelineEventPhrase(symbol: "person", verb: "removed their assignment")
                : TimelineEventPhrase(symbol: "person", verb: "unassigned", object: login)
        case .renamed(let from, let to):
            return TimelineEventPhrase(symbol: "pencil", verb: "changed the title", object: "\(from) → \(to)")
        case .forcePushed(let before, let after):
            return TimelineEventPhrase(symbol: "arrow.up.circle", verb: "force-pushed", object: "\(before) → \(after)")
        case .merged(let branch):
            return TimelineEventPhrase(symbol: "arrow.trianglehead.pull", verb: "merged this into", object: branch)
        case .closed:
            return TimelineEventPhrase(symbol: "nosign", verb: "closed this")
        case .reopened:
            return TimelineEventPhrase(symbol: "inset.filled.circle", verb: "reopened this")
        case .readyForReview:
            return TimelineEventPhrase(symbol: "eye", verb: "marked this ready for review")
        case .convertedToDraft:
            return TimelineEventPhrase(symbol: "circle.dashed", verb: "converted this to a draft")
        case .baseChanged(let from, let to):
            return TimelineEventPhrase(symbol: "arrow.left.arrow.right", verb: "changed the base branch", object: "\(from) → \(to)")
        case .other(let typeName):
            return TimelineEventPhrase(symbol: "circle.fill", verb: humanized(typeName))
        }
    }

    /// `HeadRefDeletedEvent` → `head ref deleted`.
    static func humanized(_ typeName: String) -> String {
        var name = typeName
        if name.hasSuffix("Event") { name.removeLast(5) }
        var words: [String] = []
        var current = ""
        for character in name {
            if character.isUppercase, !current.isEmpty {
                words.append(current)
                current = ""
            }
            current.append(character)
        }
        if !current.isEmpty { words.append(current) }
        return words.map { $0.lowercased() }.joined(separator: " ")
    }
}

/// The timeline as it draws: consecutive events by one actor within a minute
/// share a line.
nonisolated enum TimelineRow: Hashable, Identifiable {
    case item(PullRequestDetail.TimelineItem)
    case events([PullRequestDetail.Event])

    var id: String {
        switch self {
        case .item(let item): item.id
        case .events(let events): "events:" + (events.first?.id ?? "")
        }
    }

    static let mergeWindow: TimeInterval = 60

    /// Within a line, an event its own inverse follows drops out with it. A
    /// close right after a merge drops too: GitHub records both for one merge.
    static func rows(_ items: [PullRequestDetail.TimelineItem]) -> [TimelineRow] {
        var rows: [TimelineRow] = []
        var previous: PullRequestDetail.Event?
        for item in items {
            guard case .event(let event) = item else {
                rows.append(.item(item))
                previous = nil
                continue
            }
            defer { previous = event }
            if event.kind == .closed, case .merged? = previous?.kind { continue }
            if case .events(var run)? = rows.last,
               let last = run.last,
               last.actor?.login == event.actor?.login,
               event.date.timeIntervalSince(last.date) <= mergeWindow {
                if let undone = run.lastIndex(where: { cancels($0.kind, event.kind) }) {
                    run.remove(at: undone)
                } else {
                    run.append(event)
                }
                if run.isEmpty {
                    rows.removeLast()
                } else {
                    rows[rows.count - 1] = .events(run)
                }
            } else {
                rows.append(.events([event]))
            }
        }
        return rows
    }

    private static func cancels(_ earlier: PullRequestDetail.Event.Kind, _ later: PullRequestDetail.Event.Kind) -> Bool {
        switch (earlier, later) {
        case (.labeled(let a), .unlabeled(let b)), (.unlabeled(let a), .labeled(let b)): a.id == b.id
        case (.assigned(let a), .unassigned(let b)), (.unassigned(let a), .assigned(let b)),
             (.reviewRequested(let a), .reviewRequestRemoved(let b)), (.reviewRequestRemoved(let a), .reviewRequested(let b)): a == b
        default: false
        }
    }
}

// MARK: - Threads

/// The last lines of a thread's diff hunk, which end at the commented line.
nonisolated enum DiffHunkTail {
    enum Kind: Equatable {
        case added
        case removed
        case context
    }

    struct Line: Equatable {
        let kind: Kind
        /// Without the `+`, `-` or space marker.
        let text: String
    }

    static let defaultCount = 6

    static func lines(_ hunk: String?, count: Int = defaultCount) -> [Line] {
        guard let hunk, count > 0 else { return [] }
        let body = hunk.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
            .filter { !$0.hasPrefix("@@") && !$0.hasPrefix("\\ No newline") }
        return body.suffix(count).map { raw in
            guard let marker = raw.first else { return Line(kind: .context, text: "") }
            let text = String(raw.dropFirst())
            switch marker {
            case "+": return Line(kind: .added, text: text)
            case "-": return Line(kind: .removed, text: text)
            case " ": return Line(kind: .context, text: text)
            default: return Line(kind: .context, text: raw)
            }
        }
    }
}

nonisolated extension PullRequestDetail.ReviewThread {
    /// `Plume/App.swift:44-48`, or the original line once outdated.
    var locationText: String {
        if let lines, lines.lowerBound != lines.upperBound {
            return "\(path):\(lines.lowerBound)-\(lines.upperBound)"
        }
        if let line = line ?? originalLine { return "\(path):\(line)" }
        return path
    }

    var plumeStateValue: String {
        if isResolved { return "resolved" }
        return isOutdated ? "outdated" : "open"
    }
}

// MARK: - Review states

nonisolated enum ReviewStatePresentation {
    static func glyph(_ state: PullRequestDetail.Review.State) -> PullRequestGlyph {
        switch state {
        case .approved: PullRequestGlyph(symbol: "checkmark.circle.fill", tint: .success, label: "Approved")
        case .changesRequested: PullRequestGlyph(symbol: "exclamationmark.circle.fill", tint: .danger, label: "Changes requested")
        case .commented: PullRequestGlyph(symbol: "text.bubble", tint: .neutral, label: "Commented")
        case .dismissed: PullRequestGlyph(symbol: "minus.circle", tint: .neutral, label: "Dismissed", isDim: true)
        case .pending: PullRequestGlyph(symbol: "clock", tint: .attention, label: "Pending")
        }
    }

    /// What follows the author's name in a review card's header.
    static func verb(_ state: PullRequestDetail.Review.State) -> String {
        switch state {
        case .approved: "approved these changes"
        case .changesRequested: "requested changes"
        case .commented: "reviewed"
        case .dismissed: "left a review that was dismissed"
        case .pending: "has a pending review"
        }
    }

    static func plumeValue(_ state: PullRequestDetail.Review.State) -> String {
        switch state {
        case .approved: "approved"
        case .changesRequested: "changesRequested"
        case .commented: "commented"
        case .dismissed: "dismissed"
        case .pending: "pending"
        }
    }

    static func glyph(_ status: PullRequestDetail.Reviewer.Status) -> PullRequestGlyph {
        switch status {
        case .requested: PullRequestGlyph(symbol: "circle.dotted", tint: .attention, label: "Review requested")
        case .approved: PullRequestGlyph(symbol: "checkmark", tint: .success, label: "Approved")
        case .changesRequested: PullRequestGlyph(symbol: "exclamationmark.circle", tint: .danger, label: "Changes requested")
        case .commented: PullRequestGlyph(symbol: "text.bubble", tint: .neutral, label: "Commented")
        case .dismissed: PullRequestGlyph(symbol: "minus.circle", tint: .neutral, label: "Dismissed", isDim: true)
        }
    }
}

// MARK: - Checks

nonisolated struct ChecksSummary: Equatable {
    let total: Int
    let passed: Int
    let failing: Int
    let pending: Int
    let skipped: Int
    let rollup: CheckRollup

    init(_ checks: [CheckContext]) {
        let latest = CheckContext.latestRuns(checks)
        total = latest.count
        passed = latest.filter { $0.verdict == .success }.count
        failing = latest.filter { $0.verdict == .failure }.count
        pending = latest.filter { $0.verdict == .pending }.count
        skipped = latest.filter { $0.verdict == .skipped }.count
        rollup = CheckRollup.folding(latest)
    }

    var headline: String {
        switch rollup {
        case .none: "No checks"
        case .success: "All checks have passed"
        case .failure: "Some checks were not successful"
        case .pending: "Some checks haven't completed yet"
        }
    }

    /// `2 of 3 checks passed`, counting skipped checks as passed.
    var countText: String {
        guard total > 0 else { return "No checks are configured" }
        return "\(passed + skipped) of \(total) \(total == 1 ? "check" : "checks") passed"
    }
}

// MARK: - Merge box

nonisolated extension MergeMethod {
    var buttonTitle: String {
        switch self {
        case .merge: "Merge"
        case .squash: "Squash and Merge"
        case .rebase: "Rebase and Merge"
        }
    }

    var menuTitle: String {
        switch self {
        case .merge: "Create a Merge Commit"
        case .squash: "Squash and Merge"
        case .rebase: "Rebase and Merge"
        }
    }
}

nonisolated struct MergeBoxState: Equatable {
    enum Banner: Equatable {
        case merged
        case closed
    }

    enum Tone: Equatable {
        case success
        case warning
        case danger
        case neutral
    }

    struct StatusLine: Equatable {
        let text: String
        let tone: Tone
    }

    let banner: Banner?
    let methods: [MergeMethod]
    let canMerge: Bool
    /// Why merging is disabled, for the button's tooltip.
    let disabledReason: String?
    let reviewLine: StatusLine
    let mergeLine: StatusLine?
    let canClose: Bool
    let canReopen: Bool

    init(_ detail: PullRequestDetail) {
        methods = detail.allowedMergeMethods
        reviewLine = Self.reviewLine(detail)
        switch detail.state {
        case .merged:
            banner = .merged
            canMerge = false
            disabledReason = "Already merged."
            mergeLine = nil
            canClose = false
            canReopen = false
        case .closed:
            banner = .closed
            canMerge = false
            disabledReason = "The pull request is closed."
            mergeLine = nil
            canClose = false
            canReopen = detail.viewer.canClose || detail.viewer.canUpdate
        case .open:
            banner = nil
            let reason = Self.disabledReason(detail)
            canMerge = reason == nil
            disabledReason = reason
            mergeLine = Self.mergeLine(detail)
            canClose = detail.viewer.canClose || detail.viewer.canUpdate
            canReopen = false
        }
    }

    private static func isConflicting(_ detail: PullRequestDetail) -> Bool {
        detail.mergeability == .conflicting || detail.mergeStateStatus == .dirty
    }

    private static func disabledReason(_ detail: PullRequestDetail) -> String? {
        if !detail.viewer.canMerge { return "You don't have permission to merge this pull request." }
        if detail.isDraft || detail.mergeStateStatus == .draft { return "A draft can't be merged. Mark it ready for review first." }
        if isConflicting(detail) { return "This branch has conflicts that must be resolved first." }
        if detail.allowedMergeMethods.isEmpty { return "The repository allows no merge method." }
        return nil
    }

    private static func mergeLine(_ detail: PullRequestDetail) -> StatusLine {
        if isConflicting(detail) { return StatusLine(text: "This branch has conflicts that must be resolved", tone: .danger) }
        switch detail.mergeStateStatus {
        case .clean: return StatusLine(text: "No conflicts with the base branch", tone: .success)
        case .blocked: return StatusLine(text: "Merging is blocked until required reviews or checks pass", tone: .warning)
        case .behind: return StatusLine(text: "This branch is out of date with the base branch", tone: .warning)
        case .unstable: return StatusLine(text: "Mergeable, with failing checks that aren't required", tone: .warning)
        case .draft: return StatusLine(text: "This pull request is still a draft", tone: .neutral)
        case .dirty: return StatusLine(text: "This branch has conflicts that must be resolved", tone: .danger)
        case .unknown:
            return detail.mergeability == .mergeable
                ? StatusLine(text: "No conflicts with the base branch", tone: .success)
                : StatusLine(text: "Checking whether this branch can merge…", tone: .neutral)
        }
    }

    private static func reviewLine(_ detail: PullRequestDetail) -> StatusLine {
        switch detail.reviewDecision {
        case .approved: return StatusLine(text: "Changes approved", tone: .success)
        case .changesRequested: return StatusLine(text: "Changes requested", tone: .danger)
        case .none:
            let waiting = detail.reviewers.filter { $0.status == .requested }.count
            if waiting > 0 {
                return StatusLine(text: "Waiting on \(waiting) \(waiting == 1 ? "reviewer" : "reviewers")", tone: .warning)
            }
            return StatusLine(text: detail.reviewers.isEmpty ? "No reviews requested" : "No decision yet", tone: .neutral)
        }
    }
}

// MARK: - Threads outside the timeline

nonisolated extension PullRequestDetail {
    /// Threads no review in the timeline names.
    var unattachedThreads: [ReviewThread] {
        let attached = Set(timeline.flatMap { item -> [String] in
            if case .review(let review) = item { return review.threadIDs }
            return []
        })
        return threads.filter { !attached.contains($0.id) }
    }
}
