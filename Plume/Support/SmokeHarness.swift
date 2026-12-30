#if DEBUG
import os // Logger string interpolation
import SwiftData
import SwiftUI

/// Drives the app from environment variables so terminal behaviour can be
/// checked without UI scripting, which needs Accessibility permission this
/// environment does not have.
///
/// `PLUME_SEED_TASKS=<n>` creates n tasks and selects the first.
/// `PLUME_SEED_CODEX_HISTORY=1` gives the last seeded task a saved Codex chat.
/// `PLUME_SEED_SIDEBAR_FIXTURES=1` seeds the sidebar fixture group; `linear`
/// seeds only its Linear tasks.
/// `PLUME_FAKE_CLAUDE=1` seeds a chat backed by a fake `claude`, with the cards
/// that need a live agent, and selects it.
/// `PLUME_SEED_CHILD_SESSIONS=<cases>` seeds one task per comma-separated
/// case of child sessions nested in the sidebar row, and selects the first:
/// `nested`, `two-top`, `cap`, `detached`, or `all` for every case. Each row
/// carries stubbed worktrees, branches, pull requests and Linear issues;
/// `ChildSessionFixtures` lists what each case shows. It works with or
/// without `PLUME_SEED_TASKS`.
/// `PLUME_OPEN_PR=owner/repo#N` opens that pull request's review tab in the
/// first seeded task; `PLUME_LABS_REVIEW=1` (read by `AppSettings`) turns the
/// Review lab on for the launch without writing it.
/// `PLUME_CYCLE_SELECTION=<seconds>` then rotates the selection on that
/// interval, so surface survival across task switches is observable from
/// outside the app by watching the child processes.
@MainActor
enum SmokeHarness {
    static func runIfRequested(context: ModelContext, selection: Binding<UUID?>) async {
        let environment = ProcessInfo.processInfo.environment
        CaptionWipeHarness.openIfRequested(environment: environment)
        if let fixtures = environment["PLUME_SEED_SIDEBAR_FIXTURES"], fixtures == "1" || fixtures == "linear" {
            let groups = (try? context.fetch(FetchDescriptor<TaskGroup>(sortBy: [SortDescriptor(\.orderIndex)]))) ?? []
            SidebarFixtures.seed(in: context, existingGroups: groups)
        }
        if environment["PLUME_FAKE_CLAUDE"] == "1", let task = AgentCardFixtures.seed(in: context) {
            selection.wrappedValue = task.id
        }

        if let spec = environment["PLUME_SEED_CHILD_SESSIONS"],
           let first = ChildSessionFixtures.seed(spec, in: context).first {
            selection.wrappedValue = first.id
        }
        guard let countValue = environment["PLUME_SEED_TASKS"],
              let count = Int(countValue), count > 0
        else { return }

        let existing = (try? context.fetch(FetchDescriptor<WorkTask>())) ?? []
        // Seed into newly created tasks only. Reusing the user's tasks lets
        // provider/session flags corrupt conversations from earlier runs.
        var tasks: [WorkTask] = []
        while tasks.count < count {
            // Generated-title smoke tests need an unnamed task; ordinary
            // seeds keep their stable labels for multi-task UI tests.
            let title = environment["PLUME_SEED_UNNAMED"] == "1" ? "" : "Task \(tasks.count + 1)"
            tasks.append(TaskStore.createTask(
                in: context, title: title, siblings: existing + tasks, placement: .bottom
            ))
        }

        // PLUME_SEED_TABS gives every task extra terminal tabs, so several
        // surfaces are mounted at once and switching tasks exercises live
        // ones. Seeding only the first task would switch between empty tab
        // trees and prove nothing about surface survival. Selection lands on
        // the first tab afterward, unless PLUME_SEED_AGENT_SESSION_ID is also
        // set, in which case the last-added terminal tab stays selected so the
        // agent tab's lazy auto-resume can be observed happening later, on
        // an explicit selection, rather than immediately at seed time.
        if let tabsValue = environment["PLUME_SEED_TABS"],
           let tabCount = Int(tabsValue) {
            for task in tasks {
                while task.tabs.count < tabCount {
                    TaskStore.addTab(to: task, kind: .terminal, in: context)
                }
                if environment["PLUME_SEED_AGENT_SESSION_ID"] == nil {
                    task.orderedTabs.first.map { TaskStore.selectTab($0, in: task) }
                }
            }
        }

        // PLUME_SEED_GROUPS=<n> creates n colored groups and puts the first
        // task in the first one, so moves between groups can be driven by a
        // replayed drop.
        if let groupsValue = environment["PLUME_SEED_GROUPS"], let groupCount = Int(groupsValue) {
            var groups = (try? context.fetch(FetchDescriptor<TaskGroup>())) ?? []
            for index in 0..<groupCount {
                let group = TaskStore.createGroup(in: context, name: "Group \(index + 1)", existing: groups)
                group.tint = .palette(slot: ThemeChrome.paletteSlots.lowerBound + index + 1)
                groups.append(group)
            }
            if let first = tasks.first, let group = groups.last(where: { $0.name == "Group 1" }) {
                TaskStore.move(first, to: group, siblings: [])
            }
        }

        // PLUME_SEED_CWD gives the first task's tabs a working directory, so
        // agent tabs can launch without a folder picker.
        if let cwd = environment["PLUME_SEED_CWD"], let first = tasks.first {
            for tab in first.tabs { tab.workspace = .directory(cwd) }
        }

        if let spec = environment["PLUME_OPEN_PR"], let first = tasks.first,
           let reference = PullRequestReference(parsing: spec) {
            ReviewNavigation.openPullRequest(reference, in: first, context: context)
        }

        // PLUME_SEED_BRANCH stores a branch on the first task's tabs, for
        // checking what clears it.
        if let branch = environment["PLUME_SEED_BRANCH"], let first = tasks.first {
            for tab in first.tabs { tab.branchName = branch }
        }

        // PLUME_SEED_AGENT_SESSION_ID stores a session ID on the first task's
        // agent tab without launching anything, so lazy auto-resume can be
        // observed on first selection instead of at seed time.
        if let sessionID = environment["PLUME_SEED_AGENT_SESSION_ID"],
           let first = tasks.first,
           let agentTab = first.orderedTabs.first(where: { $0.kind == .agent }) {
            agentTab.agentSessionID = sessionID
        }

        // PLUME_SEED_TRANSCRIPT_PATH points agent tabs at existing
        // transcripts, so full chats render with no `claude` process. A
        // comma-separated list gives each task its own, in order, the last
        // one repeating. An empty entry leaves its task's chat empty. The
        // watch starts here because the launch-time restore ran before the
        // tabs were seeded.
        if let paths = environment["PLUME_SEED_TRANSCRIPT_PATH"] {
            let expanded = paths.split(separator: ",", omittingEmptySubsequences: false)
                .map { NSString(string: String($0)).expandingTildeInPath }
            for (index, task) in tasks.enumerated() {
                let path = expanded[min(index, expanded.count - 1)]
                guard !path.isEmpty else { continue }
                task.title = "Task \(index + 1): \((path as NSString).lastPathComponent)"
                for agentTab in task.orderedTabs where agentTab.kind == .agent {
                    agentTab.transport = .headless
                    agentTab.sessionJSONLPath = path
                    TranscriptStore.shared.watch(tabID: agentTab.id, transcriptPath: path)
                }
            }
        }

        // PLUME_SEED_CHILD_TRANSCRIPT_PATH adds a child session titled
        // "Child" to the first task's agent tab, showing that transcript, so
        // its replies can be reported to the parent with no `claude` process.
        if let path = environment["PLUME_SEED_CHILD_TRANSCRIPT_PATH"], let first = tasks.first,
           let parent = first.orderedTabs.first(where: { $0.kind == .agent }) {
            let expanded = NSString(string: path).expandingTildeInPath
            let child = TaskStore.addChildTab(to: first, parent: parent, in: context)
            child.title = "Child"
            child.titleSource = .custom
            TitleStore.shared.setTitle("Child", forTab: child.id, source: .custom)
            child.transport = .headless
            child.sessionJSONLPath = expanded
            TranscriptStore.shared.watch(tabID: child.id, transcriptPath: expanded)
        }

        // PLUME_SEED_PROVIDER puts newly seeded agent tabs on one CLI, so a seeded
        // run can exercise Codex instead of Claude Code.
        if let raw = environment["PLUME_SEED_PROVIDER"],
           let provider = AgentProviderKind(rawValue: raw) {
            for task in tasks {
                for agentTab in task.orderedTabs where agentTab.kind == .agent {
                    agentTab.provider = provider
                    if let raw = environment["PLUME_SEED_TRANSPORT"], let transport = AgentTransport(rawValue: raw) {
                        agentTab.transport = transport
                    }
                    if let model = environment["PLUME_SEED_MODEL"] {
                        agentTab.model = AgentModel.recognizing(model, provider: provider)
                        agentTab.isModelUserChosen = true
                    }
                    if let mode = environment["PLUME_SEED_CODEX_MODE"].flatMap(CodexCollaborationMode.init(rawValue:)) {
                        agentTab.codexCollaborationMode = mode
                    }
                }
            }
        }

        if let fixture = environment["PLUME_SEED_CODEX_PROGRESS"],
           let task = tasks.first, let tab = task.orderedTabs.first(where: { $0.kind == .agent }) {
            tab.provider = .codex
            tab.transport = .headless
            let session = AgentSessionManager.shared.session(for: tab.id, taskID: task.id, provider: .codex)
            (session as? CodexSession)?.seedTurnProgress(completed: fixture == "done")
        }

        if environment["PLUME_SEED_CODEX_SKILLS"] == "1", let directory = environment["PLUME_SEED_CWD"] {
            CodexSkillStore.shared.replace(.object(["data": .array([])]), directory: directory)
        }

        if environment["PLUME_SEED_CODEX_SUBAGENTS"] == "1",
           let task = tasks.first, let tab = task.orderedTabs.first(where: { $0.kind == .agent && $0.provider == .codex }) {
            for (name, kind) in [("reviewer", "started"), ("tester", "started"), ("reviewer", "interacted")] {
                CodexSubagentStore.shared.receiveParentItem(
                    tabID: tab.id, taskID: task.id, parentThreadID: "fixture-root",
                    item: .object([
                        "type": .string("subAgentActivity"), "agentThreadId": .string(name),
                        "agentPath": .string(name), "kind": .string(kind)
                    ])
                )
            }
        }

        if environment["PLUME_SEED_CODEX_HISTORY"] == "1",
           let task = tasks.last, let tab = task.orderedTabs.first(where: { $0.kind == .agent }) {
            await seedCodexHistory(tab: tab, task: task, unread: tasks.count > 1)
        }

        selection.wrappedValue = tasks.first?.id
        Log.app.info("Smoke harness seeded \(tasks.count) task(s)")

        // PLUME_SEND_MESSAGE launches the agent through the same path the
        // send button uses, since UI scripting is unavailable here.
        if let message = environment["PLUME_SEND_MESSAGE"],
           let first = tasks.first,
           let agentTab = first.orderedTabs.first(where: { $0.kind == .agent }) {
            AgentLauncher.launch(message: message, task: first, tab: agentTab)
            Log.app.info("Smoke harness sent first message to agent tab")
        }

        // Exercise two independent conversations on a shared provider host.
        if let message = environment["PLUME_SEND_MESSAGE_NEW_TAB"],
           let first = tasks.first,
           let original = first.orderedTabs.first(where: { $0.kind == .agent }) {
            let tab = TaskStore.addTab(to: first, kind: .agent, provider: original.provider, in: context)
            tab.transport = original.transport
            tab.model = original.model
            tab.isModelUserChosen = original.isModelUserChosen
            AgentLauncher.launch(message: message, task: first, tab: tab)
        }

        // PLUME_SEND_MESSAGE_2 sends a second turn after a delay, so multi-turn
        // continuity over one process can be observed.
        if let second = environment["PLUME_SEND_MESSAGE_2"],
           let first = tasks.first,
           let agentTab = first.orderedTabs.first(where: { $0.kind == .agent }) {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(Double(environment["PLUME_SEND_MESSAGE_2_DELAY"] ?? "") ?? 25))
                AgentSessionManager.shared.session(for: agentTab.id, taskID: first.id).submit(text: second)
                Log.app.info("Smoke harness sent second message")
            }
        }

        // PLUME_AUTO_ANSWER exercises the answer-a-running-question path,
        // which UI scripting cannot reach (no Accessibility permission). It
        // polls the first task's agent session for a pending permission and
        // resolves the first one it sees: an AskUserQuestion gets its first
        // option on every question, ExitPlanMode gets approved, anything else
        // gets allowed as-is. Polling (rather than one delayed shot) copes
        // with not knowing in advance when the agent will actually ask.
        if environment["PLUME_AUTO_ANSWER"] != nil,
           let first = tasks.first,
           let agentTab = first.orderedTabs.first(where: { $0.kind == .agent }) {
            Task { @MainActor in
                let session = AgentSessionManager.shared.session(for: agentTab.id, taskID: first.id)
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard let permission = session.pendingPermissions.first else { continue }
                    autoAnswer(permission, in: session)
                    Log.app.info("Smoke harness auto-answered a pending permission")
                }
            }
        }

        // PLUME_FAKE_STREAM=<seconds> appends a chunk of markdown to the first
        // agent tab's live text on that interval, restarting the message every
        // 400 chunks, so the streamed reply and its follow-bottom scroll
        // run against a transcript rendered from disk with no process.
        if let tickValue = environment["PLUME_FAKE_STREAM"],
           let tick = Double(tickValue), tick > 0,
           let first = tasks.first,
           let agentTab = first.orderedTabs.first(where: { $0.kind == .agent }),
           let session = AgentSessionManager.shared.session(for: agentTab.id, taskID: first.id) as? HeadlessSession {
            Task { @MainActor in
                let chunks = ["Streaming ", "some **bold** ", "text, ", "with `code` ", "and a\n\n", "new paragraph. ", "- a list item\n", "- another\n\n"]
                var index = 0
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(tick))
                    session.debugStream(text: chunks[index % chunks.count], restart: index % 400 == 0)
                    index += 1
                    if index % 100 == 0 { Log.app.info("Smoke harness streamed \(index) chunks") }
                }
            }
        }

        // PLUME_ARCHIVE_SEEDED=<seconds> archives the seeded tasks one at a
        // time on that interval, the selected one first, the way the sidebar's
        // Archive does for a task with no worktree to remove.
        if let intervalValue = environment["PLUME_ARCHIVE_SEEDED"],
           let interval = Double(intervalValue), interval > 0 {
            for task in tasks {
                try? await Task.sleep(for: .seconds(interval))
                let started = ContinuousClock.now
                if selection.wrappedValue == task.id { selection.wrappedValue = nil }
                TaskStore.archive(task)
                let elapsed = started.duration(to: .now)
                Log.app.info("Smoke harness archived \(task.title, privacy: .public) in \(elapsed, privacy: .public)")
            }
            return
        }

        guard let intervalValue = environment["PLUME_CYCLE_SELECTION"],
              let interval = Double(intervalValue), interval > 0
        else { return }

        var index = 0
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(interval))
            index += 1

            // Rotate the visible tab too, so hide/show is exercised alongside
            // task switching.
            if let first = tasks.first, first.tabs.count > 1 {
                let tabs = first.orderedTabs
                TaskStore.selectTab(tabs[index % tabs.count], in: first)
            }

            let task = tasks[index % tasks.count]
            let tab = task.orderedTabs.first { $0.id == task.selectedTabID } ?? task.orderedTabs.first
            SwitchLatencyProbe.begin(
                task.title,
                tabID: tab?.id,
                expectsRows: tab.map { $0.kind == .agent && ($0.sessionJSONLPath != nil || $0.agentSessionID != nil) } ?? false
            )
            selection.wrappedValue = task.id
            Log.app.info("Smoke harness selected task \(index % tasks.count + 1) of \(tasks.count)")
        }
    }

    private static func seedCodexHistory(tab: TaskTab, task: WorkTask, unread: Bool) async {
        let threadID = UUID().uuidString.lowercased()
        let turnID = "fixture-turn"
        let items: [[String: JSONValue]] = [
            [
                "id": .string("prompt"),
                "type": .string("userMessage"),
                "content": .array([.object([
                    "type": .string("text"),
                    "text": .string("Check the amber lighthouse fixture.")
                ])])
            ],
            [
                "id": .string("commentary"),
                "type": .string("agentMessage"),
                "phase": .string("commentary"),
                "text": .string("I'll check the lighthouse marker.")
            ],
            [
                "id": .string("command"),
                "type": .string("commandExecution"),
                "command": .string("cat marker.txt"),
                "exitCode": .number(0),
                "aggregatedOutput": .string("green lighthouse marker\n")
            ],
            [
                "id": .string("reply"),
                "type": .string("agentMessage"),
                "phase": .string("final_answer"),
                "text": .string("The green lighthouse marker is present.")
            ]
        ]
        let entries = items.compactMap { item -> CodexHistoryCache.Entry? in
            guard let id = item["id"]?.stringValue else { return nil }
            return .init(stableID: "\(turnID)#\(id)", turnID: turnID, item: .object(item),
                         completed: true, historical: true, turnCompleted: true)
        }
        let cache = CodexHistoryCache.shared
        await cache.schedule(tabID: tab.id, snapshot: .init(threadID: threadID, entries: entries))
        await cache.flush(tabID: tab.id)

        tab.provider = .codex
        tab.transport = .headless
        // Auto-resume requires a working directory.
        tab.workspace = TabWorkspace()
        tab.sessionJSONLPath = nil
        tab.agentSessionID = threadID
        tab.lastStatus = .awaitingReply
        StatusEngine.shared.restore(tabID: tab.id, taskID: task.id, lastStatus: .awaitingReply)
        if unread { UnreadStore.shared.markUnread([tab.id]) }
    }

    /// Picks the first option of every question, approves a plan, or allows
    /// anything else as-is — whatever answers the specific pending request so
    /// the turn can proceed, since the point is exercising the resume path,
    /// not the choice made.
    private static func autoAnswer(_ permission: PendingPermission, in session: any AgentSession) {
        switch permission.interactive {
        case .questions(let questions):
            var answers: [String: String] = [:]
            for question in questions {
                if let firstOption = question.options.first {
                    answers[question.question] = firstOption.label
                }
            }
            session.answer(permission, answers: answers)
        case .plan:
            session.approvePlan(permission)
        case nil:
            session.resolve(permission, with: .allow(updatedInput: permission.input))
        }
    }
}
#endif
