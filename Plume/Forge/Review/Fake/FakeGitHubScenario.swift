#if DEBUG
import Foundation

/// A named starting state for the fake GitHub backend, picked with
/// `PLUME_PR_FIXTURE=<name>`. Each one is a short function over `Builder`,
/// which fills in everything a scenario leaves alone; `docs/review.md` says
/// how to add one.
nonisolated struct FakeGitHubScenario: Sendable, Identifiable {
    enum Load: Hashable, Sendable {
        case loads
        /// The first fetch never returns.
        case never
        /// Every fetch fails with this message, or by default as for a pull
        /// request that doesn't exist.
        case fails(String?)
    }

    let name: String
    var content: FakeGitHubRepository.Content = .standard
    var load: Load = .loads
    /// False when no clone is found, so Files has nothing to diff.
    var hasClone = true
    let build: @Sendable (inout Builder) -> Void

    var id: String { name }

    static let defaultName = "rich"

    /// `1` and an empty name mean the default.
    static func named(_ name: String) -> FakeGitHubScenario? {
        let wanted = name.isEmpty || name == "1" ? defaultName : name.lowercased()
        return all.first { $0.name == wanted }
    }

    func server(
        for reference: PullRequestReference,
        repository: FakeGitHubRepository.Built,
        now: @escaping @Sendable () -> Date
    ) -> FakeGitHubServer {
        var builder = Builder(reference: reference, repository: repository)
        build(&builder)
        return FakeGitHubServer(
            detail: builder.finished(),
            repository: repository,
            repositoryLabels: builder.repositoryLabels,
            assignableUsers: builder.assignableUsers,
            collaborator: builder.collaborator,
            now: now
        )
    }

    static let all: [FakeGitHubScenario] = [
        FakeGitHubScenario(name: "rich") { conversation(&$0) },
        FakeGitHubScenario(name: "theirs") { builder in
            builder.author = People.grace
            builder.detail.viewer.canReview = true
            conversation(&builder, reviewer: People.alan)
            builder.request(.user(People.ada))
        },
        FakeGitHubScenario(name: "reviewed") { builder in
            builder.author = People.grace
            builder.detail.viewer.canReview = true
            conversation(&builder, reviewer: People.alan)
            builder.review(by: People.ada, .approved, "Ship it.", at: 56, threads: [])
        },
        FakeGitHubScenario(name: "minimal") { builder in
            builder.detail.title = "Trim names"
        },
        FakeGitHubScenario(name: "checks-failing") { builder in
            builder.detail.title = "Trim names"
            builder.checks([("build", "FAILURE"), ("test", "FAILURE"), ("lint", "SUCCESS")])
            builder.detail.mergeStateStatus = .blocked
        },
        FakeGitHubScenario(name: "conflicts") { builder in
            conversation(&builder)
            builder.detail.mergeability = .conflicting
            builder.detail.mergeStateStatus = .dirty
        },
        FakeGitHubScenario(name: "merged") { builder in
            conversation(&builder)
            builder.detail.state = .merged
            builder.detail.mergeStateStatus = .unknown
            builder.event(.merged(into: "main"), by: People.ada, at: 60)
            builder.event(.closed, by: People.ada, at: 60)
        },
        FakeGitHubScenario(name: "closed") { builder in
            conversation(&builder)
            builder.detail.state = .closed
            builder.comment(by: People.ada, "Closing in favor of a smaller change.", at: 59)
            builder.event(.closed, by: People.ada, at: 59.5)
        },
        FakeGitHubScenario(name: "draft") { builder in
            builder.detail.title = "WIP: Add farewells"
            builder.detail.isDraft = true
            builder.detail.mergeStateStatus = .draft
            builder.event(.convertedToDraft, by: People.ada, at: 27)
        },
        FakeGitHubScenario(name: "large", content: .large) { builder in
            conversation(&builder)
            for index in 0..<120 {
                let hours = 60 + Double(index) * 0.5
                if index.isMultiple(of: 3) {
                    builder.event(index.isMultiple(of: 2) ? .labeled(Labels.ui) : .unlabeled(Labels.ui), by: People.ada, at: hours)
                } else {
                    let author = index.isMultiple(of: 2) ? People.grace : People.ada
                    builder.comment(by: author, "Follow-up \(index + 1): checked the generated module list again.", at: hours)
                }
            }
        },
        FakeGitHubScenario(name: "no-clone", hasClone: false) { conversation(&$0) },
        FakeGitHubScenario(name: "loading", load: .never) { _ in },
        FakeGitHubScenario(name: "error", load: .fails(nil)) { _ in },
        FakeGitHubScenario(name: "read-only") { builder in
            builder.author = People.grace
            builder.detail.viewer = PullRequestDetail.ViewerPermissions(login: People.ada.login, canComment: true, canReview: true)
            conversation(&builder, reviewer: People.alan)
        },
        FakeGitHubScenario(name: "media") { media(&$0) },
    ]

    /// Images, videos and collapsible sections in the shapes GitHub's own
    /// editor writes them, and a linked badge from another host that waits
    /// for a click. `FakeRemoteMediaFetcher` draws each one from its URL: `w`
    /// and `h` set the size, `video` in the name makes a video, `gif` an
    /// animated GIF, `svg` an SVG, `large` makes a video too big to download
    /// without a click, and `missing` fails to load.
    static func media(_ builder: inout Builder) {
        let assets = mediaAssets
        builder.detail.title = "Show attachments in the overview"
        builder.detail.body = mediaBody
        builder.comment(by: People.grace, """
        Two side by side:

        <img alt="Light" src="\(assets)/light?w=600&h=1200" height="200"> <img alt="Dark" src="\(assets)/dark?w=600&h=1200" height="200">
        """, at: 30)
        builder.review(by: People.alan, .commented, """
        <details><summary>Recording from my device</summary>

        \(assets)/device-video?w=720&h=1280

        And the full-length one:

        \(assets)/large-video?w=1280&h=720
        </details>
        """, at: 31, threads: [])
    }

    private static let mediaAssets = "https://github.com/user-attachments/assets"

    static let mediaBody = """
        Draws the screenshots and recordings people attach to a pull request.

        <img alt="Tablet compose" src="\(mediaAssets)/tablet-compose?w=1600&h=1200" height="300" />

        ![Phone compose](\(mediaAssets)/phone-compose?w=1080&h=2400)

        A recording of the whole flow:
        \(mediaAssets)/flow-video?w=1280&h=720

        An older embed, as a tag:

        <video src="\(mediaAssets)/tag-video.mov" width="320"></video>

        And one uploaded without a name:

        \(mediaAssets)/unnamed-shot?w=900&h=600

        | Before | After |
        | --- | --- |
        | <img src="\(mediaAssets)/before?w=800&h=1600" width="250"> | <img src="\(mediaAssets)/after?w=800&h=1600" width="250"> |

        A looping capture and a diagram:

        ![Typing indicator](\(mediaAssets)/typing-gif?w=480&h=270)

        <img alt="Flow diagram" src="\(mediaAssets)/flow-svg?w=600&h=300" width="400">

        <details>
        <summary><h3>Screenshots</h3></summary>

        Tablet: attach, remove, send, reply.
        <img alt="Tablet reply" src="\(mediaAssets)/tablet-reply?w=1600&h=1000" height="240" />

        | Screen | Status |
        | --- | --- |
        | Compose | Done |
        | Reply | Done |
        </details>

        <details open>
        <summary>Test plan</summary>

        - [x] Attach and remove on tablet
        - [x] Attach and remove on phone

        <details>
        <summary>Logs</summary>

        ```
        attach ok
        remove ok
        ```
        </details>
        </details>

        ![Broken upload](\(mediaAssets)/missing-shot)

        [![Build badge](https://img.shields.io/badge/build-passing?w=180&h=40)](https://example.com/ci)
        """

    /// The default conversation: a description, four reviews whose threads
    /// cover multi-line, resolved, outdated and old-side threads, labels,
    /// reviewers in every state, an assignee and mixed checks.
    static func conversation(_ builder: inout Builder, reviewer: PullRequestDetail.Actor = People.grace) {
        let author = builder.author
        let greeter = "Sources/Greeter/Greeter.swift"
        let first = builder.repository.commits[0]
        builder.detail.title = "Add farewells and trim names"
        builder.detail.body = """
        Adds **farewells** next to greetings, and trims the name before greeting it.

        - `Farewell` says goodbye the way `Greeter` says hello.
        - `Formatting` becomes `NameFormatting`.
        - The old web greeting is gone; `web/app.ts` replaces it.

        ```swift
        Greeter().greet("  Ada ")   // "Hello, Ada!"
        ```

        ## Checklist

        - [x] Trim names before greeting
        - [x] Rename `Formatting`
        - [ ] Localize the farewell

        Closes #7.
        """
        builder.event(.renamed(from: "Farewells", to: builder.detail.title), by: author, at: 26.2)
        builder.label(Labels.enhancement, Labels.needsTests, Labels.ui, by: author, at: 26.1)
        builder.assign(author, at: 26.3)
        builder.request(.team(slug: "greeter-maintainers", name: "Greeter Maintainers"), by: author, at: 26.4)
        builder.request(.user(People.katherine), by: author, at: 26.4)
        builder.checks([("build", "SUCCESS"), ("test", "IN_PROGRESS"), ("lint", "FAILURE"), ("docs", "NEUTRAL")])
        builder.detail.mergeStateStatus = .unstable

        let phrase = builder.thread(
            "PRRT_phrase", on: greeter, from: "        let count = 20", through: "        return \"phrase \\(count)\"", commit: first,
            by: reviewer, "These two lines could be one.", at: 30,
            replies: [(author, "I'd like the count named for the next change.")]
        )
        let release = builder.thread(
            "PRRT_release", on: "scripts/release.py", from: "    return int(version) + 1", commit: first,
            by: reviewer, "This breaks on the trailing newline `VERSION` ends with.", at: 30
        )
        builder.review(by: reviewer, .changesRequested, "A couple of things before this goes in.", at: 30.5, threads: [phrase, release])
        builder.comment(by: author, "Fixed the release script in the latest commit.", at: 51)

        let farewell = builder.thread(
            "PRRT_farewell", on: "Sources/Greeter/Farewell.swift", from: "        \"Goodbye, \\(name).\"",
            by: People.alan, "Should this use the trimmed name too?", at: 52, resolved: true,
            replies: [(author, "Done in `Greeter`; `Farewell` calls through it.")]
        )
        let shout = builder.thread(
            "PRRT_shout", on: greeter, from: "        greet(name).uppercased() + \"!!\"",
            by: People.alan, "Three exclamation marks is a lot.", at: 52
        )
        builder.review(by: People.alan, .changesRequested, "", at: 52.2, threads: [farewell, shout])
        builder.comment(by: People.bot, "**Build** finished: 1 failing check.", at: 52.5, minimized: true)

        let legacy = builder.thread(
            "PRRT_legacy", on: "web/legacy.js", from: "  return \"Hello, \" + name + \"!\";", side: .old,
            by: People.margaret, "Anything still loading this?", at: 53
        )
        builder.review(by: People.margaret, .commented, "The old web greeting can go once `app.ts` ships.", at: 53.1, threads: [legacy])
        builder.review(by: reviewer, .approved, "Looks good now. Thanks for the trim fix.", at: 55, threads: [])
    }
}

// MARK: - People and labels

nonisolated extension FakeGitHubScenario {
    /// Avatars are left out, so nothing reaches the network; the UI draws initials.
    enum People {
        static let ada = PullRequestDetail.Actor(login: "ada", name: "Ada Lovelace")
        static let grace = PullRequestDetail.Actor(login: "grace", name: "Grace Hopper")
        static let alan = PullRequestDetail.Actor(login: "alan", name: "Alan Turing")
        static let katherine = PullRequestDetail.Actor(login: "katherine", name: "Katherine Johnson")
        static let margaret = PullRequestDetail.Actor(login: "margaret", name: "Margaret Hamilton")
        static let bot = PullRequestDetail.Actor(login: "github-actions", isBot: true)
        static let assignable = [ada, grace, alan, katherine, margaret]
    }

    enum Labels {
        static let enhancement = PullRequestDetail.Label(id: "LA_fake_enhancement", name: "enhancement", colorHex: "a2eeef", description: "New feature or request")
        static let bug = PullRequestDetail.Label(id: "LA_fake_bug", name: "bug", colorHex: "d73a4a", description: "Something isn't working")
        static let documentation = PullRequestDetail.Label(id: "LA_fake_documentation", name: "documentation", colorHex: "0075ca")
        static let needsTests = PullRequestDetail.Label(id: "LA_fake_needs_tests", name: "needs tests", colorHex: "fbca04", description: "Add coverage before merging")
        static let ui = PullRequestDetail.Label(id: "LA_fake_ui", name: "ui", colorHex: "0e8a16")
        static let goodFirstIssue = PullRequestDetail.Label(id: "LA_fake_good_first_issue", name: "good first issue", colorHex: "7057ff")
        static let repository = [enhancement, bug, documentation, needsTests, ui, goodFirstIssue]
    }
}

// MARK: - Builder

nonisolated extension FakeGitHubScenario {
    /// A pull request over the fake repository, open and authored by the
    /// viewer, with nothing on it but its commits. Times are hours after the
    /// repository's base commit; line anchors are found by their text, so
    /// they always name real lines.
    struct Builder {
        let reference: PullRequestReference
        let repository: FakeGitHubRepository.Built
        var detail: PullRequestDetail
        var repositoryLabels = Labels.repository
        var assignableUsers = People.assignable
        var collaborator = People.grace
        private var nextID = 1

        init(reference: PullRequestReference, repository: FakeGitHubRepository.Built) {
            self.reference = reference
            self.repository = repository
            let stats = repository.stats(at: repository.head.oid)
            detail = PullRequestDetail(
                reference: reference,
                id: "PR_fake_\(reference.number)",
                title: "Add farewells",
                body: "",
                url: URL(string: reference.url)!,
                state: .open,
                isDraft: false,
                author: People.ada,
                createdAt: repository.commits[0].spec.date,
                updatedAt: repository.head.spec.date,
                baseRefName: "main",
                headRefName: "ada/farewells",
                baseRefOid: repository.base.oid,
                headRefOid: repository.head.oid,
                headRepositoryOwner: reference.owner,
                isCrossRepository: false,
                additions: stats.additions,
                deletions: stats.deletions,
                changedFiles: stats.changedFiles,
                labels: [],
                assignees: [],
                reviewers: [],
                reviewDecision: .none,
                checks: [],
                mergeability: .mergeable,
                mergeStateStatus: .clean,
                allowedMergeMethods: [.squash, .merge, .rebase],
                viewer: PullRequestDetail.ViewerPermissions(
                    login: People.ada.login,
                    canUpdate: true, canMerge: true, canResolveThreads: true, canComment: true,
                    canReview: false, canClose: true, canEditLabels: true, canEditReviewers: true, canEditAssignees: true
                ),
                timeline: repository.commits.map { commit in
                    .commits([PullRequestDetail.Commit(
                        oid: commit.oid, abbreviatedOid: String(commit.oid.prefix(7)), messageHeadline: commit.headline,
                        author: People.ada, date: commit.spec.date, checkRollup: .success
                    )])
                },
                threads: []
            )
        }

        var author: PullRequestDetail.Actor {
            get { detail.author ?? People.ada }
            set {
                detail.author = newValue
                detail.timeline = detail.timeline.map { item in
                    guard case .commits(let commits) = item else { return item }
                    return .commits(commits.map { var commit = $0; commit.author = newValue; return commit })
                }
            }
        }

        func date(_ hours: Double) -> Date {
            repository.base.spec.date.addingTimeInterval(hours * 3600)
        }

        /// The 1-based line holding exactly `text` in `path` at `commit`.
        func line(_ text: String, in path: String, at commit: FakeGitHubRepository.Commit) -> Int {
            let lines = GitDiffEngine.lines(of: commit.spec.tree[path] ?? "")
            guard let index = lines.firstIndex(of: text) else {
                preconditionFailure("Fake scenario: no line \"\(text)\" in \(path) at \(commit.headline)")
            }
            return index + 1
        }

        mutating func label(_ labels: PullRequestDetail.Label..., by actor: PullRequestDetail.Actor, at hours: Double) {
            for label in labels {
                detail.labels.append(label)
                event(.labeled(label), by: actor, at: hours)
            }
        }

        mutating func assign(_ actor: PullRequestDetail.Actor, at hours: Double) {
            detail.assignees.append(actor)
            event(.assigned(actor.login), by: author, at: hours)
        }

        mutating func request(_ identity: PullRequestDetail.Reviewer.Identity, by actor: PullRequestDetail.Actor? = nil, at hours: Double = 26.5) {
            let reviewer = PullRequestDetail.Reviewer(identity: identity, status: .requested)
            detail.reviewers.removeAll { $0.id == reviewer.id }
            detail.reviewers.append(reviewer)
            event(.reviewRequested(reviewer.displayName), by: actor ?? author, at: hours)
        }

        mutating func checks(_ checks: [(name: String, status: String)]) {
            let head = repository.head
            let runs = "https://github.com/\(reference.owner)/\(reference.repo)/actions/runs/"
            detail.checks = checks.enumerated().map { index, check in
                CheckContext(name: check.name, status: check.status, startedAt: head.spec.date, url: URL(string: runs + "\(index + 1)"))
            }
            let rollup = CheckRollup.folding(detail.checks)
            detail.timeline = detail.timeline.map { item in
                guard case .commits(let commits) = item else { return item }
                return .commits(commits.map { commit in
                    var commit = commit
                    if commit.oid == head.oid { commit.checkRollup = rollup }
                    return commit
                })
            }
        }

        mutating func event(_ kind: PullRequestDetail.Event.Kind, by actor: PullRequestDetail.Actor, at hours: Double) {
            let id = makeID("EV")
            detail.timeline.append(.event(PullRequestDetail.Event(id: id, actor: actor, date: date(hours), kind: kind)))
        }

        mutating func comment(by actor: PullRequestDetail.Actor, _ body: String, at hours: Double, minimized: Bool = false) {
            let comment = makeComment(by: actor, body, at: hours, minimized: minimized)
            detail.timeline.append(.comment(comment))
        }

        /// A thread started on `commit` (the head by default), placed in the
        /// head the way GitHub places it, so one started on an older commit
        /// may come out outdated.
        @discardableResult
        mutating func thread(
            _ id: String,
            on path: String,
            from text: String,
            through endText: String? = nil,
            side: DiffSide = .new,
            commit: FakeGitHubRepository.Commit? = nil,
            by actor: PullRequestDetail.Actor,
            _ body: String,
            at hours: Double,
            resolved: Bool = false,
            replies: [(PullRequestDetail.Actor, String)] = []
        ) -> String {
            let commit = commit ?? repository.head
            let tree = side == .old ? repository.base : commit
            let start = line(text, in: path, at: tree)
            let end = endText.map { line($0, in: path, at: tree) } ?? start
            let hunks = repository.hunks[commit.oid]?[path] ?? []
            guard let hunk = FakeGitHubServer.hunkIndex(containing: end, side: side, in: hunks),
                  FakeGitHubServer.hunkIndex(containing: start, side: side, in: hunks) == hunk
            else { preconditionFailure("Fake scenario: \(path):\(start)-\(end) is not inside one hunk") }
            var comments = [makeComment(by: actor, body, at: hours)]
            for (index, reply) in replies.enumerated() {
                comments.append(makeComment(by: reply.0, reply.1, at: hours + 0.1 * Double(index + 1)))
            }
            let thread = PullRequestDetail.ReviewThread(
                id: id, path: path, side: side, line: end, startLine: start == end ? nil : start,
                originalLine: end, isResolved: resolved, isOutdated: false, isCollapsed: resolved,
                viewerCanResolve: detail.viewer.canResolveThreads || author.login == detail.viewer.login,
                viewerCanReply: detail.viewer.canComment,
                comments: comments,
                diffHunk: FakeGitHubServer.diffHunkText(hunks[hunk], endingAt: end, side: side),
                originalStartLine: start == end ? nil : start, originalCommitOid: commit.oid
            )
            detail.threads.append(FakeGitHubServer.relocate(
                thread, from: commit.spec.tree, to: repository.head.spec.tree, hunks: repository.hunks[repository.head.oid] ?? [:]
            ))
            return thread.id
        }

        /// A review, which also sets its author's reviewer state the way
        /// GitHub's latest opinionated review does.
        mutating func review(
            by actor: PullRequestDetail.Actor,
            _ state: PullRequestDetail.Review.State,
            _ body: String,
            at hours: Double,
            threads: [String]
        ) {
            let id = makeID("PRR")
            detail.timeline.append(.review(PullRequestDetail.Review(
                id: id, author: actor, state: state, body: body, submittedAt: date(hours), threadIDs: threads
            )))
            guard actor.login != author.login else { return }
            let status: PullRequestDetail.Reviewer.Status = switch state {
            case .approved: .approved
            case .changesRequested: .changesRequested
            case .commented, .pending: .commented
            case .dismissed: .dismissed
            }
            if let index = detail.reviewers.firstIndex(where: { $0.identity == .user(actor) }) {
                if status != .commented || detail.reviewers[index].status == .requested { detail.reviewers[index].status = status }
            } else {
                detail.reviewers.append(PullRequestDetail.Reviewer(identity: .user(actor), status: status))
            }
        }

        /// The detail as a fetch returns it: the timeline in date order with
        /// adjacent commits grouped, and the review decision set.
        func finished() -> PullRequestDetail {
            var finished = detail
            let ordered = detail.timeline.enumerated().sorted { lhs, rhs in
                lhs.element.date == rhs.element.date ? lhs.offset < rhs.offset : lhs.element.date < rhs.element.date
            }.map(\.element)
            var timeline: [PullRequestDetail.TimelineItem] = []
            for item in ordered {
                if case .commits(let more) = item, case .commits(let earlier)? = timeline.last {
                    timeline[timeline.count - 1] = .commits(earlier + more)
                } else {
                    timeline.append(item)
                }
            }
            finished.timeline = timeline
            let statuses = detail.reviewers.map(\.status)
            finished.reviewDecision = statuses.contains(.changesRequested) ? .changesRequested
                : statuses.contains(.approved) ? .approved : .none
            finished.updatedAt = max(detail.updatedAt, timeline.last?.date ?? detail.updatedAt)
            return finished
        }

        private mutating func makeComment(by actor: PullRequestDetail.Actor, _ body: String, at hours: Double, minimized: Bool = false) -> PullRequestDetail.Comment {
            let id = makeID("C")
            let number = 40_000 + nextID
            return PullRequestDetail.Comment(
                id: id, databaseID: number, author: actor, body: body, createdAt: date(hours),
                url: URL(string: reference.url + "#discussion_r\(number)"),
                isMinimized: minimized, viewerDidAuthor: actor.login == detail.viewer.login
            )
        }

        private mutating func makeID(_ prefix: String) -> String {
            defer { nextID += 1 }
            return "\(prefix)_fake_scenario_\(nextID)"
        }
    }
}
#endif
