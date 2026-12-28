#if DEBUG
import Foundation

/// What a control transport can ask of the app. `InProcessControlBackend`
/// answers from inside the process; a desktop-control backend could answer
/// the same vocabulary from outside it.
@MainActor
protocol ControlBackend {
    func list(_ params: ListParams) throws -> [ControlDescription]
    func describe(_ target: ControlTarget) throws -> ControlDescription
    func invoke(_ target: ControlTarget) async throws -> InvokeResult
    func setValue(_ target: ControlTarget, value: String) throws
    func readText(_ target: ControlTarget) throws -> TextResult
    func composerHistory(redo: Bool) throws -> TextResult
    func clickSpan(_ params: ClickSpanParams) async throws -> ClickResult
    func click(_ params: ClickParams) async throws -> ClickResult
    func pointerDrag(_ params: PointerDragParams) async throws -> ClickResult
    func scroll(_ params: ScrollParams) async throws -> ClickResult
    func screenshot(_ params: ScreenshotParams) throws -> ScreenshotResult
    func recordStart(_ params: RecordStartParams) throws -> RecordStartResult
    func recordStop() async throws -> RecordStopResult
    func hierarchy(_ params: HierarchyParams) throws -> HierarchyResult
    func hover(_ params: HoverParams) async throws -> HoverResult
    func clear(_ params: ClearParams) async throws
    func drag(_ params: DragParams) async throws -> DragResult
    func dragStep(_ params: DragStepParams) async throws -> DragStepResult
    func key(_ params: KeyParams) async throws -> KeyResult
    func menu() throws -> MenuResult
    func windowSize(_ params: WindowSizeParams) throws -> WindowSizeResult
    func selection() throws -> SelectionResult
    func selectText(_ params: SelectTextParams) throws -> SelectionResult
    func tasks() throws -> TaskListResult
    func selectTask(_ params: SelectTaskParams) async throws -> SwitchLatencyReport
    func appendTurn(_ params: AppendTurnParams) async throws -> SwitchLatencyReport
    func resize(_ params: ResizeParams) async throws -> ResizeResult
    func scrollChat(_ params: ScrollChatParams) async throws -> ScrollHitchReport
    func injectUsage(_ params: InjectUsageParams) async throws -> InjectUsageResult
    func scrollTo(_ params: ScrollToParams) throws -> ScrollToResult
    func sidebarWidth(_ params: SidebarWidthParams) throws -> SidebarWidthResult
    func openMenu(_ params: MenuOpenParams) async throws -> PopupMenuResult
    func menuItems() throws -> PopupMenuResult
    func pickMenuItem(_ params: MenuPickParams) async throws -> PopupMenuResult
    func closeMenus() async
    func menuScreenshot(_ params: MenuScreenshotParams) throws -> ScreenshotResult
}

/// The one switch over `ControlCommand`, so a transport only moves bytes.
@MainActor
enum ControlDispatcher {
    static func handle(line: String, backend: any ControlBackend) async -> ControlServerResponse {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(id: nil, "empty request") }
        let request: ControlServerRequest
        do {
            request = try JSONDecoder().decode(ControlServerRequest.self, from: Data(trimmed.utf8))
        } catch {
            let id = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [String: Any])?["id"] as? String
            return .failure(id: id, "malformed request: \(error)")
        }
        return await handle(request, backend: backend)
    }

    static func handle(_ request: ControlServerRequest, backend: any ControlBackend) async -> ControlServerResponse {
        do {
            let result: ControlResult
            switch request.command {
            case .list(let params): result = .controls(try backend.list(params))
            case .describe(let target): result = .description(try backend.describe(target))
            case .invoke(let target): result = .invoked(try await backend.invoke(target))
            case .setValue(let params):
                try backend.setValue(params.target, value: params.value)
                result = .empty
            case .readText(let target): result = .text(try backend.readText(target))
            case .clickSpan(let params): result = .click(try await backend.clickSpan(params))
            case .click(let params): result = .click(try await backend.click(params))
            case .pointerDrag(let params): result = .click(try await backend.pointerDrag(params))
            case .scroll(let params): result = .click(try await backend.scroll(params))
            case .screenshot(let params): result = .screenshot(try backend.screenshot(params))
            case .recordStart(let params): result = .recordStart(try backend.recordStart(params))
            case .recordStop: result = .recordStop(try await backend.recordStop())
            case .hierarchy(let params): result = .hierarchy(try backend.hierarchy(params))
            case .hover(let params): result = .hover(try await backend.hover(params))
            case .clear(let params):
                try await backend.clear(params)
                result = .empty
            case .drag(let params): result = .drag(try await backend.drag(params))
            case .dragStep(let params): result = .dragStep(try await backend.dragStep(params))
            case .key(let params): result = .key(try await backend.key(params))
            case .menu: result = .menu(try backend.menu())
            case .windowSize(let params): result = .windowSize(try backend.windowSize(params))
            case .selection: result = .selection(try backend.selection())
            case .selectText(let params): result = .selection(try backend.selectText(params))
            case .tasks: result = .tasks(try backend.tasks())
            case .selectTask(let params): result = .switchLatency(try await backend.selectTask(params))
            case .appendTurn(let params): result = .switchLatency(try await backend.appendTurn(params))
            case .resize(let params): result = .resize(try await backend.resize(params))
            case .scrollChat(let params): result = .scrollHitch(try await backend.scrollChat(params))
            case .moveTab(let params):
                result = .tab(try ControlTabCommands.move(params, in: try ControlTabCommands.frontmostContext()))
            case .splitTab(let params):
                result = .tab(try ControlTabCommands.split(params, in: try ControlTabCommands.frontmostContext()))
            case .revealInSidebar(let params):
                result = .sidebarReveal(
                    try ControlSidebarCommands.reveal(params, in: try ControlTabCommands.frontmostContext())
                )
            case .setTabStatus(let params):
                result = .tabStatus(
                    try ControlStatusCommands.setStatus(params, in: try ControlTabCommands.frontmostContext())
                )
            case .setTabTitle(let params):
                result = .title(try ControlTitleCommands.setTabTitle(params, in: try ControlTabCommands.frontmostContext()))
            case .renameTask(let params):
                result = .title(try ControlTitleCommands.renameTask(params, in: try ControlTabCommands.frontmostContext()))
            case .listChildSessions(let params):
                result = .childSessionList(
                    try ControlChildSessionCommands.list(params, in: try ControlTabCommands.frontmostContext())
                )
            case .readTerminal(let params):
                result = .terminal(try ControlTerminalCommands.read(params, in: try ControlTabCommands.frontmostContext()))
            case .pasteTerminal(let params):
                result = .terminal(try ControlTerminalCommands.paste(params, in: try ControlTabCommands.frontmostContext()))
            case .startChildSession(let params):
                result = .childSession(
                    try await ControlChildSessionCommands.start(params, in: try ControlTabCommands.frontmostContext())
                )
            case .reportChildSession(let params):
                result = .childSession(
                    try await ControlChildSessionCommands.report(params, in: try ControlTabCommands.frontmostContext())
                )
            case .proposeChildSession(let params):
                result = .childSession(
                    try ControlChildSessionCommands.propose(params, in: try ControlTabCommands.frontmostContext())
                )
            case .listChildSessionProposals(let params):
                result = .childSessionProposals(
                    try ControlChildSessionCommands.proposals(params, in: try ControlTabCommands.frontmostContext())
                )
            case .startChildSessionProposal(let params):
                result = .childSession(
                    try await ControlChildSessionCommands.startProposal(params, in: try ControlTabCommands.frontmostContext())
                )
            case .dismissChildSessionProposal(let params):
                result = .childSession(
                    try ControlChildSessionCommands.dismissProposal(params, in: try ControlTabCommands.frontmostContext())
                )
            case .offerChildSession(let params):
                result = .childSession(
                    try ControlChildSessionCommands.offer(params, in: try ControlTabCommands.frontmostContext())
                )
            case .listChildSessionOffers(let params):
                result = .childSessionOffers(
                    try ControlChildSessionCommands.offers(params, in: try ControlTabCommands.frontmostContext())
                )
            case .answerChildSessionOffer(let params):
                result = .childSession(
                    try ControlChildSessionCommands.answerOffer(params, in: try ControlTabCommands.frontmostContext())
                )
            case .closeChildSession(let params):
                result = .childSession(
                    try await ControlChildSessionCommands.close(params, in: try ControlTabCommands.frontmostContext())
                )
            case .messageChildSession(let params):
                result = .childSession(
                    try await ControlChildSessionCommands.message(params, in: try ControlTabCommands.frontmostContext())
                )
            case .takeHeldChildSessionNotes(let params):
                result = .childSession(
                    try ControlChildSessionCommands.takeHeld(params, in: try ControlTabCommands.frontmostContext())
                )
            case .waitAgentMessage(let params):
                result = .childSession(
                    try ControlChildSessionCommands.waitAgentMessage(params, in: try ControlTabCommands.frontmostContext())
                )
            case .injectUsage(let params):
                result = .injectUsage(try await backend.injectUsage(params))
            case .injectTurnEnd(let params):
                result = .turnEnd(
                    try await ControlTurnRecoveryCommands.injectTurnEnd(params, in: try ControlTabCommands.frontmostContext())
                )
            case .markTurnCutOff(let params):
                result = .turnCutOff(
                    try await ControlTurnRecoveryCommands.markTurnCutOff(params, in: try ControlTabCommands.frontmostContext())
                )
            case .scrollTo(let params): result = .scrollTo(try backend.scrollTo(params))
            case .sidebarWidth(let params): result = .sidebarWidth(try backend.sidebarWidth(params))
            case .appearance(let params): result = .appearance(try ControlAppCommands.appearance(params))
            case .activate(let params): result = .activate(ControlAppCommands.activate(params))
            case .openMenu(let params): result = .popupMenu(try await backend.openMenu(params))
            case .menuItems: result = .popupMenu(try backend.menuItems())
            case .pickMenuItem(let params): result = .popupMenu(try await backend.pickMenuItem(params))
            case .closeMenus:
                await backend.closeMenus()
                result = .empty
            case .menuScreenshot(let params): result = .screenshot(try backend.menuScreenshot(params))
            case .openMarkdown(let params): result = .markdown(try await ControlMarkdownCommands.open(params))
            case .markdownState(let params): result = .markdown(try ControlMarkdownCommands.state(params))
            case .saveMarkdown(let params): result = .markdown(try await ControlMarkdownCommands.save(params))
            case .markdownAlert(let params): result = .markdownAlert(try await ControlMarkdownCommands.alert(params))
            case .undoMarkdown(let params): result = .markdown(try ControlMarkdownCommands.undo(params, redo: false))
            case .redoMarkdown(let params): result = .markdown(try ControlMarkdownCommands.undo(params, redo: true))
            case .zoomFile(let params): result = .markdown(try ControlMarkdownCommands.zoom(params))
            case .openReview(let params): result = .tab(try ControlReviewCommands.open(params))
            case .undoComposer: result = .text(try backend.composerHistory(redo: false))
            case .redoComposer: result = .text(try backend.composerHistory(redo: true))
            case .openWeb(let params): result = .web(try ControlWebCommands.open(params))
            case .webState(let params): result = .web(try ControlWebCommands.state(params))
            }
            return .success(id: request.id, result)
        } catch {
            return .failure(id: request.id, (error as? LocalizedError)?.errorDescription ?? "\(error)")
        }
    }
}
#endif
