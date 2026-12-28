import Foundation
import Testing
@testable import Plume

@MainActor
struct AntigravityBackgroundTaskTrackerTests {
    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeTracker(now: Date? = nil) -> (AntigravityBackgroundTaskTracker, BackgroundTaskTracker) {
        let shared = BackgroundTaskTracker()
        let clock = now ?? start
        let tracker = AntigravityBackgroundTaskTracker(tracker: shared, now: { clock })
        return (tracker, shared)
    }

    // MARK: - Backgrounded run_command

    @Test func backgroundedRunCommandRegistersEntryWithDescriptionAndDecodedLogPath() throws {
        let (agTracker, bgTracker) = makeTracker()
        let tabID = UUID()

        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_cmd_1"),
            "name": .string("run_command"),
            "kind": .string("execute"),
            "status": .string("in_progress"),
            "rawInput": .object([
                "CommandLine": .string("npm run dev"),
                "toolSummary": .string("Dev server startup"),
                "IsDaemon": .bool(true),
            ]),
        ]))
        #expect(bgTracker.inFlight(tabID: tabID, now: start).isEmpty)

        // Bare update omitting name and rawInput, carrying background task ID and file:// log URI.
        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call_update"),
            "toolCallId": .string("call_cmd_1"),
            "status": .string("completed"),
            "rawOutput": .string(
                "Tool is running as a background task with task id: bg-cmd-42\n"
                    + "Task logs are available at: file:///tmp/my%20logs/bg-cmd-42.log"
            ),
        ]))

        let entries = bgTracker.inFlight(tabID: tabID, now: start)
        #expect(entries.count == 1)
        let entry = try #require(entries.first)
        #expect(entry.id == "bg-cmd-42")
        #expect(entry.kind == .backgroundCommand)
        #expect(entry.description == "Dev server startup")
        #expect(entry.startedAt == start)
        #expect(entry.expiresAt == nil)
        #expect(entry.outputPath == "/tmp/my logs/bg-cmd-42.log")
        #expect(entry.derivesOutputPath == false)
        #expect(entry.outputPaths == ["/tmp/my logs/bg-cmd-42.log"])
    }

    @Test func backgroundedRunCommandFallsBackToCommandLineAndUnquotesArgs() throws {
        let (agTracker, bgTracker) = makeTracker()
        let tabID = UUID()

        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_exec_1"),
            "kind": .string("execute"),
            "status": .string("completed"),
            "args": .object([
                "CommandLine": .string("\"python3 -m http.server 8000\\n# serve\""),
            ]),
            "content": .array([
                .object([
                    "type": .string("text"),
                    "text": .string("Tool is running as a background task with task id: bg-srv-1."),
                ]),
            ]),
        ]))

        let entry = try #require(bgTracker.inFlight(tabID: tabID, now: start).first)
        #expect(entry.id == "bg-srv-1")
        #expect(entry.kind == .backgroundCommand)
        #expect(entry.description == "python3 -m http.server 8000")
        #expect(entry.outputPath == nil)
        #expect(entry.derivesOutputPath == false)
    }

    @Test func synchronousAndFailedRunCommandsAreNotTracked() {
        let (agTracker, bgTracker) = makeTracker()
        let tabID = UUID()

        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_sync"),
            "name": .string("run_command"),
            "status": .string("completed"),
            "rawInput": .object([
                "CommandLine": .string("swift --version"),
                "toolSummary": .string("Check Swift version"),
            ]),
            "rawOutput": .string("Command exited with code 0.\n\nCommand output:\nApple Swift version 6.0"),
        ]))

        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_fail"),
            "name": .string("run_command"),
            "status": .string("failed"),
            "rawInput": .object([
                "CommandLine": .string("false"),
            ]),
            "rawOutput": .string("Tool is running as a background task with task id: should-not-register"),
        ]))

        #expect(bgTracker.inFlight(tabID: tabID, now: start).isEmpty)
    }

    // MARK: - schedule timers and crons

    @Test func scheduleWithDurationSecondsRegistersMonitorWithExactExpiry() throws {
        let (agTracker, bgTracker) = makeTracker()
        let tabID = UUID()

        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_sched_1"),
            "name": .string("schedule"),
            "status": .string("in_progress"),
            "rawInput": .object([
                "DurationSeconds": .number(120),
                "Prompt": .string("Check CI build\nReport any failures"),
            ]),
        ]))
        #expect(bgTracker.inFlight(tabID: tabID, now: start).isEmpty)

        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call_update"),
            "toolCallId": .string("call_sched_1"),
            "status": .string("completed"),
            "rawOutput": .string("Scheduled one-shot timer. Task id: timer-9"),
        ]))

        let entry = try #require(bgTracker.inFlight(tabID: tabID, now: start).first)
        #expect(entry.id == "timer-9")
        #expect(entry.kind == .monitor)
        #expect(entry.description == "Check CI build")
        #expect(entry.startedAt == start)
        #expect(entry.expiresAt == start.addingTimeInterval(120))
        #expect(entry.outputPath == nil)
        #expect(entry.derivesOutputPath == false)

        #expect(bgTracker.inFlight(tabID: tabID, now: start.addingTimeInterval(119)).count == 1)
        #expect(bgTracker.inFlight(tabID: tabID, now: start.addingTimeInterval(121)).isEmpty)
    }

    @Test func scheduleWithCronExpressionRegistersMonitorWithNilExpiryAndFallbacks() throws {
        let (agTracker, bgTracker) = makeTracker()
        let tabID = UUID()

        // Cron with explicit JSON task_id.
        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_cron_1"),
            "name": .string("schedule"),
            "status": .string("completed"),
            "rawInput": .object([
                "CronExpression": .string("*/5 * * * *"),
                "Prompt": .string("Poll deploy status"),
                "MaxIterations": .number(10),
                "IsDaemon": .bool(true),
            ]),
            "rawOutput": .object([
                "task_id": .string("cron-7"),
            ]),
        ]))

        // Cron omitting Prompt and explicit task ID -> falls back to CronExpression & toolCallId.
        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_cron_2"),
            "name": .string("schedule"),
            "status": .string("completed"),
            "rawInput": .object([
                "CronExpression": .string("0 * * * *"),
            ]),
            "rawOutput": .string("Cron scheduled successfully."),
        ]))

        // Failed schedule must not register.
        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_cron_err"),
            "name": .string("schedule"),
            "status": .string("error"),
            "rawInput": .object([
                "CronExpression": .string("bad cron"),
            ]),
            "rawOutput": .string("Invalid cron expression"),
        ]))

        let entries = bgTracker.inFlight(tabID: tabID, now: start)
        #expect(entries.count == 2)

        let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        let cron1 = try #require(byID["cron-7"])
        #expect(cron1.kind == .monitor)
        #expect(cron1.description == "Poll deploy status")
        #expect(cron1.expiresAt == nil)
        #expect(cron1.derivesOutputPath == false)

        let cron2 = try #require(byID["call_cron_2"])
        #expect(cron2.kind == .monitor)
        #expect(cron2.description == "0 * * * *")
        #expect(cron2.expiresAt == nil)
    }

    @Test func unrelatedToolWithScheduleInTitleDoesNotRegisterMonitor() {
        let (agTracker, bgTracker) = makeTracker()
        let tabID = UUID()

        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_read_schedule"),
            "name": .string("read_file"),
            "kind": .string("read"),
            "title": .string("Read schedule.swift"),
            "status": .string("completed"),
            "rawInput": .object(["Path": .string("/tmp/schedule.swift")]),
            "rawOutput": .string("struct Schedule {}"),
        ]))

        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_edit_manage"),
            "name": .string("edit_file"),
            "kind": .string("edit"),
            "title": .string("Edit manage_task_notes.md"),
            "status": .string("completed"),
            "rawOutput": .string("Updated file"),
        ]))

        #expect(bgTracker.inFlight(tabID: tabID, now: start).isEmpty)
    }

    // MARK: - manage_task retirement

    @Test func manageTaskKillRetiresMatchingEntry() {
        let (agTracker, bgTracker) = makeTracker()
        let tabID = UUID()

        registerCommand(agTracker, tabID: tabID, toolCallID: "c1", taskID: "cmd-1")
        registerCommand(agTracker, tabID: tabID, toolCallID: "c2", taskID: "cmd-2")
        #expect(bgTracker.inFlight(tabID: tabID, now: start).count == 2)

        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("kill_1"),
            "name": .string("manage_task"),
            "status": .string("in_progress"),
            "rawInput": .object([
                "Action": .string("kill"),
                "TaskId": .string("cmd-1"),
            ]),
        ]))
        // Still running until kill completes.
        #expect(bgTracker.inFlight(tabID: tabID, now: start).count == 2)

        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call_update"),
            "toolCallId": .string("kill_1"),
            "status": .string("completed"),
            "rawOutput": .string("Killed task cmd-1"),
        ]))

        let remaining = bgTracker.inFlight(tabID: tabID, now: start)
        #expect(remaining.map(\.id) == ["cmd-2"])
    }

    @Test func manageTaskStatusRetiresTerminalStatesAndPreservesRunningTasks() {
        let (agTracker, bgTracker) = makeTracker()
        let tabID = UUID()

        registerCommand(agTracker, tabID: tabID, toolCallID: "c1", taskID: "cmd-1")
        registerCommand(agTracker, tabID: tabID, toolCallID: "c2", taskID: "cmd-2")

        // Running status whose recent log output contains "completed" and "failed" must NOT retire.
        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("status_running"),
            "name": .string("manage_task"),
            "status": .string("completed"),
            "rawInput": .object([
                "Action": .string("status"),
                "TaskId": .string("cmd-1"),
            ]),
            "rawOutput": .string("Status: running\nRecent logs:\n10 tests completed\n1 step failed"),
        ]))
        #expect(bgTracker.inFlight(tabID: tabID, now: start).count == 2)

        // Active non-running states with trailing details (e.g. scheduled / active) + terminal log lines must NOT retire.
        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("status_scheduled"),
            "name": .string("manage_task"),
            "status": .string("completed"),
            "rawInput": .object([
                "Action": .string("status"),
                "TaskId": .string("cmd-1"),
            ]),
            "rawOutput": .string("Status: scheduled (next run in 5m)\nLast log: previous build exited with code 0"),
        ]))
        #expect(bgTracker.inFlight(tabID: tabID, now: start).count == 2)

        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("status_active_pid"),
            "name": .string("manage_task"),
            "status": .string("completed"),
            "rawInput": .object([
                "Action": .string("status"),
                "TaskId": .string("cmd-1"),
            ]),
            "rawOutput": .string("Status: active (pid 1234)\nRecent log: worker has finished setup"),
        ]))
        #expect(bgTracker.inFlight(tabID: tabID, now: start).count == 2)

        // Exited status retires cmd-1.
        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("status_exited"),
            "name": .string("manage_task"),
            "status": .string("completed"),
            "rawInput": .object([
                "Action": .string("status"),
                "TaskId": .string("cmd-1"),
            ]),
            "rawOutput": .string("Status: exited\nCommand exited with code 0."),
        ]))
        #expect(bgTracker.inFlight(tabID: tabID, now: start).map(\.id) == ["cmd-2"])

        // Error with "not found" retires cmd-2.
        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("status_missing"),
            "name": .string("manage_task"),
            "status": .string("error"),
            "rawInput": .object([
                "Action": .string("status"),
                "TaskId": .string("cmd-2"),
            ]),
            "rawOutput": .string("Task cmd-2 not found"),
        ]))
        #expect(bgTracker.inFlight(tabID: tabID, now: start).isEmpty)
    }

    @Test func manageTaskListReconcilesSafelyAndPreservesEntriesOnUnparseableOutput() {
        let (agTracker, bgTracker) = makeTracker()
        let tabID = UUID()

        registerCommand(agTracker, tabID: tabID, toolCallID: "c1", taskID: "cmd-1")
        registerCommand(agTracker, tabID: tabID, toolCallID: "c2", taskID: "cmd-2")

        // Unparseable prose must never drop tracked entries.
        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("list_garbled"),
            "name": .string("manage_task"),
            "status": .string("completed"),
            "rawInput": .object(["Action": .string("list")]),
            "rawOutput": .string("Unable to render task table at this moment."),
        ]))
        #expect(bgTracker.inFlight(tabID: tabID, now: start).count == 2)

        // Bare "no active" alongside a live task must NOT wipe tracked entries.
        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("list_no_active_timers"),
            "name": .string("manage_task"),
            "status": .string("completed"),
            "rawInput": .object(["Action": .string("list")]),
            "rawOutput": .string("No active timers\nTask id: cmd-1"),
        ]))
        #expect(bgTracker.inFlight(tabID: tabID, now: start).count == 2)

        // JSON string containing "no active" in a task description must decode as JSON before emptyListRegex.
        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("list_json_string_no_active"),
            "name": .string("manage_task"),
            "status": .string("completed"),
            "rawInput": .object(["Action": .string("list")]),
            "rawOutput": .string(#"{"tasks":[{"taskId":"cmd-1","status":"running","summary":"wait until no active alerts"},{"taskId":"cmd-2","status":"running"}]}"#),
        ]))
        #expect(bgTracker.inFlight(tabID: tabID, now: start).count == 2)

        // Safely parseable JSON list reconciles to remaining running IDs.
        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("list_json"),
            "name": .string("manage_task"),
            "status": .string("completed"),
            "rawInput": .object(["Action": .string("list")]),
            "rawOutput": .object([
                "tasks": .array([
                    .object(["taskId": .string("cmd-2"), "status": .string("running")]),
                ]),
            ]),
        ]))
        #expect(bgTracker.inFlight(tabID: tabID, now: start).map(\.id) == ["cmd-2"])

        // Explicit "No running tasks" clears the tab.
        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("list_empty"),
            "name": .string("manage_task"),
            "status": .string("completed"),
            "rawInput": .object(["Action": .string("list")]),
            "rawOutput": .string("No running tasks."),
        ]))
        #expect(bgTracker.inFlight(tabID: tabID, now: start).isEmpty)
    }

    // MARK: - Completion Notifications

    @Test func completionNotificationsRetireMatchingTasksIncludingChunkedMessages() {
        let (agTracker, bgTracker) = makeTracker()
        let tabID = UUID()

        registerCommand(agTracker, tabID: tabID, toolCallID: "c1", taskID: "cmd-1")
        registerCommand(agTracker, tabID: tabID, toolCallID: "c2", taskID: "cmd-2")
        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("s1"),
            "name": .string("schedule"),
            "status": .string("completed"),
            "rawInput": .object(["DurationSeconds": .number(60), "Prompt": .string("Wait")]),
            "rawOutput": .string("Task id: timer-1"),
        ]))
        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("s2"),
            "name": .string("schedule"),
            "status": .string("completed"),
            "rawInput": .object(["CronExpression": .string("*/5 * * * *"), "Prompt": .string("Poll")]),
            "rawOutput": .string("Task id: sched-2"),
        ]))
        #expect(bgTracker.inFlight(tabID: tabID, now: start).count == 4)

        // System-wrapped Task id "<id>" finished
        agTracker.receiveMessageText(
            tabID: tabID,
            text: "<SYSTEM_MESSAGE>\nTask id \"cmd-1\" finished with exit code 0.\n</SYSTEM_MESSAGE>"
        )
        #expect(Set(bgTracker.inFlight(tabID: tabID, now: start).map(\.id)) == ["cmd-2", "timer-1", "sched-2"])

        // Chunked notification split across two frames
        agTracker.receiveMessageText(tabID: tabID, text: "Task \"cmd-")
        #expect(Set(bgTracker.inFlight(tabID: tabID, now: start).map(\.id)) == ["cmd-2", "timer-1", "sched-2"])
        agTracker.receiveMessageText(tabID: tabID, text: "2\" exited")
        #expect(Set(bgTracker.inFlight(tabID: tabID, now: start).map(\.id)) == ["timer-1", "sched-2"])

        // Timer fired
        agTracker.receiveMessageText(tabID: tabID, text: "Timer \"timer-1\" fired")
        #expect(bgTracker.inFlight(tabID: tabID, now: start).map(\.id) == ["sched-2"])

        // Cancelled
        agTracker.receiveMessageText(tabID: tabID, text: "Schedule \"sched-2\" was cancelled")
        #expect(bgTracker.inFlight(tabID: tabID, now: start).isEmpty)
    }

    // MARK: - Exclusions & Stay Awake Lifecycle

    @Test func subagentsAndWorkflowsAreExcludedFromBackgroundTaskTracker() {
        let (agTracker, bgTracker) = makeTracker()
        let tabID = UUID()

        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("sub_1"),
            "name": .string("invoke_subagent"),
            "kind": .string("execute"),
            "status": .string("completed"),
            "rawOutput": .string("Tool is running as a background task with task id: sub-bg-1"),
        ]))
        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("wf_1"),
            "name": .string("run_workflow"),
            "kind": .string("execute"),
            "status": .string("completed"),
            "rawOutput": .string("Tool is running as a background task with task id: wf-bg-1"),
        ]))

        #expect(bgTracker.inFlight(tabID: tabID, now: start).isEmpty)
    }

    @Test func connectionClosedAndForgetReleaseStayAwakeImmediately() {
        // Use real current time because `tabsWithBackgroundTasks` reads Date().
        let (agTracker, bgTracker) = makeTracker(now: Date())
        let tabID = UUID()

        registerCommand(agTracker, tabID: tabID, toolCallID: "c1", taskID: "live-cmd-1")
        #expect(bgTracker.tabsWithBackgroundTasks.contains { $0.tabID == tabID && $0.kind == .backgroundCommand })

        agTracker.connectionClosed(tabID: tabID)
        #expect(bgTracker.inFlight(tabID: tabID).isEmpty)
        #expect(!bgTracker.tabsWithBackgroundTasks.contains { $0.tabID == tabID })

        registerCommand(agTracker, tabID: tabID, toolCallID: "c2", taskID: "live-cmd-2")
        #expect(bgTracker.tabsWithBackgroundTasks.contains { $0.tabID == tabID })

        agTracker.forget(tabID: tabID)
        #expect(bgTracker.inFlight(tabID: tabID).isEmpty)
        #expect(!bgTracker.tabsWithBackgroundTasks.contains { $0.tabID == tabID })
    }

    // MARK: - Replay Lifecycle

    @Test func replayBuffersWithoutPublishingAndSupportsRestoreCommitAndDiscard() {
        let (agTracker, bgTracker) = makeTracker()
        let tabID = UUID()

        // Seed live task prior to replay.
        registerCommand(agTracker, tabID: tabID, toolCallID: "live_c", taskID: "live-1")
        #expect(bgTracker.inFlight(tabID: tabID, now: start).map(\.id) == ["live-1"])

        // 1. beginReplay + ingest + restoreReplay
        agTracker.beginReplay(tabID: tabID)
        registerCommand(agTracker, tabID: tabID, toolCallID: "rep_1", taskID: "replayed-1")
        // Nothing published while replaying: live-1 remains visible.
        #expect(bgTracker.inFlight(tabID: tabID, now: start).map(\.id) == ["live-1"])

        agTracker.restoreReplay(tabID: tabID)
        #expect(bgTracker.inFlight(tabID: tabID, now: start).map(\.id) == ["live-1"])

        // 2. beginReplay + ingest (one unfinished, one finished during replay) + commitReplay:
        // the process that ran the unfinished one is gone.
        agTracker.beginReplay(tabID: tabID)
        registerCommand(agTracker, tabID: tabID, toolCallID: "rep_2", taskID: "replayed-unfinished")
        registerCommand(agTracker, tabID: tabID, toolCallID: "rep_3", taskID: "replayed-finished")
        agTracker.receiveMessageText(tabID: tabID, text: "Task id \"replayed-finished\" finished")
        #expect(bgTracker.inFlight(tabID: tabID, now: start).map(\.id) == ["live-1"])

        agTracker.commitReplay(tabID: tabID)
        #expect(bgTracker.inFlight(tabID: tabID, now: start).isEmpty)

        registerCommand(agTracker, tabID: tabID, toolCallID: "live_d", taskID: "live-2")
        #expect(bgTracker.inFlight(tabID: tabID, now: start).map(\.id) == ["live-2"])

        // 3. beginReplay + ingest + discardReplayAndClear
        agTracker.beginReplay(tabID: tabID)
        registerCommand(agTracker, tabID: tabID, toolCallID: "rep_4", taskID: "replayed-discarded")
        agTracker.discardReplayAndClear(tabID: tabID)
        #expect(bgTracker.inFlight(tabID: tabID, now: start).isEmpty)
    }

    // MARK: - Recurring Schedules, Title/Output False Positives & Bounds

    @Test func recurringCronStaysActiveAcrossFiringsAndHonorsMaxIterations() throws {
        var clock = start
        let bgTracker = BackgroundTaskTracker()
        let agTracker = AntigravityBackgroundTaskTracker(tracker: bgTracker, now: { clock })
        let tabID = UUID()

        // Unlimited cron, bounded cron (MaxIterations: 2), and one-shot timer.
        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("c_unlim"),
            "name": .string("schedule"),
            "status": .string("completed"),
            "rawInput": .object([
                "CronExpression": .string("*/5 * * * *"),
                "Prompt": .string("Watch deploy"),
            ]),
            "rawOutput": .string("Task id: cron-unlimited"),
        ]))
        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("c_bound"),
            "name": .string("schedule"),
            "status": .string("completed"),
            "rawInput": .object([
                "CronExpression": .string("*/5 * * * *"),
                "MaxIterations": .number(2),
                "Prompt": .string("Check twice"),
            ]),
            "rawOutput": .string("Task id: cron-bounded"),
        ]))
        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("t_once"),
            "name": .string("schedule"),
            "status": .string("completed"),
            "rawInput": .object([
                "DurationSeconds": .number(300),
                "Prompt": .string("One-shot"),
            ]),
            "rawOutput": .string("Task id: timer-once"),
        ]))
        #expect(Set(bgTracker.inFlight(tabID: tabID, now: clock).map(\.id)) == ["cron-unlimited", "cron-bounded", "timer-once"])

        // One-shot timer retires on first fire.
        agTracker.receiveMessageText(tabID: tabID, text: "Timer \"timer-once\" fired")
        #expect(Set(bgTracker.inFlight(tabID: tabID, now: clock).map(\.id)) == ["cron-unlimited", "cron-bounded"])

        // Advance clock by 20 minutes and fire both crons once: both stay active, startedAt refreshes.
        clock = start.addingTimeInterval(20 * 60)
        agTracker.receiveMessageText(tabID: tabID, text: "Cron \"cron-unlimited\" triggered")
        agTracker.receiveMessageText(tabID: tabID, text: "Schedule \"cron-bounded\" fired")
        let afterFirstFire = bgTracker.inFlight(tabID: tabID, now: clock)
        #expect(Set(afterFirstFire.map(\.id)) == ["cron-unlimited", "cron-bounded"])
        #expect(try #require(afterFirstFire.first { $0.id == "cron-unlimited" }).startedAt == clock)

        // Advance another 20 minutes (40 minutes after original start): refreshed unlimited cron is still alive.
        clock = start.addingTimeInterval(40 * 60)
        #expect(Set(bgTracker.inFlight(tabID: tabID, now: clock).map(\.id)) == ["cron-unlimited", "cron-bounded"])

        // Second fire retires bounded cron (MaxIterations: 2), unlimited cron stays active.
        agTracker.receiveMessageText(tabID: tabID, text: "Schedule \"cron-bounded\" fired")
        agTracker.receiveMessageText(tabID: tabID, text: "Cron \"cron-unlimited\" fired")
        #expect(bgTracker.inFlight(tabID: tabID, now: clock).map(\.id) == ["cron-unlimited"])

        // Terminal verb or manage_task kill retires the unlimited cron immediately.
        agTracker.receiveMessageText(tabID: tabID, text: "Cron \"cron-unlimited\" was stopped")
        #expect(bgTracker.inFlight(tabID: tabID, now: clock).isEmpty)

        // Also verify manage_task kill retires an unlimited cron.
        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("c_unlim_2"),
            "name": .string("schedule"),
            "status": .string("completed"),
            "rawInput": .object(["CronExpression": .string("*/5 * * * *"), "Prompt": .string("Watch again")]),
            "rawOutput": .string("Task id: cron-kill-me"),
        ]))
        #expect(bgTracker.inFlight(tabID: tabID, now: clock).map(\.id) == ["cron-kill-me"])
        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("kill_cron"),
            "name": .string("manage_task"),
            "status": .string("completed"),
            "rawInput": .object(["Action": .string("kill"), "TaskId": .string("cron-kill-me")]),
            "rawOutput": .string("Killed cron-kill-me"),
        ]))
        #expect(bgTracker.inFlight(tabID: tabID, now: clock).isEmpty)
    }

    @Test func backgroundedCommandWithSubagentOrWorkflowNameInTitleIsTracked() {
        let (agTracker, bgTracker) = makeTracker()
        let tabID = UUID()

        let titles = [
            "grep send_message Plume/",
            "inspect run_workflow script",
            "search invoke_subagent callers",
            "test manage_subagents cleanup",
        ]
        for (index, title) in titles.enumerated() {
            agTracker.receiveToolCall(tabID: tabID, update: .object([
                "sessionUpdate": .string("tool_call"),
                "toolCallId": .string("cmd_title_\(index)"),
                "name": .string("run_command"),
                "kind": .string("execute"),
                "title": .string(title),
                "status": .string("completed"),
                "rawOutput": .string("Tool is running as a background task with task id: bg-title-\(index)"),
            ]))
        }

        // Also verify rawName == nil with kind == "execute" and a non-prefix title containing a tool name.
        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("cmd_nil_name"),
            "kind": .string("execute"),
            "title": .string("grep send_message"),
            "status": .string("completed"),
            "rawOutput": .string("Tool is running as a background task with task id: bg-nil-name"),
        ]))

        // True prefix titles with rawName == nil remain excluded.
        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("sub_prefix"),
            "kind": .string("execute"),
            "title": .string("invoke_subagent: researcher"),
            "status": .string("completed"),
            "rawOutput": .string("Tool is running as a background task with task id: excluded-sub"),
        ]))

        let ids = Set(bgTracker.inFlight(tabID: tabID, now: start).map(\.id))
        #expect(ids == ["bg-title-0", "bg-title-1", "bg-title-2", "bg-title-3", "bg-nil-name"])
    }

    @Test func synchronousCommandPrintingBackgroundTaskPhraseIsNotTracked() {
        let (agTracker, bgTracker) = makeTracker()
        let tabID = UUID()

        // Completed command wrapper containing the phrase inside Command output.
        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("sync_wrapper"),
            "name": .string("run_command"),
            "status": .string("completed"),
            "rawOutput": .string(
                "Command exited with code 0.\n\nCommand output:\n"
                    + "Tool is running as a background task with task id: fake-wrapper-1"
            ),
        ]))

        // Mid-log occurrence in stdout without wrapper.
        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("sync_midlog"),
            "name": .string("run_command"),
            "status": .string("completed"),
            "rawOutput": .string(
                "Running grep...\n"
                    + "AntigravityBackgroundTaskTrackerTests.swift:40: Tool is running as a background task with task id: fake-midlog-1"
            ),
        ]))

        // Long multi-line output (> 20 lines) without Log output: section.
        let longLines = (1...25).map { "line \($0)" }.joined(separator: "\n")
        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("sync_long"),
            "name": .string("run_command"),
            "status": .string("completed"),
            "rawOutput": .string("Background task with task id: fake-long-1\n\(longLines)"),
        ]))

        #expect(bgTracker.inFlight(tabID: tabID, now: start).isEmpty)

        // Real harness acknowledgement with Log output: section IS tracked.
        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("real_bg_with_logs"),
            "name": .string("run_command"),
            "status": .string("completed"),
            "rawOutput": .string(
                "Tool is running as a background task with task id: real-bg-1\n"
                    + "Task logs are available at: file:///tmp/real-bg-1.log\n"
                    + "Log output:\n\(longLines)"
            ),
        ]))
        #expect(bgTracker.inFlight(tabID: tabID, now: start).map(\.id) == ["real-bg-1"])

        // Short background ack in rawOutput is still tracked even when content holds > 20 lines of rendered preview.
        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("real_bg_with_long_content"),
            "name": .string("run_command"),
            "status": .string("completed"),
            "rawOutput": .string("Tool is running as a background task with task id: real-bg-2"),
            "content": .array([
                .object(["type": .string("text"), "text": .string(longLines)]),
            ]),
        ]))
        #expect(Set(bgTracker.inFlight(tabID: tabID, now: start).map(\.id)) == ["real-bg-1", "real-bg-2"])
    }

    @Test func multiMegabyteCommandOutputIsBoundedAndDoesNotScanTail() {
        let (agTracker, bgTracker) = makeTracker()
        let tabID = UUID()

        let hugePadding = String(repeating: "x", count: 2 * 1024 * 1024)
        let hugeString = hugePadding + "\nTool is running as a background task with task id: tail-ignored"
        let extracted = AntigravityBackgroundTaskTracker.extractText(from: .string(hugeString))
        #expect(extracted.utf8.count <= 8_192)

        // Massive nested JSON object does not serialize on @MainActor.
        let hugeObject: JSONValue = .object(["blob": .string(hugePadding)])
        #expect(AntigravityBackgroundTaskTracker.extractText(from: hugeObject).isEmpty)

        agTracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("huge_cmd"),
            "name": .string("run_command"),
            "status": .string("completed"),
            "rawOutput": .string(hugeString),
        ]))
        #expect(bgTracker.inFlight(tabID: tabID, now: start).isEmpty)
    }

    // MARK: - Helpers

    private func registerCommand(
        _ tracker: AntigravityBackgroundTaskTracker,
        tabID: UUID,
        toolCallID: String,
        taskID: String
    ) {
        tracker.receiveToolCall(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string(toolCallID),
            "name": .string("run_command"),
            "status": .string("completed"),
            "rawInput": .object([
                "CommandLine": .string("sleep 60"),
                "toolSummary": .string("Background sleep \(taskID)"),
            ]),
            "rawOutput": .string("Tool is running as a background task with task id: \(taskID)"),
        ]))
    }
}
