# Pull request review

## GitHub data

`PullRequestDetailStore` (`Plume/Forge/Review/`) loads one pull request and makes every write a review tab needs. `PullRequestReviewRegistry` makes one store per `PullRequestReference` and keeps it for the app's lifetime.

### Transport

Every request is `gh api graphql --input <file>`. `GitHubGraphQLRequest` builds the whole body (`query` plus `variables`), and `GitHubGraphQL.ghRunner` writes it to a temporary file. A file, not stdin, because `GHCommand` runs `gh` under an interactive login shell, and its startup files may read stdin. `gh` owns auth and the host. Plume holds no token.

Every query names the repository with `owner` and `name` variables, so the working directory does not matter. The store passes the task folder when it has one, and the home directory otherwise.

If GitHub answers with `errors[]`, `gh` prints `gh: <message>` and exits 1. `GitHubGraphQL.message(for:)` strips the prefix, so a banner shows GitHub's own words, such as "Can not approve your own pull request".

### The detail query

`GitHubPullRequestDetailQuery.detailQuery` fetches the whole pull request in one request:

- Core fields, author, labels (50), assignees (50), and the head commit's `statusCheckRollup` contexts (100), folded by `CheckContext.latestRuns`.
- `reviewRequests`, `latestOpinionatedReviews` and `latestReviews`, merged into `reviewers`.
- `mergeable`, `mergeStateStatus`, the repository's allowed merge methods, `viewerPermission` and the pull request's `viewerCan…` flags.
- `reviewThreads` (100 per page), each with its first 100 comments.
- `timelineItems` (100 per page), limited to the 17 types in `timelineItemTypes`.

If a thread list or a timeline has more pages, the store fetches them with `threadsPageQuery` and `timelinePageQuery`. It stops at `maxPages` (10) per connection and drops the rest. The model has no field that marks a truncated list.

### Assembly rules

`assemble` is pure: decoded response in, `PullRequestDetail` out.

- Consecutive commits become one `.commits` item. A hidden item between two commits does not split them.
- A thread belongs to the review of its first comment (`pullRequestReview.id`).
- A `COMMENTED` review with an empty body that started no thread is hidden. A reply made from the diff wraps itself in such a review, and GitHub's page hides it too. GitHub's `timelineItems` already leaves most of these out, so the rule is a safety net.
- A `PENDING` review shows only to its author.
- A requested reviewer stays `.requested`, even after an earlier review. Everyone else shows their latest opinionated review, or else their latest review. The pull request's author is never a reviewer.
- GitHub repeats `line` as `startLine` on a single-line thread. The model's `startLine` is nil for one.
- `viewer.canReview` means the viewer may approve or request changes, so it is false on the viewer's own pull request.

### Writes

`GitHubPullRequestMutations` builds each mutation as a pure function, with every argument in one `$input` variable. A review sends `commitOID` set to the head the viewer saw, so a push in between cannot move its threads.

- Labels and assignees are written as a diff from the current set: one add and one remove.
- Reviewers are replaced with `requestReviews(union: false)`. The store keeps the requested teams' ids so the call can name them again. A login that already reviewed is not asked again.
- Assignees and reviewers need node ids, so the store looks up logins first, one aliased `user` field per login.

After a write succeeds, the store applies its obvious effect to `detail` at once, then refetches. A refresh that started before the write is discarded. A failed write sets `lastError` and throws `GitHubGraphQLError`.

### Polling

Refreshes coalesce: a call during a running refresh waits for that one. The registry starts the first refresh when it makes a store. After that, the store polls every 60 seconds while some caller holds it active with `setActive(true)`. Calls to `setActive` must pair. A failed refresh sets `state` to `.failed` and keeps the last `detail`.

### Tests

The store takes a `GitHubGraphQL.Runner`, a closure from request to response data. Tests pass a fake that records each request and answers from a fixture, so no test runs `gh`.

The fixtures in `PlumeTests/Fixtures/Forge/pr-detail-*.json` are real responses to `detailQuery`. `GitHubPullRequestLiveTests` saves them and exercises every write against `ryanmoelter/stack-script-test#11`. It runs only with `TEST_RUNNER_PLUME_LIVE_GITHUB=1`. Run it after a change to the query, and commit the new fixtures it writes. Point writes only at `stack-script-test`.

### Offline fixture

In a Debug build, launch with `PLUME_PR_FIXTURE=1` and the registry serves every pull request from `FixturePullRequestReviewing`. Nothing reaches GitHub, and writes edit the fixture in memory.
