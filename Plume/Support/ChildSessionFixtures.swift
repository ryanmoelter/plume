#if DEBUG
import Foundation
import os // Logger string interpolation
import SwiftData

/// `PLUME_SEED_CHILD_SESSIONS`: one task per case of child sessions nested in
/// a sidebar row, each looking like real work. Folders live under
/// `/tmp/plume-fixtures/child-sessions` and never exist; their git, checkout,
/// pull request and Linear states are seeded into the stores the way
/// `SidebarFixtures` seeds its own, so nothing reads a repository or the
/// network. No tab has a session ID, so none launches `claude` before the
/// user sends it a message. Task titles stay empty, so each row's title
/// comes from its agents.
///
/// - `nested`: "Plan the refactor" on worktree `ryanm/plume-123-refactor`
///   with open PR #1231 and PLUME-123 In Progress. "Survey call sites" shares
///   its folder (wants permission). "Update the models" sits in worktree
///   `ryanm/refactor-models` with draft PR #1232 (awaiting reply, unread),
///   and "Migrate the store tests" shares that folder.
/// - `two-top`: "Fix the login bug" on worktree `ryanm/plume-140-login-crash`
///   with open PR #1401, and "Write release notes" in the `plume-site`
///   checkout on `main` with no PR; each has a child in its folder. The task
///   pins PR #1388 and links PLUME-141, beside PLUME-140 from the branch.
/// - `cap`: "Audit the docs" on worktree `ryanm/plume-150-docs-audit`, not
///   yet pushed, with PLUME-150 In Progress, and six children in its folder.
/// - `detached`: "Start the review" on worktree `ryanm/plume-160-review` with
///   PR #1601 and PLUME-160 In Review; "Review the diff", its child in another
///   task, shares the folder, with a child of its own.
/// - `lone`: "Plan the migration" on worktree `ryanm/plume-170-migration` with
///   PR #1701, and in a second task its child "Write the migration", that
///   task's only agent, in the same folder.
/// - `split`: "Triage the crash reports" on worktree `ryanm/plume-180-triage`
///   with PR #1801, and its child "Group the stack traces" in the same task
///   and folder, opened in the split's other pane, so it sits outside its
///   parent's run.
/// - `links`: where Linear and pinned PR lines go. "Rework the sync engine"
///   links PLUME-190 and pins #1902; its child "Profile the sync" has the
///   same set and shows none, and "Document the sync" adds PLUME-191 and
///   shows its whole set. In a second task, "Split the API client" and
///   "Port the API tests" share PLUME-195 at the task level, and each shows
///   its own: PLUME-196 and PLUME-197. Each of its tabs shows a one-exchange
///   chat from a transcript written under Application Support, so selecting
///   one mounts the info pane.
/// - `linked-work`: how the info pane and the sidebar pair issues with pull
///   requests, one task each. "Queue edits offline" has every pairing:
///   PLUME-210 with its branch's #2101 and pinned draft #2102, PLUME-212 with merged #2103,
///   PLUME-211 with none, #2104 whose branch names PLUME-214, #2107 for none,
///   and mentions of PLUME-213 with #2105, and of #2106. "Plan the beta" has
///   eight issues, past the cap. "Split the parser" has a stack: three
///   branches in a row for PLUME-230, a fork off them and a branch on top for
///   PLUME-231 and PLUME-232, and a root for no issue. It also pins #2310, for
///   PLUME-230 but outside the stack. "Ship the theme picker" has a stack of
///   four for PLUME-240 alone. "Export to PDF" has a stack beside unrelated
///   work: #2504 for PLUME-252, #2505 for none, and mentions of PLUME-253 and
///   #2506. "Import Markdown" has a stack that flips whole: #2601 for
///   PLUME-260 and PLUME-261, #2602 for PLUME-261 and PLUME-262, and draft
///   #2603 for PLUME-262. "Sync settings" flips without a stack: its branch's
///   #2701 for PLUME-270 and PLUME-271, and #2702 for PLUME-271, beside
///   PLUME-272 with #2703, which stays put, and #2704 for none. The rest are
///   for the sidebar's stack lines. "Rebuild the editor" has seven branches,
///   four of them unpushed and for no issue: one on top, one between its
///   lines and two at the bottom. Its checked-out #2802, for no issue, is a
///   line of its own. "Add shared folders" forks above PLUME-290's #2902:
///   PLUME-291 and PLUME-293 go one way, and #2904 for PLUME-292 the other,
///   through an unpushed branch. "Tidy the toolbar" has PLUME-300's unpushed
///   branch checked out on #3001. "Clean up the backlog" is past the sidebar's
///   four-line limit: five linked branches and two unlinked in a stack,
///   beside PLUME-315.
///
/// `PLUME_FIXTURE_LINK_DELAY=<seconds>` holds back every pull request: the
/// folders', the stacks' and the pinned ones load that long after launch, so
/// a recording catches them arriving.
@MainActor
enum ChildSessionFixtures {
    private static let root = "/tmp/plume-fixtures/child-sessions"

    private static let linkDelay = ProcessInfo.processInfo.environment["PLUME_FIXTURE_LINK_DELAY"]
        .flatMap(TimeInterval.init).flatMap { $0 > 0 ? $0 : nil }

    private static var delayedSeeds: [@MainActor () -> Void] = []

    /// Runs `seed` now, or after `PLUME_FIXTURE_LINK_DELAY` with `loading`
    /// standing in until then. Delayed ones all run in one go.
    private static func seedPullRequests(_ seed: @escaping @MainActor () -> Void, loading: () -> Void) {
        guard let linkDelay else { return seed() }
        loading()
        delayedSeeds.append(seed)
        guard delayedSeeds.count == 1 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + linkDelay) {
            MainActor.assumeIsolated {
                for seed in delayedSeeds { seed() }
                delayedSeeds = []
            }
        }
    }

    private static let project = "\(root)/Plume"

    private struct Folder {
        let path: String
        let projectRoot: String
        let branch: String
        let pullRequest: PullRequestFetchState
    }

    static func seed(_ spec: String, in context: ModelContext) -> [WorkTask] {
        var cases = spec.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        if cases.contains("all") { cases = ["nested", "two-top", "cap", "detached", "lone", "split", "links", "linked-work"] }
        let existing = (try? context.fetch(FetchDescriptor<WorkTask>())) ?? []
        var tasks: [WorkTask] = []
        seedLinearIssues()

        func place(_ tab: TaskTab, _ title: String, in folder: Folder) {
            tab.transport = .headless
            tab.workspace = .directory(folder.path, branchName: folder.branch)
            TabDirectoryStore.shared.setDirectory(folder.path, forTab: tab)
            tab.title = title
            TitleStore.shared.setTitle(title, forTab: tab.id, source: .reply)
        }
        func newTask(_ agent: String, in folder: Folder) -> (WorkTask, TaskTab) {
            let task = TaskStore.createTask(in: context, siblings: existing + tasks, placement: .bottom)
            tasks.append(task)
            let tab = task.orderedTabs[0]
            place(tab, agent, in: folder)
            return (task, tab)
        }
        func child(_ title: String, of parent: TaskTab, in task: WorkTask, folder: Folder) -> TaskTab {
            let tab = TaskStore.addChildTab(to: task, parent: parent, in: context)
            place(tab, title, in: folder)
            return tab
        }
        func set(_ status: TaskStatus, on tab: TaskTab, in task: WorkTask) {
            tab.lastStatus = status
            StatusEngine.shared.setStatus(status, taskID: task.id, tabID: tab.id, notifiable: false)
        }

        func stackedTask(
            _ title: String,
            folder name: String,
            current: String,
            _ branches: [(name: String, parent: String, pullRequest: PullRequest?)],
            reply: String = "On it."
        ) -> TaskTab {
            let pulls = Dictionary(uniqueKeysWithValues: branches.compactMap { branch in
                branch.pullRequest.map { (branch.name, $0) }
            })
            let folder = worktree(name, branch: current, pullRequest: pulls[current].map { .pullRequest($0) } ?? .noPR)
            let snapshot = StackSnapshot(
                trunk: "main",
                current: current,
                branches: Dictionary(uniqueKeysWithValues: branches.map {
                    ($0.name, StackEntry(parent: $0.parent, base: "\($0.parent)-base"))
                }),
                pushed: Set(pulls.keys)
            )
            seedPullRequests {
                StackStore.shared.seedFixture(directory: folder.path, snapshot: snapshot, pullRequests: pulls)
            } loading: {
                StackStore.shared.seedFixture(directory: folder.path, snapshot: snapshot, pullRequests: [:])
            }
            let tab = newTask(title, in: folder).1
            seedTranscript(for: tab, reply: reply)
            return tab
        }

        for seedCase in cases {
            switch seedCase {
            case "nested":
                let parentFolder = worktree("plume-123-refactor", branch: "ryanm/plume-123-refactor",
                                            pullRequest: pullRequest(1231, "Split the session store"))
                let modelsFolder = worktree("refactor-models", branch: "ryanm/refactor-models",
                                            pullRequest: pullRequest(1232, "Move models into the store", isDraft: true))
                let (task, parent) = newTask("Plan the refactor", in: parentFolder)
                set(.working, on: parent, in: task)
                let survey = child("Survey call sites", of: parent, in: task, folder: parentFolder)
                let models = child("Update the models", of: parent, in: task, folder: modelsFolder)
                _ = child("Migrate the store tests", of: models, in: task, folder: modelsFolder)
                set(.permissionNeeded, on: survey, in: task)
                set(.awaitingReply, on: models, in: task)
                UnreadStore.shared.markUnread([models.id])
            case "two-top":
                let loginFolder = worktree("plume-140-login-crash", branch: "ryanm/plume-140-login-crash",
                                           pullRequest: pullRequest(1401, "Fix the crash on login"))
                let siteFolder = seedFolder(Folder(
                    path: "\(root)/plume-site", projectRoot: "\(root)/plume-site", branch: "main", pullRequest: .noPR
                ))
                let (task, login) = newTask("Fix the login bug", in: loginFolder)
                let notes = TaskStore.addTab(to: task, kind: .agent, selecting: false, in: context)
                place(notes, "Write release notes", in: siteFolder)
                let repro = child("Reproduce the crash", of: login, in: task, folder: loginFolder)
                _ = child("Collect merged PRs", of: notes, in: task, folder: siteFolder)
                set(.questionAsked, on: repro, in: task)
                pin(1388, "Bump Sparkle to 2.7", to: login)
                _ = TaskStore.linkLinearIssue("PLUME-141", to: login)
            case "cap":
                let folder = worktree("plume-150-docs-audit", branch: "ryanm/plume-150-docs-audit", pullRequest: .localOnly)
                let (task, parent) = newTask("Audit the docs", in: folder)
                let pages = ["cli", "releasing", "testing", "chat-list", "child-sessions", "control-server"]
                let children = pages.map { child("Check docs/\($0).md", of: parent, in: task, folder: folder) }
                set(.planApproval, on: children[1], in: task)
            case "detached":
                let folder = worktree("plume-160-review", branch: "ryanm/plume-160-review",
                                      pullRequest: pullRequest(1601, "Stack the review fixes"))
                let (_, parent) = newTask("Start the review", in: folder)
                let (task, detached) = newTask("Review the diff", in: folder)
                detached.parentTabID = parent.id
                ChildSessionIndex.shared.record(child: detached, parent: parent)
                _ = child("Check the tests", of: detached, in: task, folder: folder)
            case "lone":
                let folder = worktree("plume-170-migration", branch: "ryanm/plume-170-migration",
                                      pullRequest: pullRequest(1701, "Migrate the task store"))
                let (_, parent) = newTask("Plan the migration", in: folder)
                let (_, lone) = newTask("Write the migration", in: folder)
                lone.parentTabID = parent.id
                ChildSessionIndex.shared.record(child: lone, parent: parent)
            case "split":
                let folder = worktree("plume-180-triage", branch: "ryanm/plume-180-triage",
                                      pullRequest: pullRequest(1801, "Group crash reports by frame"))
                let (task, parent) = newTask("Triage the crash reports", in: folder)
                let traces = child("Group the stack traces", of: parent, in: task, folder: folder)
                TaskStore.openInSplit(traces, side: .right, in: task)
            case "links":
                let parentFolder = worktree("plume-190-sync", branch: "ryanm/sync-engine",
                                            pullRequest: pullRequest(1901, "Rework the sync engine"))
                let (parentTask, parent) = newTask("Rework the sync engine", in: parentFolder)
                let mirror = child("Profile the sync", of: parent, in: parentTask, folder: parentFolder)
                let docs = child("Document the sync", of: parent, in: parentTask, folder: parentFolder)
                for tab in [parent, mirror] {
                    _ = TaskStore.linkLinearIssue("PLUME-190", to: tab)
                    pin(1902, "Drop the old sync queue", to: tab)
                }
                _ = TaskStore.linkLinearIssue("PLUME-190", to: docs)
                _ = TaskStore.linkLinearIssue("PLUME-191", to: docs)

                let apiFolder = worktree("plume-195-api", branch: "ryanm/api-split",
                                         pullRequest: pullRequest(1951, "Split the API client"))
                let (pairTask, api) = newTask("Split the API client", in: apiFolder)
                let tests = TaskStore.addTab(to: pairTask, kind: .agent, selecting: false, in: context)
                place(tests, "Port the API tests", in: apiFolder)
                for tab in [api, tests] { _ = TaskStore.linkLinearIssue("PLUME-195", to: tab) }
                _ = TaskStore.linkLinearIssue("PLUME-196", to: api)
                _ = TaskStore.linkLinearIssue("PLUME-197", to: tests)
                for tab in [parent, mirror, docs, api, tests] { seedTranscript(for: tab) }
            case "linked-work":
                let offlineFolder = worktree("plume-210-offline", branch: "ryanm/plume-210-offline",
                                             pullRequest: pullRequest(2101, "Queue edits while offline"))
                let (_, offline) = newTask("Queue edits offline", in: offlineFolder)
                for identifier in ["PLUME-211", "PLUME-212"] { _ = TaskStore.linkLinearIssue(identifier, to: offline) }
                pin(2102, "PLUME-210: Show what is still unsynced", isDraft: true, to: offline)
                pin(2103, "Keep both sides of a conflict", state: .merged, headBranch: "ryanm/plume-212-conflicts",
                    to: offline)
                pin(2104, "Merge old edits once they sync", headBranch: "ryanm/plume-214-compaction", to: offline)
                pin(2107, "Speed up the test suite", headBranch: "ryanm/faster-tests", to: offline)
                let mentions = [
                    seedPullRequest(2105, "Batch the sync requests", state: .merged,
                                    headBranch: "ryanm/plume-213-batching"),
                    seedPullRequest(2106, "Bump SQLite to 3.52"),
                ]
                seedTranscript(for: offline, reply: "This builds on PLUME-213. See \(mentions.map(\.url).joined(separator: " and ")).")

                let betaFolder = worktree("beta-plan", branch: "ryanm/beta-plan", pullRequest: .localOnly)
                let (_, beta) = newTask("Plan the beta", in: betaFolder)
                for number in 220...227 { _ = TaskStore.linkLinearIssue("PLUME-\(number)", to: beta) }
                seedTranscript(for: beta)

                let parserTab = stackedTask("Split the parser", folder: "plume-230-parser", current: "ryanm/plume-230-parser", [
                    ("ryanm/parser-tokens", "main", openPullRequest(2301, "Name the parser's tokens")),
                    ("ryanm/plume-230-lexer", "ryanm/parser-tokens", openPullRequest(2302, "Move the lexer to its own file")),
                    ("ryanm/plume-230-parser", "ryanm/plume-230-lexer", openPullRequest(2303, "Split the parser from the lexer")),
                    ("ryanm/plume-230-cleanup", "ryanm/plume-230-parser", openPullRequest(2304, "Drop the old parser", isDraft: true)),
                    ("ryanm/plume-232-recovery", "ryanm/plume-230-cleanup", openPullRequest(2306, "Recover after a bad token")),
                    ("ryanm/plume-231-errors", "ryanm/plume-230-cleanup", openPullRequest(2305, "Report every parse error", isDraft: true)),
                ])
                pin(2310, "PLUME-230: Document the parser", to: parserTab)
                _ = stackedTask("Ship the theme picker", folder: "plume-240-themes", current: "ryanm/plume-240-picker", [
                    ("ryanm/plume-240-model", "main", openPullRequest(2401, "Load themes from disk")),
                    ("ryanm/plume-240-preview", "ryanm/plume-240-model", openPullRequest(2402, "Draw a theme preview")),
                    ("ryanm/plume-240-picker", "ryanm/plume-240-preview", openPullRequest(2403, "Add the theme picker")),
                    ("ryanm/plume-240-docs", "ryanm/plume-240-picker", nil),
                ])
                let fontCache = seedPullRequest(2506, "Cache rendered fonts", headBranch: "ryanm/font-cache")
                let exportTab = stackedTask("Export to PDF", folder: "plume-250-export", current: "ryanm/plume-250-layout", [
                    ("ryanm/plume-250-render", "main", openPullRequest(2501, "Render a note to a page")),
                    ("ryanm/plume-250-layout", "ryanm/plume-250-render", openPullRequest(2502, "Break long notes across pages")),
                    ("ryanm/plume-251-links", "ryanm/plume-250-layout", openPullRequest(2503, "Keep links in the PDF", isDraft: true)),
                ], reply: "PLUME-253 asks for the same thing. See \(fontCache.url).")
                pin(2504, "Print from the File menu", headBranch: "ryanm/plume-252-print", to: exportTab)
                pin(2505, "Update the CI image", headBranch: "ryanm/ci-image", to: exportTab)
                // `plume-260-261` would name only PLUME-260: each identifier needs its own key.
                _ = stackedTask("Import Markdown", folder: "plume-260-import", current: "ryanm/plume-261-plume-262-tables", [
                    ("ryanm/plume-260-plume-261-parse", "main", openPullRequest(2601, "Parse Markdown into notes")),
                    ("ryanm/plume-261-plume-262-tables", "ryanm/plume-260-plume-261-parse",
                     openPullRequest(2602, "Import tables and their images")),
                    ("ryanm/plume-262-images", "ryanm/plume-261-plume-262-tables",
                     openPullRequest(2603, "Copy images into the library", isDraft: true)),
                ])

                let settingsFolder = worktree("plume-270-settings", branch: "ryanm/plume-270-plume-271-sync",
                                              pullRequest: pullRequest(2701, "Sync settings through iCloud"))
                let (_, settings) = newTask("Sync settings", in: settingsFolder)
                pin(2702, "Keep the newer change to a setting", headBranch: "ryanm/plume-271-conflicts", to: settings)
                pin(2703, "Add Reset to Defaults", headBranch: "ryanm/plume-272-reset", to: settings)
                pin(2704, "Redraw the settings icons", headBranch: "ryanm/settings-icons", to: settings)
                seedTranscript(for: settings)

                _ = stackedTask("Rebuild the editor", folder: "editor-tidy", current: "ryanm/editor-tidy", [
                    ("ryanm/editor-spike", "main", nil),
                    ("ryanm/editor-base", "ryanm/editor-spike", nil),
                    ("ryanm/editor-tidy", "ryanm/editor-base", openPullRequest(2802, "Tidy the editor's text storage")),
                    ("ryanm/plume-280-undo", "ryanm/editor-tidy", openPullRequest(2803, "Group undo by word")),
                    ("ryanm/editor-logs", "ryanm/plume-280-undo", nil),
                    ("ryanm/plume-281-tables", "ryanm/editor-logs", openPullRequest(2805, "Edit tables in place", isDraft: true)),
                    ("ryanm/editor-notes", "ryanm/plume-281-tables", nil),
                ])
                _ = stackedTask("Add shared folders", folder: "plume-291-invites", current: "ryanm/plume-291-invites", [
                    ("ryanm/plume-290-folders", "main", openPullRequest(2901, "Store shared folders")),
                    ("ryanm/plume-290-members", "ryanm/plume-290-folders", openPullRequest(2902, "List a folder's members")),
                    ("ryanm/plume-291-invites", "ryanm/plume-290-members", openPullRequest(2903, "Invite people by email")),
                    ("ryanm/folder-badges", "ryanm/plume-290-members", nil),
                    ("ryanm/plume-292-icons", "ryanm/folder-badges", openPullRequest(2904, "Badge shared folders", isDraft: true)),
                    ("ryanm/plume-293-leave", "ryanm/plume-291-invites", openPullRequest(2905, "Leave a shared folder")),
                ])
                _ = stackedTask("Tidy the toolbar", folder: "plume-300-toolbar", current: "ryanm/plume-300-toolbar", [
                    ("ryanm/toolbar-icons", "main", openPullRequest(3001, "Redraw the toolbar icons")),
                    ("ryanm/plume-300-toolbar", "ryanm/toolbar-icons", nil),
                ])
                let backlog = stackedTask("Clean up the backlog", folder: "plume-311-search", current: "ryanm/plume-311-search", [
                    ("ryanm/plume-310-index", "main", openPullRequest(3101, "Index notes in the background")),
                    ("ryanm/plume-311-search", "ryanm/plume-310-index", openPullRequest(3102, "Search every note")),
                    ("ryanm/search-names", "ryanm/plume-311-search", openPullRequest(3103, "Rename the search types")),
                    ("ryanm/plume-312-filters", "ryanm/search-names", openPullRequest(3104, "Filter by folder")),
                    ("ryanm/plume-313-recent", "ryanm/plume-312-filters", openPullRequest(3105, "Show recent searches")),
                    ("ryanm/search-spacing", "ryanm/plume-313-recent", openPullRequest(3106, "Fix the search field's spacing")),
                    ("ryanm/plume-314-keys", "ryanm/search-spacing", openPullRequest(3107, "Search from the keyboard", isDraft: true)),
                ])
                _ = TaskStore.linkLinearIssue("PLUME-315", to: backlog)
            default:
                Log.app.error("Unknown PLUME_SEED_CHILD_SESSIONS case \(seedCase, privacy: .public)")
            }
        }
        Log.app.info("Smoke harness seeded \(tasks.count) child-session task(s)")
        return tasks
    }

    /// A one-exchange transcript, so the tab shows a chat and its info pane
    /// rather than the empty state.
    private static func seedTranscript(for tab: TaskTab, reply: String = "On it.") {
        let folder = AppPaths.applicationSupport.appending(path: "fixtures/child-sessions")
        let file = folder.appending(path: "\(tab.id.uuidString).jsonl")
        let sessionID = tab.id.uuidString.lowercased()
        let cwd = tab.workingDirectoryPath ?? ""
        let rows: [[String: Any]] = [
            ["type": "user", "uuid": "\(sessionID)-1", "parentUuid": NSNull(), "isSidechain": false,
             "sessionId": sessionID, "cwd": cwd, "timestamp": "2026-12-01T10:00:00.000Z",
             "message": ["role": "user", "content": tab.title]],
            ["type": "assistant", "uuid": "\(sessionID)-2", "parentUuid": "\(sessionID)-1", "isSidechain": false,
             "sessionId": sessionID, "cwd": cwd, "timestamp": "2026-12-01T10:00:05.000Z",
             "message": ["role": "assistant", "content": [["type": "text", "text": reply]]]],
        ]
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let lines = try rows.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
            try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        } catch {
            Log.app.error("Couldn't write a fixture transcript: \(error.localizedDescription, privacy: .public)")
            return
        }
        tab.sessionJSONLPath = file.path
        TranscriptStore.shared.watch(tabID: tab.id, transcriptPath: file.path)
    }

    private static func worktree(_ name: String, branch: String, pullRequest: PullRequestFetchState) -> Folder {
        seedFolder(Folder(path: "\(root)/worktrees/\(name)", projectRoot: project, branch: branch, pullRequest: pullRequest))
    }

    /// Seeded before any row watches the folder, which keeps the stubbed
    /// branch from being raced by a real lookup.
    private static func seedFolder(_ folder: Folder) -> Folder {
        GitStateStore.shared.seedFixture(directory: folder.path, state: GitState(
            branch: folder.branch,
            upstream: folder.pullRequest == .localOnly ? nil : "origin/\(folder.branch)",
            ahead: 0,
            behind: 0,
            isDirty: false
        ))
        CheckoutFactsStore.shared.seedFixture(
            directory: folder.path,
            facts: CheckoutFacts(projectRoot: folder.projectRoot, checkoutRoot: folder.path)
        )
        seedPullRequests {
            PullRequestStore.shared.seedFixture(directory: folder.path, state: folder.pullRequest, branch: folder.branch)
        } loading: {
            PullRequestStore.shared.seedFixture(directory: folder.path, state: .loading)
        }
        return folder
    }

    private static func pullRequest(_ number: Int, _ title: String, isDraft: Bool = false) -> PullRequestFetchState {
        .pullRequest(openPullRequest(number, title, isDraft: isDraft))
    }

    private static func openPullRequest(_ number: Int, _ title: String, isDraft: Bool = false) -> PullRequest {
        PullRequest(
            number: number,
            state: .open,
            isDraft: isDraft,
            url: "https://github.com/ryanmoelter/plume/pull/\(number)",
            title: title,
            hasReviewers: true,
            checkContexts: [
                CheckContext(name: "build", conclusion: "SUCCESS"),
                CheckContext(name: "test", conclusion: "SUCCESS"),
            ]
        )
    }

    private static func pin(
        _ number: Int,
        _ title: String,
        state: PullRequestState = .open,
        isDraft: Bool = false,
        headBranch: String? = nil,
        to tab: TaskTab
    ) {
        let reference = seedPullRequest(number, title, state: state, isDraft: isDraft, headBranch: headBranch)
        TaskStore.pinPullRequest(reference, to: tab)
    }

    /// Retained under an owner of its own, because a sidebar row replaces
    /// everything its task retains.
    @discardableResult
    private static func seedPullRequest(
        _ number: Int,
        _ title: String,
        state: PullRequestState = .open,
        isDraft: Bool = false,
        headBranch: String? = nil
    ) -> PullRequestReference {
        let reference = PullRequestReference(owner: "ryanmoelter", repo: "plume", number: number)
        var entry = MentionCandidate.PullRequestEntry(
            number: number, title: title, url: reference.url, state: state, isDraft: isDraft, updatedAt: nil
        )
        entry.checkContexts = [CheckContext(name: "build", conclusion: "SUCCESS")]
        entry.headBranch = headBranch
        let owner = UUID()
        seedPullRequests {
            LinkedPullRequestStore.shared.seedFixture(reference, detail: .pullRequest(entry), owner: owner)
        } loading: {
            LinkedPullRequestStore.shared.seedFixture(reference, detail: nil, owner: owner)
        }
        return reference
    }

    private static func seedLinearIssues() {
        LinearStore.shared.seedFixtureTeamKeys(["PLUME"])
        let workspace = LinearStore.shared.browserFixture?.account.urlKey ?? "fixture"
        func issue(_ identifier: String, _ title: String, _ name: String, _ type: LinearStateType, _ color: String) {
            LinearStore.shared.seedFixture(identifier: identifier, state: .issue(LinearIssue(
                identifier: identifier,
                title: title,
                url: "https://linear.app/\(workspace)/issue/\(identifier)",
                stateName: name,
                stateType: type,
                stateColor: color,
                assigneeName: nil,
                teamKey: "PLUME"
            )))
        }
        issue("PLUME-123", "Split the session store", "In Progress", .started, "#f2c94c")
        issue("PLUME-140", "Fix the crash on login", "In Progress", .started, "#f2c94c")
        issue("PLUME-141", "Write the 0.21 release notes", "Todo", .unstarted, "#e2e2e2")
        issue("PLUME-150", "Audit the docs", "In Progress", .started, "#f2c94c")
        issue("PLUME-160", "Review the stack fixes", "In Review", .started, "#0f783c")
        issue("PLUME-190", "Rework the sync engine", "In Progress", .started, "#f2c94c")
        issue("PLUME-191", "Document the sync engine", "Todo", .unstarted, "#e2e2e2")
        issue("PLUME-195", "Split the API client", "In Progress", .started, "#f2c94c")
        issue("PLUME-196", "Move requests into modules", "Todo", .unstarted, "#e2e2e2")
        issue("PLUME-197", "Port the API tests", "Todo", .unstarted, "#e2e2e2")
        issue("PLUME-210", "Edit notes while offline", "In Progress", .started, "#f2c94c")
        issue("PLUME-211", "Show a sync badge on each note", "Todo", .unstarted, "#e2e2e2")
        issue("PLUME-212", "Resolve conflicting edits", "In Review", .started, "#0f783c")
        issue("PLUME-213", "Batch sync requests", "Done", .completed, "#5e6ad2")
        issue("PLUME-214", "Compact the edit log", "In Progress", .started, "#f2c94c")
        let betaIssues = [
            "Write the beta notes", "Check the update feed", "Test the installer", "Fix the About window",
            "Refresh the screenshots", "Update the website", "Email the testers", "Triage beta reports",
        ]
        for (offset, title) in betaIssues.enumerated() {
            issue("PLUME-\(220 + offset)", title, "Todo", .unstarted, "#e2e2e2")
        }
        issue("PLUME-230", "Split the parser", "In Progress", .started, "#f2c94c")
        issue("PLUME-231", "Report every parse error", "Todo", .unstarted, "#e2e2e2")
        issue("PLUME-232", "Recover from bad tokens", "In Review", .started, "#0f783c")
        issue("PLUME-240", "Pick a theme in Settings", "In Progress", .started, "#f2c94c")
        issue("PLUME-250", "Export a note to PDF", "In Progress", .started, "#f2c94c")
        issue("PLUME-251", "Keep links when exporting", "In Progress", .started, "#f2c94c")
        issue("PLUME-252", "Print a note", "In Review", .started, "#0f783c")
        issue("PLUME-253", "Share a note as a file", "Todo", .unstarted, "#e2e2e2")
        issue("PLUME-260", "Import a Markdown file", "In Progress", .started, "#f2c94c")
        issue("PLUME-261", "Keep tables when importing", "In Review", .started, "#0f783c")
        issue("PLUME-262", "Import a note's images", "Todo", .unstarted, "#e2e2e2")
        issue("PLUME-270", "Sync settings across Macs", "In Progress", .started, "#f2c94c")
        issue("PLUME-271", "Settle a setting changed on two Macs", "Todo", .unstarted, "#e2e2e2")
        issue("PLUME-272", "Reset settings to defaults", "In Review", .started, "#0f783c")
        issue("PLUME-280", "Undo a whole word at a time", "In Progress", .started, "#f2c94c")
        issue("PLUME-281", "Edit tables in place", "Todo", .unstarted, "#e2e2e2")
        issue("PLUME-290", "Share a folder", "In Review", .started, "#0f783c")
        issue("PLUME-291", "Invite people to a folder", "In Progress", .started, "#f2c94c")
        issue("PLUME-292", "Badge shared folders", "Todo", .unstarted, "#e2e2e2")
        issue("PLUME-293", "Leave a shared folder", "Todo", .unstarted, "#e2e2e2")
        issue("PLUME-300", "Fit the toolbar in a narrow window", "In Progress", .started, "#f2c94c")
        issue("PLUME-310", "Index notes in the background", "Done", .completed, "#5e6ad2")
        issue("PLUME-311", "Search every note", "In Progress", .started, "#f2c94c")
        issue("PLUME-312", "Filter a search by folder", "Todo", .unstarted, "#e2e2e2")
        issue("PLUME-313", "Show recent searches", "Todo", .unstarted, "#e2e2e2")
        issue("PLUME-314", "Search from the keyboard", "Todo", .unstarted, "#e2e2e2")
        issue("PLUME-315", "Write the search help page", "Todo", .unstarted, "#e2e2e2")
    }
}
#endif
