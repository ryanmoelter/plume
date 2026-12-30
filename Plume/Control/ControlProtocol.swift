#if DEBUG
import CoreGraphics
import Foundation

/// The control server's wire vocabulary: one NDJSON request per line, one
/// response per line, correlated by `id`. Rects and points are top-left
/// content-view coordinates. `docs/control-server.md` is the reference.
nonisolated struct ControlServerRequest: Decodable {
    let id: String
    let command: ControlCommand

    private enum CodingKeys: String, CodingKey { case id, command }

    init(id: String, command: ControlCommand) {
        self.id = id
        self.command = command
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        let name = try container.decode(String.self, forKey: .command)
        switch name {
        case "list": command = .list(try ListParams(from: decoder))
        case "describe": command = .describe(try TargetParams(from: decoder).target)
        case "invoke": command = .invoke(try TargetParams(from: decoder).target)
        case "setValue": command = .setValue(try SetValueParams(from: decoder))
        case "readText": command = .readText(try TargetParams(from: decoder).target)
        case "clickSpan": command = .clickSpan(try ClickSpanParams(from: decoder))
        case "click": command = .click(try ClickParams(from: decoder))
        case "pointerDrag": command = .pointerDrag(try PointerDragParams(from: decoder))
        case "scroll": command = .scroll(try ScrollParams(from: decoder))
        case "screenshot": command = .screenshot(try ScreenshotParams(from: decoder))
        case "recordStart": command = .recordStart(try RecordStartParams(from: decoder))
        case "recordStop": command = .recordStop
        case "hierarchy": command = .hierarchy(try HierarchyParams(from: decoder))
        case "hover": command = .hover(try HoverParams(from: decoder))
        case "clear": command = .clear(try ClearParams(from: decoder))
        case "drag": command = .drag(try DragParams(from: decoder))
        case "dragStep": command = .dragStep(try DragStepParams(from: decoder))
        case "key": command = .key(try KeyParams(from: decoder))
        case "menu": command = .menu
        case "windowSize": command = .windowSize(try WindowSizeParams(from: decoder))
        case "selection": command = .selection
        case "selectText": command = .selectText(try SelectTextParams(from: decoder))
        case "tasks": command = .tasks
        case "selectTask": command = .selectTask(try SelectTaskParams(from: decoder))
        case "appendTurn": command = .appendTurn(try AppendTurnParams(from: decoder))
        case "resize": command = .resize(try ResizeParams(from: decoder))
        case "scrollChat": command = .scrollChat(try ScrollChatParams(from: decoder))
        case "tab.move": command = .moveTab(try TabMoveParams(from: decoder))
        case "tab.split": command = .splitTab(try TabMoveParams(from: decoder))
        case "sidebar.reveal": command = .revealInSidebar(try SidebarRevealParams(from: decoder))
        case "tab.status": command = .setTabStatus(try TabStatusParams(from: decoder))
        case "tab.title": command = .setTabTitle(try TabTitleParams(from: decoder))
        case "task.rename": command = .renameTask(try TaskRenameParams(from: decoder))
        case "child-session.list": command = .listChildSessions(try ChildSessionProposalsParams(from: decoder))
        case "terminal.read": command = .readTerminal(try TerminalParams(from: decoder))
        case "terminal.paste": command = .pasteTerminal(try TerminalParams(from: decoder))
        case "child-session.start": command = .startChildSession(try ChildSessionStartParams(from: decoder))
        case "child-session.report": command = .reportChildSession(try ChildSessionReportParams(from: decoder))
        case "child-session.propose": command = .proposeChildSession(try ChildSessionProposeParams(from: decoder))
        case "child-session.proposals": command = .listChildSessionProposals(try ChildSessionProposalsParams(from: decoder))
        case "child-session.proposal.start": command = .startChildSessionProposal(try ChildSessionProposalParams(from: decoder))
        case "child-session.proposal.dismiss": command = .dismissChildSessionProposal(try ChildSessionProposalParams(from: decoder))
        case "child-session.offer": command = .offerChildSession(try ChildSessionProposeParams(from: decoder))
        case "child-session.offers": command = .listChildSessionOffers(try ChildSessionProposalsParams(from: decoder))
        case "child-session.offer.answer": command = .answerChildSessionOffer(try ChildSessionOfferAnswerParams(from: decoder))
        case "child-session.close": command = .closeChildSession(try ChildSessionCloseParams(from: decoder))
        case "child-session.message": command = .messageChildSession(try ChildSessionMessageParams(from: decoder))
        case "child-session.take-held": command = .takeHeldChildSessionNotes(try ChildSessionProposalsParams(from: decoder))
        case "agent-message.wait": command = .waitAgentMessage(try AgentMessageWaitParams(from: decoder))
        case "injectUsage": command = .injectUsage(try InjectUsageParams(from: decoder))
        case "injectTurnEnd": command = .injectTurnEnd(try InjectTurnEndParams(from: decoder))
        case "markTurnCutOff": command = .markTurnCutOff(try MarkTurnCutOffParams(from: decoder))
        case "scrollTo": command = .scrollTo(try ScrollToParams(from: decoder))
        case "sidebar.width": command = .sidebarWidth(try SidebarWidthParams(from: decoder))
        case "appearance": command = .appearance(try AppearanceParams(from: decoder))
        case "activate": command = .activate(try ActivateParams(from: decoder))
        case "menu.open": command = .openMenu(try MenuOpenParams(from: decoder))
        case "menu.items": command = .menuItems
        case "menu.pick": command = .pickMenuItem(try MenuPickParams(from: decoder))
        case "menu.close": command = .closeMenus
        case "menu.screenshot": command = .menuScreenshot(try MenuScreenshotParams(from: decoder))
        case "markdown.open": command = .openMarkdown(try MarkdownOpenParams(from: decoder))
        case "markdown.state": command = .markdownState(try MarkdownTabParams(from: decoder))
        case "markdown.save": command = .saveMarkdown(try MarkdownTabParams(from: decoder))
        case "markdown.alert": command = .markdownAlert(try MarkdownAlertParams(from: decoder))
        case "markdown.undo": command = .undoMarkdown(try MarkdownTabParams(from: decoder))
        case "markdown.redo": command = .redoMarkdown(try MarkdownTabParams(from: decoder))
        case "file.zoom": command = .zoomFile(try FileZoomParams(from: decoder))
        case "review.open": command = .openReview(try ReviewOpenParams(from: decoder))
        case "composer.undo": command = .undoComposer
        case "composer.redo": command = .redoComposer
        case "web.open": command = .openWeb(try WebOpenParams(from: decoder))
        case "web.state": command = .webState(try WebTabParams(from: decoder))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .command, in: container, debugDescription: "unknown command \"\(name)\""
            )
        }
    }
}

nonisolated enum ControlCommand {
    case list(ListParams)
    case describe(ControlTarget)
    case invoke(ControlTarget)
    case setValue(SetValueParams)
    case readText(ControlTarget)
    case clickSpan(ClickSpanParams)
    case click(ClickParams)
    case pointerDrag(PointerDragParams)
    case scroll(ScrollParams)
    case screenshot(ScreenshotParams)
    case recordStart(RecordStartParams)
    case recordStop
    case hierarchy(HierarchyParams)
    case hover(HoverParams)
    case clear(ClearParams)
    case drag(DragParams)
    case dragStep(DragStepParams)
    case key(KeyParams)
    case menu
    case windowSize(WindowSizeParams)
    case selection
    case selectText(SelectTextParams)
    case tasks
    case selectTask(SelectTaskParams)
    case appendTurn(AppendTurnParams)
    case resize(ResizeParams)
    case scrollChat(ScrollChatParams)
    case moveTab(TabMoveParams)
    case splitTab(TabMoveParams)
    case revealInSidebar(SidebarRevealParams)
    case setTabStatus(TabStatusParams)
    case setTabTitle(TabTitleParams)
    case renameTask(TaskRenameParams)
    case listChildSessions(ChildSessionProposalsParams)
    case readTerminal(TerminalParams)
    case pasteTerminal(TerminalParams)
    case startChildSession(ChildSessionStartParams)
    case reportChildSession(ChildSessionReportParams)
    case proposeChildSession(ChildSessionProposeParams)
    case listChildSessionProposals(ChildSessionProposalsParams)
    case startChildSessionProposal(ChildSessionProposalParams)
    case dismissChildSessionProposal(ChildSessionProposalParams)
    case offerChildSession(ChildSessionProposeParams)
    case listChildSessionOffers(ChildSessionProposalsParams)
    case answerChildSessionOffer(ChildSessionOfferAnswerParams)
    case closeChildSession(ChildSessionCloseParams)
    case messageChildSession(ChildSessionMessageParams)
    case takeHeldChildSessionNotes(ChildSessionProposalsParams)
    case waitAgentMessage(AgentMessageWaitParams)
    case injectUsage(InjectUsageParams)
    case injectTurnEnd(InjectTurnEndParams)
    case markTurnCutOff(MarkTurnCutOffParams)
    case scrollTo(ScrollToParams)
    case sidebarWidth(SidebarWidthParams)
    case appearance(AppearanceParams)
    case activate(ActivateParams)
    case openMenu(MenuOpenParams)
    case menuItems
    case pickMenuItem(MenuPickParams)
    case closeMenus
    case menuScreenshot(MenuScreenshotParams)
    case openMarkdown(MarkdownOpenParams)
    case markdownState(MarkdownTabParams)
    case saveMarkdown(MarkdownTabParams)
    case markdownAlert(MarkdownAlertParams)
    case undoMarkdown(MarkdownTabParams)
    case redoMarkdown(MarkdownTabParams)
    case zoomFile(FileZoomParams)
    case openReview(ReviewOpenParams)
    case undoComposer
    case redoComposer
    case openWeb(WebOpenParams)
    case webState(WebTabParams)
}

/// Scrolls the scroll view under `target` until the control is visible, or
/// scrolls one scroll view to an `edge` (`top` or `bottom`), to an `offset`
/// from its top, or `by` a signed distance (positive is down). `within` names
/// a control inside the scroll view to use; without it, the window's largest
/// scroll view.
nonisolated struct ScrollToParams: Decodable, Equatable {
    var target: ControlTarget?
    var edge: String?
    var offset: Double?
    var by: Double?
    var within: ControlTarget?
    var windowNumber: Int?

    enum Destination: Equatable {
        case control(ControlTarget)
        case top
        case bottom
        case offset(Double)
        case by(Double)
    }

    func destination() throws -> Destination {
        let given = [target != nil, edge != nil, offset != nil, by != nil].filter { $0 }.count
        guard given == 1 else {
            throw ControlError.badParams(given == 0
                ? "scrollTo needs a target, an edge, an offset or by"
                : "scrollTo takes one of target, edge, offset and by")
        }
        if let target {
            guard within == nil else { throw ControlError.badParams("scrollTo finds a target's own scroll view; within goes with edge, offset or by") }
            return .control(target)
        }
        if let offset { return .offset(offset) }
        if let by { return .by(by) }
        switch edge {
        case "top": return .top
        case "bottom": return .bottom
        default: throw ControlError.badParams("edge is top or bottom")
        }
    }
}

/// The scroll view's position after a `scrollTo`, in points from the top of
/// its document.
nonisolated struct ScrollToResult: Codable, Equatable {
    var offset: Double
    var maxOffset: Double
    var visibleHeight: Double
    var documentHeight: Double
    var frame: Rect
}

/// Sets the sidebar's width, clamped to its range. Without `width`, reads it.
nonisolated struct SidebarWidthParams: Decodable, Equatable {
    var width: Double?
    /// Expands a collapsed sidebar before `width` applies.
    var expand: Bool?
    var windowNumber: Int?
}

/// `width` is 0 while `isCollapsed`.
nonisolated struct SidebarWidthResult: Codable, Equatable {
    var width: Double
    var isCollapsed: Bool
    var requested: Double?
    var minimum: Double
    var maximum: Double
}

/// Sets the window's content size, in points. With `live`, the size steps
/// from the current one to the requested one inside a live resize, the way
/// dragging the window's edge does: `viewWillStartLiveResize`, `steps`
/// sizes, then `viewDidEndLiveResize`.
nonisolated struct ResizeParams: Decodable, Equatable {
    static let stepLimit = 120

    var width: Double
    var height: Double
    var windowNumber: Int?
    var live: Bool = false
    var steps: Int = 8
    /// Seconds between live steps, so each one gets a run-loop pass.
    var stepDelay: Double = 0.016

    private enum CodingKeys: String, CodingKey { case width, height, windowNumber, live, steps, stepDelay }

    init(width: Double, height: Double, windowNumber: Int? = nil, live: Bool = false, steps: Int = 8, stepDelay: Double = 0.016) {
        self.width = width
        self.height = height
        self.windowNumber = windowNumber
        self.live = live
        self.steps = min(max(steps, 1), Self.stepLimit)
        self.stepDelay = min(max(stepDelay, 0), 1)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            width: try c.decode(Double.self, forKey: .width),
            height: try c.decode(Double.self, forKey: .height),
            windowNumber: try c.decodeIfPresent(Int.self, forKey: .windowNumber),
            live: try c.decodeIfPresent(Bool.self, forKey: .live) ?? false,
            steps: try c.decodeIfPresent(Int.self, forKey: .steps) ?? 8,
            stepDelay: try c.decodeIfPresent(Double.self, forKey: .stepDelay) ?? 0.016
        )
    }
}

nonisolated struct ResizeResult: Codable, Equatable {
    var windowNumber: Int
    /// The content size the window ended at, which AppKit clamps to the
    /// window's minimum and maximum.
    var width: Double
    var height: Double
    /// Every content size set along the way; one entry unless `live`.
    var sizes: [Size]
    var live: Bool
    var timing: ResizeTiming?
}

/// Milliseconds per resize step; `ResizeStepTimer` says what each measures.
nonisolated struct ResizeTiming: Codable, Equatable {
    var forcedMs: [Double]
    var busyMs: [Double]
    var cpuMs: [Double]
    var forced: Summary
    var busy: Summary
    var cpu: Summary

    nonisolated struct Summary: Codable, Equatable {
        var median: Double
        var p90: Double
        var max: Double

        init(_ values: [Double]) {
            let sorted = values.sorted()
            func at(_ fraction: Double) -> Double {
                sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * fraction).rounded()))]
            }
            median = at(0.5)
            p90 = at(0.9)
            max = sorted.last ?? 0
        }
    }

    init(forcedMs: [Double], busyMs: [Double], cpuMs: [Double]) {
        self.forcedMs = forcedMs.map { ($0 * 100).rounded() / 100 }
        self.busyMs = busyMs.map { ($0 * 100).rounded() / 100 }
        self.cpuMs = cpuMs.map { ($0 * 100).rounded() / 100 }
        forced = Summary(self.forcedMs)
        busy = Summary(self.busyMs)
        cpu = Summary(self.cpuMs)
    }
}

/// Selects `task` and measures the switch with `SwitchLatencyProbe`,
/// `repeat` times. With `from`, each round first selects `from`, unmeasured,
/// so every measured switch starts from the same task. Tasks match by id,
/// then by exact title, then by a unique title substring, ignoring case.
nonisolated struct SelectTaskParams: Decodable, Equatable {
    static let repeatLimit = 200

    var task: String
    var from: String?
    var repeatCount: Int = 1
    /// Seconds a switch may take to place rows before it counts as timed out.
    var timeout: Double = 5
    /// Seconds to wait after each switch, so work it deferred doesn't land
    /// in the next one's measurement.
    var settle: Double = 0.3
    var via: Via = .selection
    /// With `via: click`, milliseconds between the mouse-down and the mouse-up.
    var holdMs: Double?

    nonisolated enum Via: String, Decodable, Equatable {
        /// Sets the selection directly; the clock starts at the change.
        case selection
        /// Posts a click on the task's sidebar row; the clock starts at the
        /// mouse-down.
        case click
    }

    private enum CodingKeys: String, CodingKey {
        case task, from, timeout, settle, via, holdMs
        case repeatCount = "repeat"
    }

    init(task: String, from: String? = nil, repeatCount: Int = 1, timeout: Double = 5, settle: Double = 0.3, via: Via = .selection, holdMs: Double? = nil) {
        self.via = via
        self.holdMs = holdMs.map { max($0, 0) }
        self.task = task
        self.from = from
        self.repeatCount = min(max(repeatCount, 1), Self.repeatLimit)
        self.timeout = max(timeout, 0.1)
        self.settle = max(settle, 0)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            task: try c.decode(String.self, forKey: .task),
            from: try c.decodeIfPresent(String.self, forKey: .from),
            repeatCount: try c.decodeIfPresent(Int.self, forKey: .repeatCount) ?? 1,
            timeout: try c.decodeIfPresent(Double.self, forKey: .timeout) ?? 5,
            settle: try c.decodeIfPresent(Double.self, forKey: .settle) ?? 0.3,
            via: try c.decodeIfPresent(Via.self, forKey: .via) ?? .selection,
            holdMs: try c.decodeIfPresent(Double.self, forKey: .holdMs)
        )
    }
}

/// Appends a synthetic prompt and reply to the selected task's transcript,
/// `repeat` times, and measures each until the prompt's row is on screen.
nonisolated struct AppendTurnParams: Decodable, Equatable {
    static let repeatLimit = 200

    var repeatCount: Int = 1
    /// Seconds an append may take to show its row before it counts as timed out.
    var timeout: Double = 15
    /// Seconds to wait after each append, so its trailing work stays out of
    /// the next one's measurement.
    var settle: Double = 1
    /// Whether a reply is written with each prompt, in the same write.
    var reply = true

    private enum CodingKeys: String, CodingKey {
        case timeout, settle, reply
        case repeatCount = "repeat"
    }

    init(repeatCount: Int = 1, timeout: Double = 15, settle: Double = 1, reply: Bool = true) {
        self.repeatCount = min(max(repeatCount, 1), Self.repeatLimit)
        self.timeout = max(timeout, 0.1)
        self.settle = max(settle, 0)
        self.reply = reply
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            repeatCount: try c.decodeIfPresent(Int.self, forKey: .repeatCount) ?? 1,
            timeout: try c.decodeIfPresent(Double.self, forKey: .timeout) ?? 15,
            settle: try c.decodeIfPresent(Double.self, forKey: .settle) ?? 1,
            reply: try c.decodeIfPresent(Bool.self, forKey: .reply) ?? true
        )
    }
}

/// Scrolls the focused chat list at `speed` points per second, to `to` (`"top"`
/// or `"bottom"`) or `by` signed points, and times every frame on the way.
/// `to` and `by` are kept raw so a request naming both reaches the backend and
/// fails as bad params rather than as a malformed request.
nonisolated struct ScrollChatParams: Decodable, Equatable {
    nonisolated enum Destination: Equatable {
        case top
        case bottom
        case by(Double)
    }

    nonisolated enum ClockChoice: Equatable {
        case auto
        case timer
    }

    var to: String?
    var by: Double?
    var speed: Double = 4000
    /// Seconds to keep measuring once the destination is reached.
    var settle: Double = 0.3
    var maxSeconds: Double = 30
    /// How many of the longest frame intervals to itemize.
    var worst: Int = 5
    /// `"auto"` or `"timer"`, kept raw like `to` so a bad value fails as bad params.
    var clock: String = "auto"

    private enum CodingKeys: String, CodingKey { case to, by, speed, settle, maxSeconds, worst, clock }

    init(
        to: String? = nil, by: Double? = nil, speed: Double = 4000, settle: Double = 0.3, maxSeconds: Double = 30,
        worst: Int = 5, clock: String = "auto"
    ) {
        self.clock = clock
        self.to = to
        self.by = by
        self.speed = max(speed, 1)
        self.settle = max(settle, 0)
        self.maxSeconds = min(max(maxSeconds, 0.1), 300)
        self.worst = min(max(worst, 0), 100)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            to: try c.decodeIfPresent(String.self, forKey: .to),
            by: try c.decodeIfPresent(Double.self, forKey: .by),
            speed: try c.decodeIfPresent(Double.self, forKey: .speed) ?? 4000,
            settle: try c.decodeIfPresent(Double.self, forKey: .settle) ?? 0.3,
            maxSeconds: try c.decodeIfPresent(Double.self, forKey: .maxSeconds) ?? 30,
            worst: try c.decodeIfPresent(Int.self, forKey: .worst) ?? 5,
            clock: try c.decodeIfPresent(String.self, forKey: .clock) ?? "auto"
        )
    }

    func clockChoice() throws -> ClockChoice {
        switch clock {
        case "auto": return .auto
        case "timer": return .timer
        default: throw ControlError.badParams("clock must be \"auto\" or \"timer\", not \"\(clock)\"")
        }
    }

    func destination() throws -> Destination {
        switch (to, by) {
        case (nil, nil), ("top"?, nil): return .top
        case ("bottom"?, nil): return .bottom
        case (nil, let points?): return .by(points)
        case (_?, _?): throw ControlError.badParams("scrollChat takes to or by, not both")
        case (let other?, nil): throw ControlError.badParams("to must be \"top\" or \"bottom\", not \"\(other)\"")
        }
    }
}

nonisolated struct TaskDescription: Codable, Equatable {
    var id: String
    var title: String
    var isSelected: Bool
    /// The focused tab's kind, nil for a task with no tabs.
    var tabKind: String?
    /// Whether the focused tab has a transcript, so a switch to it waits for
    /// chat rows rather than ending with its first turn.
    var expectsRows: Bool
    /// Pane by pane, in strip order, so a driver can name a tab for
    /// `drag text=plume-tab:<id>` or `tab.move`.
    var tabs: [TabDescription] = []
}

nonisolated struct TabDescription: Codable, Equatable {
    var id: String
    var title: String
    var kind: String
    var paneIndex: Int
}

nonisolated struct TaskListResult: Codable, Equatable {
    var tasks: [TaskDescription]
    /// The hidden task behind the sidebar's Reviews row, which `tasks`
    /// leaves out. Nil until something first opens it.
    var reviewsSurface: TaskDescription?
}

/// Resolves a `selectTask` query against the window's tasks.
nonisolated enum TaskQuery {
    static func match(_ query: String, in tasks: [(id: UUID, title: String)]) throws -> UUID {
        if let id = UUID(uuidString: query), tasks.contains(where: { $0.id == id }) { return id }
        let exact = tasks.filter { $0.title.caseInsensitiveCompare(query) == .orderedSame }
        if exact.count == 1 { return exact[0].id }
        let partial = tasks.filter { $0.title.localizedCaseInsensitiveContains(query) }
        switch partial.count {
        case 1: return partial[0].id
        case 0: throw ControlError.notFound("task \"\(query)\"")
        default: throw ControlError.badParams("\(partial.count) tasks match \"\(query)\"; pass an id")
        }
    }
}

/// A Fable window and a credit reading for the sidebar's quota row, as if the
/// `get_usage` had reported them, and 5h and 7d windows and a hit limit as if
/// the stream had. Amounts are dollars; an omitted Fable or credit reading is
/// cleared, while an omitted window or limit keeps what is shown. The
/// readings never reach disk, but `alwaysShow` sets the real, persisted
/// setting. For Codex and Antigravity, only the 5h and 7d windows can be set.
nonisolated struct InjectUsageParams: Decodable, Equatable {
    /// An `AgentProviderKind` raw value; Claude without one. A call with no
    /// reading ends that provider's injection, or every provider's when it
    /// names none.
    var provider: String?
    /// 0–1, like the stream's `utilization`.
    var fable: Double?
    var fableResetsInHours: Double?
    var creditUsed: Double?
    var creditLimit: Double?
    var creditBalance: Double?
    var creditResetsInDays: Double?
    var isUsingOverage: Bool?
    /// Sets the persisted "Always show credit and Fable quota" setting.
    var alwaysShow: Bool?
    /// Drops the 5h and 7d windows, as for a row only `get_usage` has
    /// reported to. Injected like the readings, so never persisted.
    var clearWindows: Bool?
    /// 0–1, like `fable`.
    var fiveHour: Double?
    var fiveHourResetsInHours: Double?
    var sevenDay: Double?
    var sevenDayResetsInHours: Double?
    /// `five_hour` or `seven_day` to hit that limit, as a `rejected`
    /// `rate_limit_event` would; `none` to lift a hit limit.
    var limitHit: String?
    /// Fractional, so a countdown can run out in seconds. Without it the
    /// limit resets with its window.
    var limitResetsInMinutes: Double?

    var promoMultiplier: Double?
    var promoStartedHoursAgo: Double?
    var promoEndsInHours: Double?

    static let limitTypes: Set<String> = ["five_hour", "seven_day"]
    static let noLimit = "none"

    /// Without any, an `injectUsage` ends the injection instead.
    var hasReadings: Bool {
        fable != nil || creditUsed != nil || creditLimit != nil || creditBalance != nil
            || isUsingOverage != nil || clearWindows == true
            || fiveHour != nil || sevenDay != nil || limitHit != nil || promoMultiplier != nil
    }

    /// The provider the readings are for.
    func providerKind() throws -> AgentProviderKind {
        guard let provider else { return .claudeCode }
        guard let kind = AgentProviderKind(rawValue: provider) else {
            throw ControlError.badParams("provider is \(AgentProviderKind.allCases.map(\.rawValue).joined(separator: ", "))")
        }
        return kind
    }

    private var hasClaudeOnlyParams: Bool {
        fable != nil || fableResetsInHours != nil || creditUsed != nil || creditLimit != nil || creditBalance != nil
            || creditResetsInDays != nil || isUsingOverage != nil || alwaysShow != nil || limitHit != nil
            || limitResetsInMinutes != nil || promoMultiplier != nil || promoStartedHoursAgo != nil || promoEndsInHours != nil
    }

    func validate() throws {
        if try providerKind() != .claudeCode, hasClaudeOnlyParams {
            throw ControlError.badParams("only fiveHour, sevenDay, their reset times and clearWindows apply to \(provider ?? "")")
        }
        if promoMultiplier != nil || promoStartedHoursAgo != nil || promoEndsInHours != nil {
            guard let promoMultiplier, promoMultiplier.isFinite, promoMultiplier > 1,
                  let ago = promoStartedHoursAgo, let remaining = promoEndsInHours,
                  (ago * 3600).isFinite, (remaining * 3600).isFinite, -ago < remaining else {
                throw ControlError.badParams("a promotion needs promoMultiplier > 1 and both hour offsets with start before end")
            }
        }
        for (name, utilization) in [("fable", fable), ("fiveHour", fiveHour), ("sevenDay", sevenDay)] {
            if let utilization, !(0...1).contains(utilization) {
                throw ControlError.badParams("\(name) is a 0–1 utilization")
            }
        }
        if fableResetsInHours != nil, fable == nil {
            throw ControlError.badParams("fableResetsInHours needs fable")
        }
        if fiveHourResetsInHours != nil, fiveHour == nil {
            throw ControlError.badParams("fiveHourResetsInHours needs fiveHour")
        }
        if sevenDayResetsInHours != nil, sevenDay == nil {
            throw ControlError.badParams("sevenDayResetsInHours needs sevenDay")
        }
        if clearWindows == true, fiveHour != nil || sevenDay != nil {
            throw ControlError.badParams("clearWindows drops the windows fiveHour and sevenDay set")
        }
        if let limitHit, limitHit != Self.noLimit, !Self.limitTypes.contains(limitHit) {
            throw ControlError.badParams("limitHit is five_hour, seven_day or none")
        }
        if let limitResetsInMinutes {
            guard let limitHit, Self.limitTypes.contains(limitHit) else {
                throw ControlError.badParams("limitResetsInMinutes needs limitHit five_hour or seven_day")
            }
            guard limitResetsInMinutes > 0 else {
                throw ControlError.badParams("limitResetsInMinutes must be positive")
            }
        }
        if let creditResetsInDays {
            guard creditUsed != nil || creditLimit != nil || creditBalance != nil else {
                throw ControlError.badParams("creditResetsInDays needs a credit reading")
            }
            guard creditResetsInDays > 0 else {
                throw ControlError.badParams("creditResetsInDays must be positive")
            }
        }
    }

    /// Dollars to cents, or nil for an amount no `Int` holds.
    static func cents(_ dollars: Double?) -> Int? {
        dollars.flatMap { Int(exactly: ($0 * 100).rounded()) }
    }
}

/// `matching` selects one span. `from` and `to` select from the start of
/// `from` to the end of the first `to` after it.
nonisolated struct SelectTextParams: Decodable, Equatable {
    var matching: String?
    var from: String?
    var to: String?
    var occurrence: Int = 0

    private enum CodingKeys: String, CodingKey { case matching, from, to, occurrence }

    init(matching: String? = nil, from: String? = nil, to: String? = nil, occurrence: Int = 0) {
        self.matching = matching
        self.from = from
        self.to = to
        self.occurrence = occurrence
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        matching = try c.decodeIfPresent(String.self, forKey: .matching)
        from = try c.decodeIfPresent(String.self, forKey: .from)
        to = try c.decodeIfPresent(String.self, forKey: .to)
        occurrence = try c.decodeIfPresent(Int.self, forKey: .occurrence) ?? 0
    }
}

nonisolated struct SelectionPoint: Codable, Equatable {
    var pieceID: String
    var offset: Int
}

/// The focused chat's transcript selection. Empty strings and nil ends when
/// nothing is selected.
nonisolated struct SelectionResult: Codable, Equatable {
    var markdown: String
    var plainText: String
    var anchor: SelectionPoint?
    var focus: SelectionPoint?
}

/// A chord to press: a single character or a key name from
/// `SyntheticKey.named`, plus modifier names (`command`, `shift`, `option`,
/// `control`). An uppercase letter implies Shift.
nonisolated struct KeyParams: Decodable {
    var key: String
    var modifiers: [String] = []
    var windowNumber: Int?

    private enum CodingKeys: String, CodingKey { case key, modifiers, windowNumber }

    init(key: String, modifiers: [String] = [], windowNumber: Int? = nil) {
        self.key = key
        self.modifiers = modifiers
        self.windowNumber = windowNumber
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(String.self, forKey: .key)
        modifiers = try c.decodeIfPresent([String].self, forKey: .modifiers) ?? []
        windowNumber = try c.decodeIfPresent(Int.self, forKey: .windowNumber)
    }
}

/// `plumeID`, not `id`: the request envelope's `id` is the correlation id.
nonisolated struct ListParams: Decodable {
    var windowNumber: Int?
    var plumeID: String?
    var label: String?
}

nonisolated struct TargetParams: Decodable {
    var target: ControlTarget
}

nonisolated struct SetValueParams: Decodable {
    var target: ControlTarget
    var value: String
}

nonisolated struct ClickSpanParams: Decodable {
    var matching: String
    var target: ControlTarget?
    var occurrence: Int = 0

    private enum CodingKeys: String, CodingKey { case matching, target, occurrence }

    init(matching: String, target: ControlTarget? = nil, occurrence: Int = 0) {
        self.matching = matching
        self.target = target
        self.occurrence = occurrence
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        matching = try c.decode(String.self, forKey: .matching)
        target = try c.decodeIfPresent(ControlTarget.self, forKey: .target)
        occurrence = try c.decodeIfPresent(Int.self, forKey: .occurrence) ?? 0
    }
}

nonisolated struct ClickParams: Decodable {
    var x: Double
    var y: Double
    var windowNumber: Int?
    var clickCount: Int = 1
    /// Keys held through the click, named as `key` names them.
    var modifiers: [String] = []
    /// Milliseconds between the mouse-down and the mouse-up.
    var holdMs: Double?
    /// Times the click with `SwitchLatencyProbe`, from the mouse-down.
    var measure = false
    var timeout: Double = 5

    private enum CodingKeys: String, CodingKey { case x, y, windowNumber, clickCount, modifiers, holdMs, measure, timeout }

    init(x: Double, y: Double, windowNumber: Int? = nil, clickCount: Int = 1, holdMs: Double? = nil, measure: Bool = false, timeout: Double = 5) {
        self.x = x
        self.y = y
        self.windowNumber = windowNumber
        self.clickCount = clickCount
        self.holdMs = holdMs.map { max($0, 0) }
        self.measure = measure
        self.timeout = max(timeout, 0.1)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        x = try c.decode(Double.self, forKey: .x)
        y = try c.decode(Double.self, forKey: .y)
        windowNumber = try c.decodeIfPresent(Int.self, forKey: .windowNumber)
        clickCount = try c.decodeIfPresent(Int.self, forKey: .clickCount) ?? 1
        modifiers = try c.decodeIfPresent([String].self, forKey: .modifiers) ?? []
        holdMs = try c.decodeIfPresent(Double.self, forKey: .holdMs).map { max($0, 0) }
        measure = try c.decodeIfPresent(Bool.self, forKey: .measure) ?? false
        timeout = max(try c.decodeIfPresent(Double.self, forKey: .timeout) ?? 5, 0.1)
    }
}

/// Points are in top-left window coordinates, like `ClickParams`.
nonisolated struct PointerDragParams: Decodable {
    var fromX: Double
    var fromY: Double
    var toX: Double
    var toY: Double
    var windowNumber: Int?
    var clickCount: Int = 1
    var steps: Int = 10

    private enum CodingKeys: String, CodingKey { case fromX, fromY, toX, toY, windowNumber, clickCount, steps }

    init(fromX: Double, fromY: Double, toX: Double, toY: Double, windowNumber: Int? = nil, clickCount: Int = 1, steps: Int = 10) {
        self.fromX = fromX
        self.fromY = fromY
        self.toX = toX
        self.toY = toY
        self.windowNumber = windowNumber
        self.clickCount = clickCount
        self.steps = steps
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fromX = try c.decode(Double.self, forKey: .fromX)
        fromY = try c.decode(Double.self, forKey: .fromY)
        toX = try c.decode(Double.self, forKey: .toX)
        toY = try c.decode(Double.self, forKey: .toY)
        windowNumber = try c.decodeIfPresent(Int.self, forKey: .windowNumber)
        clickCount = try c.decodeIfPresent(Int.self, forKey: .clickCount) ?? 1
        steps = try c.decodeIfPresent(Int.self, forKey: .steps) ?? 10
    }
}

/// `dx` and `dy` are the whole gesture's `scrollingDeltaX`/`scrollingDeltaY`:
/// whole points for `trackpad`, whole notches for `wheel`. A positive `dy`
/// moves the fingers down.
nonisolated struct ScrollParams: Decodable, Equatable {
    static let stepLimit = 100
    static let pointLimit = 10_000.0

    var target: ControlTarget?
    var x: Double?
    var y: Double?
    var dx: Double = 0
    var dy: Double = 0
    var windowNumber: Int?
    var kind: String = "trackpad"
    var steps: Int = 10

    private enum CodingKeys: String, CodingKey { case target, x, y, dx, dy, windowNumber, kind, steps }

    init(
        target: ControlTarget? = nil, x: Double? = nil, y: Double? = nil, dx: Double = 0, dy: Double = 0,
        windowNumber: Int? = nil, kind: String = "trackpad", steps: Int = 10
    ) {
        self.target = target
        self.x = x
        self.y = y
        self.dx = dx
        self.dy = dy
        self.windowNumber = windowNumber
        self.kind = kind
        self.steps = steps
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            target: try c.decodeIfPresent(ControlTarget.self, forKey: .target),
            x: try c.decodeIfPresent(Double.self, forKey: .x),
            y: try c.decodeIfPresent(Double.self, forKey: .y),
            dx: try c.decodeIfPresent(Double.self, forKey: .dx) ?? 0,
            dy: try c.decodeIfPresent(Double.self, forKey: .dy) ?? 0,
            windowNumber: try c.decodeIfPresent(Int.self, forKey: .windowNumber),
            kind: try c.decodeIfPresent(String.self, forKey: .kind) ?? "trackpad",
            steps: try c.decodeIfPresent(Int.self, forKey: .steps) ?? 10
        )
    }

    enum Aim: Equatable {
        case target(ControlTarget)
        case point(x: Double, y: Double)
    }

    func aim() throws -> Aim {
        switch (target, x, y) {
        case (let target?, nil, nil): return .target(target)
        case (nil, let x?, let y?):
            guard x.isFinite, y.isFinite else { throw ControlError.badParams("x and y must be finite") }
            return .point(x: x, y: y)
        case (_?, _, _): throw ControlError.badParams("scroll takes target or x and y, not both")
        default: throw ControlError.badParams("scroll needs a target, or x and y")
        }
    }

    func gesture() throws -> [SyntheticScroll.Event] {
        guard dx.isFinite, dy.isFinite else { throw ControlError.badParams("dx and dy must be finite") }
        switch kind {
        case "trackpad":
            guard (1...Self.stepLimit).contains(steps) else { throw ControlError.badParams("steps must be 1–\(Self.stepLimit)") }
            guard abs(dx) <= Self.pointLimit, abs(dy) <= Self.pointLimit else {
                throw ControlError.badParams("dx and dy are at most \(Int(Self.pointLimit)) points")
            }
            let (pointsX, pointsY) = (Int(dx.rounded()), Int(dy.rounded()))
            guard pointsX != 0 || pointsY != 0 else { throw ControlError.badParams("scroll needs a dx or dy of at least one point") }
            return SyntheticScroll.trackpad(dx: pointsX, dy: pointsY, steps: steps)
        case "wheel":
            guard dx == dx.rounded(), dy == dy.rounded() else { throw ControlError.badParams("a wheel scrolls whole notches") }
            guard abs(dx) <= Double(Self.stepLimit), abs(dy) <= Double(Self.stepLimit) else {
                throw ControlError.badParams("dx and dy are at most \(Self.stepLimit) notches")
            }
            guard dx != 0 || dy != 0 else { throw ControlError.badParams("scroll needs a dx or dy") }
            return SyntheticScroll.wheel(dx: Int(dx), dy: Int(dy))
        default:
            throw ControlError.badParams("kind must be \"trackpad\" or \"wheel\", not \"\(kind)\"")
        }
    }
}

/// Either a `target` or an `x`/`y` point; the point wins when both are given.
nonisolated struct HoverParams: Decodable {
    var target: ControlTarget?
    var x: Double?
    var y: Double?
    var windowNumber: Int?
}

/// What to put on the drag pasteboard, and where to drop it. Either a
/// `target` or an `x`/`y` point names the destination; the point wins when
/// both are given.
nonisolated struct DragParams: Decodable {
    /// Absolute paths, offered as `public.file-url` — a Finder drag.
    var files: [String]?
    /// Offered as `public.utf8-plain-text`, which is what SwiftUI's
    /// `.draggable(String)` puts on the pasteboard.
    var text: String?
    /// Records a Plume `text` payload as the in-app drag first, the way a
    /// real drag source does, so the replay draws feedback and takes the
    /// drop's in-app path instead of loading the payload.
    var inApp: Bool?
    var target: ControlTarget?
    var x: Double?
    var y: Double?
    var windowNumber: Int?
}

/// Every step of the `NSDraggingDestination` handshake, so a drop that
/// highlights and then does nothing is distinguishable from one that was
/// never offered.
nonisolated struct DragResult: Encodable {
    var dropped: Bool
    /// The step that refused, or nil when the drop landed.
    var refusedAt: String?
    /// The class name of the view that answered, or nil when no view under
    /// the point accepts the offered types.
    var view: String?
    var entered: [String]?
    var updated: [String]?
    var prepared: Bool?
    var performed: Bool?
    /// `InAppDrag`'s item and feedback state after `draggingUpdated`, and
    /// after the drop.
    var feedbackAfterUpdate: [String]?
    var feedbackAfterDrop: [String]?
    /// Every drag destination in the window. Reported when the request named
    /// no point, which is how to ask what the window will accept and where.
    var destinations: [DragDestination]?
}

/// One step of a replayed in-app drag, which stays in flight between calls.
nonisolated struct DragStepParams: Decodable {
    enum Phase: String, Decodable {
        /// Picks up `text` from `target`, at its center or at `x`, `y`.
        case begin
        /// Carries it to `target`'s center or to `x`, `y`, over `seconds`.
        case move
        case drop
        /// Ends the drag as Esc does.
        case cancel
    }

    var phase: Phase
    /// A Plume payload, such as `plume-tab:<id>`.
    var text: String?
    var target: ControlTarget?
    var x: Double?
    var y: Double?
    var seconds: Double?
    var windowNumber: Int?
}

nonisolated struct DragStepResult: Encodable {
    /// The view under the pointer that takes the drag, or nil when none does.
    var view: String?
    /// What that view last answered: empty when it refuses the drag.
    var operation: [String]
    /// Whether a `drop` landed.
    var dropped: Bool?
    /// What `InAppDrag` draws after the step.
    var feedback: [String]
}

nonisolated struct DragDestination: Encodable {
    var view: String
    var frame: Rect
    var types: [String]
}

nonisolated struct ClearParams: Decodable {
    /// Clears every driven window when nil.
    var windowNumber: Int?
}

nonisolated struct ScreenshotParams: Decodable {
    var path: String?
    var target: ControlTarget?
    var windowNumber: Int?
}

/// Out-of-range `fps` and `maxSeconds` are clamped rather than refused, so
/// a forgotten recording always ends within `RecordStartParams.secondsLimit`.
nonisolated struct RecordStartParams: Decodable, Equatable {
    static let fpsRange = 1...60
    static let secondsLimit = 300.0

    var path: String?
    var target: ControlTarget?
    var windowNumber: Int?
    var fps: Int = 30
    var maxSeconds: Double = 30

    private enum CodingKeys: String, CodingKey { case path, target, windowNumber, fps, maxSeconds }

    init(path: String? = nil, target: ControlTarget? = nil, windowNumber: Int? = nil, fps: Int = 30, maxSeconds: Double = 30) {
        self.path = path
        self.target = target
        self.windowNumber = windowNumber
        self.fps = min(max(fps, Self.fpsRange.lowerBound), Self.fpsRange.upperBound)
        self.maxSeconds = min(max(maxSeconds, 0.1), Self.secondsLimit)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            path: try c.decodeIfPresent(String.self, forKey: .path),
            target: try c.decodeIfPresent(ControlTarget.self, forKey: .target),
            windowNumber: try c.decodeIfPresent(Int.self, forKey: .windowNumber),
            fps: try c.decodeIfPresent(Int.self, forKey: .fps) ?? 30,
            maxSeconds: try c.decodeIfPresent(Double.self, forKey: .maxSeconds) ?? 30
        )
    }
}

nonisolated enum HierarchyFormat: String, Codable {
    case text, json
}

nonisolated struct HierarchyParams: Decodable {
    var windowNumber: Int?
    var target: ControlTarget?
    var format: HierarchyFormat = .text
    /// Characters of text kept per node; 0 keeps everything.
    var textLimit: Int = 200

    private enum CodingKeys: String, CodingKey { case windowNumber, target, format, textLimit }

    init(windowNumber: Int? = nil, target: ControlTarget? = nil, format: HierarchyFormat = .text, textLimit: Int = 200) {
        self.windowNumber = windowNumber
        self.target = target
        self.format = format
        self.textLimit = textLimit
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        windowNumber = try c.decodeIfPresent(Int.self, forKey: .windowNumber)
        target = try c.decodeIfPresent(ControlTarget.self, forKey: .target)
        format = try c.decodeIfPresent(HierarchyFormat.self, forKey: .format) ?? .text
        textLimit = try c.decodeIfPresent(Int.self, forKey: .textLimit) ?? 200
    }
}

/// Either a registered control — `{"id": "...", "index"?: n, "label"?: "..."}`
/// — or a well-known surface, `{"kind": "composer" | "chatList" | "window"}`.
nonisolated enum ControlTarget: Codable, Equatable, CustomStringConvertible {
    case control(id: String, index: Int?, label: String?)
    case composer
    case chatList
    case window

    private enum CodingKeys: String, CodingKey { case id, index, label, kind }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let kind = try c.decodeIfPresent(String.self, forKey: .kind) {
            switch kind {
            case "composer": self = .composer
            case "chatList": self = .chatList
            case "window": self = .window
            default:
                throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "unknown kind \"\(kind)\"")
            }
            return
        }
        self = .control(
            id: try c.decode(String.self, forKey: .id),
            index: try c.decodeIfPresent(Int.self, forKey: .index),
            label: try c.decodeIfPresent(String.self, forKey: .label)
        )
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .control(let id, let index, let label):
            try c.encode(id, forKey: .id)
            try c.encodeIfPresent(index, forKey: .index)
            try c.encodeIfPresent(label, forKey: .label)
        case .composer: try c.encode("composer", forKey: .kind)
        case .chatList: try c.encode("chatList", forKey: .kind)
        case .window: try c.encode("window", forKey: .kind)
        }
    }

    var description: String {
        switch self {
        case .control(let id, let index, let label):
            id + (index.map { "#\($0)" } ?? "") + (label.map { " \"\($0)\"" } ?? "")
        case .composer: "composer"
        case .chatList: "chatList"
        case .window: "window"
        }
    }
}

nonisolated struct Size: Codable, Equatable {
    var width: Double
    var height: Double

    init(_ size: CGSize) {
        width = size.width
        height = size.height
    }
}

nonisolated struct Rect: Codable, Equatable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    init(_ rect: CGRect) {
        x = rect.minX
        y = rect.minY
        width = rect.width
        height = rect.height
    }

    var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

nonisolated struct ControlDescription: Codable, Equatable {
    var id: String
    var index: Int
    var label: String?
    var value: String?
    var isEnabled: Bool
    var frame: Rect
    var windowNumber: Int?
    var hasInvoke: Bool
    var hasSetValue: Bool
}

nonisolated struct TextRow: Codable, Equatable {
    var index: Int
    var text: String
}

nonisolated struct TextResult: Codable, Equatable {
    var text: String
    var rows: [TextRow]?
    /// The composer's selected range, in UTF-16 offsets into `text`.
    var selection: TextRange?
    /// The composer's checkboxes in its visible area, where a `click`
    /// toggles them.
    var checkboxes: [CheckboxDescription]?
    /// The composer's reference chips in its visible area.
    var referenceChips: [ReferenceChipDescription]?

    init(
        text: String,
        rows: [TextRow]?,
        selection: TextRange? = nil,
        checkboxes: [CheckboxDescription]? = nil,
        referenceChips: [ReferenceChipDescription]? = nil
    ) {
        self.text = text
        self.rows = rows
        self.selection = selection
        self.checkboxes = checkboxes
        self.referenceChips = referenceChips
    }
}

nonisolated struct ReferenceChipDescription: Codable, Equatable {
    /// The token, trigger included, in UTF-16 offsets into the text.
    var range: TextRange
    /// The title as drawn, ending in an ellipsis when cut. Nil for a chip
    /// that shows its token.
    var title: String?
    var fullTitle: String?
    var isCut: Bool
    /// One per line the token takes, so more than one means it broke.
    var rects: [Rect]
    /// Where the text column ends, which no rect passes.
    var columnMaxX: Double
    var toolTip: String?
}

nonisolated struct CheckboxDescription: Codable, Equatable {
    /// Zero-based, counting every line of the composer's text.
    var line: Int
    var isChecked: Bool
    var rect: Rect
}

nonisolated struct TextRange: Codable, Equatable {
    var location: Int
    var length: Int
}

/// Sets the window's content size when `width` and `height` are given, and
/// reports it either way.
nonisolated struct WindowSizeParams: Decodable {
    var width: Double?
    var height: Double?
    var windowNumber: Int?
}

nonisolated struct WindowSizeResult: Codable, Equatable {
    var windowNumber: Int
    var width: Double
    var height: Double
}

nonisolated struct ClickResult: Codable, Equatable {
    var rect: Rect
    var windowNumber: Int
    /// The class of the view the mouse-down hit-tested to, which is the view
    /// AppKit sends it to.
    var view: String?
    /// The click's timing, when `measure` asked for it.
    var latency: SwitchLatencyMeasurement?

    init(rect: Rect, windowNumber: Int, view: String? = nil) {
        self.rect = rect
        self.windowNumber = windowNumber
        self.view = view
    }
}

nonisolated struct HoverResult: Codable, Equatable {
    var rect: Rect
    var windowNumber: Int
    /// How many `plumeHover` regions the pointer now rests in.
    var regions: Int
    /// The cursor set before this hover ran, which only a real pointer, or
    /// an earlier hover, could have set: `iBeam`, `pointingHand`, `arrow` or
    /// `other`.
    var cursor: String? = nil
    /// Over a chat list: the cursor its pointer update left set, `iBeam`,
    /// `pointingHand`, `arrow` or `other`.
    var chatCursor: String? = nil
}

nonisolated struct ScreenshotResult: Codable, Equatable {
    var path: String
    var width: Int
    var height: Int
    var scale: Double
}

nonisolated struct RecordStartResult: Codable, Equatable {
    var path: String
    var width: Int
    var height: Int
    var scale: Double
    var fps: Int
    var maxSeconds: Double
}

nonisolated enum RecordingStopReason: String, Codable {
    case request, limit, windowClosed
}

nonisolated struct RecordStopResult: Codable, Equatable {
    var path: String
    var width: Int
    var height: Int
    var frames: Int
    /// Ticks skipped because the encoder was still busy with an earlier frame
    /// or the window server had no image.
    var dropped: Int
    var duration: Double
    var stoppedBy: RecordingStopReason
}

nonisolated struct KeyResult: Codable, Equatable {
    var chord: String
    var keyCode: Int
    var windowNumber: Int
    /// The menu item carrying this chord, or nil when none does. Read this
    /// rather than assuming a press fired the command it was bound to.
    var handledBy: String?
    /// Whether that item was enabled when the chord was looked up. A menu
    /// revalidates as it dispatches, so this can read false for an item that
    /// still fires.
    var handledByEnabled: Bool?
    /// The class of the window's first responder after the press, which is
    /// where an unclaimed key went.
    var firstResponder: String?
}

/// One menu item, as AppKit holds it — the authority on what chord a command
/// actually carries, as against what `PlumeCommands` asked for.
nonisolated struct MenuItemDescription: Codable, Equatable {
    var path: String
    var keyEquivalent: String?
    var modifiers: [String]
    var isEnabled: Bool
}

nonisolated struct MenuResult: Codable, Equatable {
    var items: [MenuItemDescription]
}

nonisolated struct InvokeResult: Codable, Equatable {
    /// `"closure"` when the control's own action ran, `"click"` when a
    /// synthetic click at its center stood in for one.
    var via: String
}

nonisolated struct HierarchyNode: Codable, Equatable {
    /// The NSView class, or `"control"` for a registered `plumeID` that has
    /// no view of its own.
    var kind: String
    var plumeID: String?
    var index: Int?
    var label: String?
    var value: String?
    var text: String?
    var isEnabled: Bool?
    var frame: Rect
    var children: [HierarchyNode] = []
}

nonisolated struct HierarchyResult: Codable, Equatable {
    var text: String?
    var root: HierarchyNode?
}

/// The quota state an `injectUsage` left behind, read back from the store
/// rather than the registry. Amounts are dollars and reset times are epoch
/// seconds, like the stream's `resetsAt`. `shows` names what the sidebar row
/// draws besides its meters: `fable`, `credit`.
nonisolated struct InjectUsageResult: Codable, Equatable {
    var promoMultiplier: Double?
    var promoStartsAt: Double?
    var promoEndsAt: Double?
    var fable: Double?
    var fiveHour: Double?
    var fiveHourResetsAt: Double?
    var sevenDay: Double?
    var sevenDayResetsAt: Double?
    /// The hit limit's `rateLimitType`, or `rejected` when the stream named
    /// none. Nil while no limit is hit.
    var limitHit: String?
    var limitResetsAt: Double?
    var creditUsed: Double?
    var creditLimit: Double?
    var creditBalance: Double?
    var isUsingOverage: Bool
    var hasWindows: Bool
    var readsUsage: Bool
    var alwaysShow: Bool
    var shows: [String]
}

nonisolated enum ControlResult: Encodable {
    case controls([ControlDescription])
    case description(ControlDescription)
    case invoked(InvokeResult)
    case empty
    case text(TextResult)
    case click(ClickResult)
    case screenshot(ScreenshotResult)
    case recordStart(RecordStartResult)
    case recordStop(RecordStopResult)
    case hierarchy(HierarchyResult)
    case hover(HoverResult)
    case drag(DragResult)
    case dragStep(DragStepResult)
    case key(KeyResult)
    case menu(MenuResult)
    case windowSize(WindowSizeResult)
    case selection(SelectionResult)
    case tasks(TaskListResult)
    case switchLatency(SwitchLatencyReport)
    case resize(ResizeResult)
    case scrollHitch(ScrollHitchReport)
    case tab(TabTaskResult)
    case sidebarReveal(SidebarRevealResult)
    case tabStatus(TabStatusResult)
    case title(TitleResult)
    case terminal(TerminalResult)
    case childSession(ChildSessionResult)
    case childSessionList(ChildSessionList)
    case childSessionProposals(ChildSessionProposalsResult)
    case childSessionOffers(ChildSessionOffersResult)
    case injectUsage(InjectUsageResult)
    case turnEnd(InjectTurnEndResult)
    case turnCutOff(MarkTurnCutOffResult)
    case scrollTo(ScrollToResult)
    case sidebarWidth(SidebarWidthResult)
    case appearance(AppearanceResult)
    case activate(ActivateResult)
    case popupMenu(PopupMenuResult)
    case markdown(MarkdownStateResult)
    case markdownAlert(MarkdownAlertResult)
    case web(WebStateResult)

    func encode(to encoder: Encoder) throws {
        switch self {
        case .controls(let v): try v.encode(to: encoder)
        case .description(let v): try v.encode(to: encoder)
        case .invoked(let v): try v.encode(to: encoder)
        case .empty: try [String: String]().encode(to: encoder)
        case .text(let v): try v.encode(to: encoder)
        case .click(let v): try v.encode(to: encoder)
        case .screenshot(let v): try v.encode(to: encoder)
        case .recordStart(let v): try v.encode(to: encoder)
        case .recordStop(let v): try v.encode(to: encoder)
        case .hierarchy(let v): try v.encode(to: encoder)
        case .hover(let v): try v.encode(to: encoder)
        case .drag(let v): try v.encode(to: encoder)
        case .dragStep(let v): try v.encode(to: encoder)
        case .key(let v): try v.encode(to: encoder)
        case .menu(let v): try v.encode(to: encoder)
        case .windowSize(let v): try v.encode(to: encoder)
        case .selection(let v): try v.encode(to: encoder)
        case .tasks(let v): try v.encode(to: encoder)
        case .switchLatency(let v): try v.encode(to: encoder)
        case .resize(let v): try v.encode(to: encoder)
        case .scrollHitch(let v): try v.encode(to: encoder)
        case .tab(let v): try v.encode(to: encoder)
        case .sidebarReveal(let v): try v.encode(to: encoder)
        case .tabStatus(let v): try v.encode(to: encoder)
        case .title(let v): try v.encode(to: encoder)
        case .terminal(let v): try v.encode(to: encoder)
        case .childSession(let v): try v.encode(to: encoder)
        case .childSessionList(let v): try v.encode(to: encoder)
        case .childSessionProposals(let v): try v.encode(to: encoder)
        case .childSessionOffers(let v): try v.encode(to: encoder)
        case .injectUsage(let v): try v.encode(to: encoder)
        case .turnEnd(let v): try v.encode(to: encoder)
        case .turnCutOff(let v): try v.encode(to: encoder)
        case .scrollTo(let v): try v.encode(to: encoder)
        case .sidebarWidth(let v): try v.encode(to: encoder)
        case .appearance(let v): try v.encode(to: encoder)
        case .activate(let v): try v.encode(to: encoder)
        case .popupMenu(let v): try v.encode(to: encoder)
        case .markdown(let v): try v.encode(to: encoder)
        case .markdownAlert(let v): try v.encode(to: encoder)
        case .web(let v): try v.encode(to: encoder)
        }
    }
}

nonisolated struct ControlServerResponse: Encodable {
    var id: String?
    var ok: Bool
    var result: ControlResult?
    var error: String?

    static func success(id: String, _ result: ControlResult) -> ControlServerResponse {
        ControlServerResponse(id: id, ok: true, result: result, error: nil)
    }

    static func failure(id: String?, _ message: String) -> ControlServerResponse {
        ControlServerResponse(id: id, ok: false, result: nil, error: message)
    }

    func encodedLine() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = (try? encoder.encode(self)) ?? Data("{\"ok\":false,\"error\":\"unencodable response\"}".utf8)
        data.append(0x0A)
        return data
    }
}

nonisolated enum ControlError: Error, LocalizedError {
    case notFound(String)
    case ambiguous(String, count: Int)
    case noWindow
    case noComposer
    case unsupported(String)
    case badParams(String)
    case spanNotFound(String)
    case io(String)

    var errorDescription: String? {
        switch self {
        case .notFound(let what): "not found: \(what)"
        case .ambiguous(let id, let count): "\(count) controls match \(id); pass index or label"
        case .noWindow: "no window"
        case .noComposer: "no composer in the window"
        case .unsupported(let what): "unsupported: \(what)"
        case .badParams(let what): "bad params: \(what)"
        case .spanNotFound(let needle): "no text matching \"\(needle)\""
        case .io(let what): "io: \(what)"
        }
    }
}
#endif
