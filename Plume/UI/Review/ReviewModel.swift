import Foundation
import Observation
import os
import SwiftUI

nonisolated enum ReviewContentState: Sendable {
    case loading
    /// `version` changes with every load that lands.
    case loaded(ReviewFileBody, version: Int)
    case failed(String)
}

/// The review of one source: a task folder's working tree against a base
/// the reader picks, or two fixed commits.
///
/// Shared by every view of that source, so the detail pane and the review tab
/// agree on the selected file. All `git` work runs detached; only results land
/// here. With no view left, it drops everything but the selection, the
/// drafts and the expanded context.
@MainActor
@Observable
final class ReviewModel {
    enum Phase: Equatable {
        case idle
        case loading
        case loaded
        case failed(String)
    }

    let source: ReviewSource
    /// What `ReviewStore` files the model under, and the drafts on disk.
    let key: String
    var directory: String { source.directory }
    private(set) var phase: Phase = .idle
    /// Nil until the first listing resolves them.
    private(set) var baseOptions: ReviewBaseOptions?
    /// The reader's pick, held in memory for the folder. Nil follows
    /// `baseOptions.defaultBase`.
    private(set) var chosenBase: ReviewBase?
    private(set) var range: ResolvedDiffRange?
    private(set) var files: [DiffFileSummary] = []
    /// Every tracked and untracked file under the repository root.
    private(set) var tree = ReviewFileTree.empty
    private(set) var changedTree = ReviewFileTree.empty
    private(set) var contents: [String: ReviewContentState] = [:]
    private(set) var lastListDuration: Duration?
    private(set) var lastContentDuration: Duration?
    /// The file the reader is at: the one at the top of the diff, or the one
    /// they last picked.
    private(set) var selectedPath: String?
    /// A pick the diff has yet to scroll to.
    private(set) var revealRequest: RevealRequest?
    /// Folded to their headers in the diff, kept for the session.
    private(set) var collapsedPaths: Set<String> = []
    /// Whether the review tab shows its file list, kept for the session.
    var showsFileList = true
    /// Keeps drafts to the diff's own lines, off any expanded context, for a
    /// host whose comments the forge anchors only there.
    var commentsStayInDiff = false
    /// The draft editor's button for a new draft.
    var addCommentTitle = "Add comment"

    struct RevealRequest: Equatable {
        let path: String
        var threadID: String?
        let serial: Int
    }

    @ObservationIgnored private var watcher: DirectoryTreeWatcher?
    @ObservationIgnored private var scope: RepositoryWatchScope?
    @ObservationIgnored private var viewers = 0
    @ObservationIgnored private var isListing = false
    @ObservationIgnored private var needsRelist = false
    @ObservationIgnored private var repositoryRoot: String?
    @ObservationIgnored private var baseRefIsStale = true
    @ObservationIgnored private var headRef: String?
    @ObservationIgnored private var headRefIsStale = true
    @ObservationIgnored private var triage = ReviewChangeTriage()
    /// Working-tree paths changed since the last listing started.
    @ObservationIgnored private var pendingTouched: Set<String> = []
    /// Something other than a file edit asked for the relist, such as a
    /// moved base, so the selected diff reloads whatever changed.
    @ObservationIgnored private var pendingForcesReload = false
    /// Bumped by every listing and teardown; a load started under an older
    /// one read a file list that no longer holds.
    @ObservationIgnored private var listGeneration = 0
    /// The newest load per path. Only its result lands.
    @ObservationIgnored private var loadTokens: [String: Int] = [:]
    @ObservationIgnored private var nextLoadToken = 0
    /// Paths the reader asked to load past the line cap.
    @ObservationIgnored private var liftedCaps: Set<String> = []
    /// Files near the diff's viewport, nearest first. Only these load.
    @ObservationIgnored private var wantedPaths: [String] = []
    /// Loaded files a relist may have changed. They keep showing until
    /// their reload lands.
    @ObservationIgnored private var staleContents: Set<String> = []
    @ObservationIgnored private var nextContentVersion = 0
    @ObservationIgnored private var revealSerial = 0
    @ObservationIgnored private let untrackedCounts = UntrackedCountCache()
    @ObservationIgnored private var ignoredDirectories = IgnoredDirectories()
    /// Bumped by `release()`, which empties the lists a listing in flight
    /// compared its own against.
    @ObservationIgnored private var releaseCount = 0

    @ObservationIgnored private let draftStore: ReviewDraftStore?
    @ObservationIgnored private var draftsLoaded = false

    convenience init(directory: String) {
        self.init(source: .workingTree(directory), key: directory, draftStore: nil)
    }

    init(source: ReviewSource, key: String, draftStore: ReviewDraftStore?) {
        self.source = source
        self.key = key
        self.draftStore = draftStore
        loadDrafts()
    }

    /// The base the review compares against. A pick no longer on offer, such
    /// as an upstream since removed, falls back to the default.
    var base: ReviewBase {
        Self.effectiveBase(chosen: chosenBase, options: baseOptions)
    }

    nonisolated static func effectiveBase(chosen: ReviewBase?, options: ReviewBaseOptions?) -> ReviewBase {
        guard let options else { return chosen ?? .originDefault }
        if let chosen, options.available.contains(chosen) { return chosen }
        return options.defaultBase
    }

    /// The task folder relative to the repository root, or empty when it is
    /// the root.
    nonisolated static func scope(of directory: String, under root: String) -> String {
        let folder = RepositoryWatchScope.realPath(directory)
        let prefix = RepositoryWatchScope.realPath(root) + "/"
        return folder.hasPrefix(prefix) ? String(folder.dropFirst(prefix.count)) : ""
    }

    // MARK: Comments

    /// Drafts, kept on disk per source whether or not a view shows the
    /// review.
    private(set) var comments: [ReviewComment] = []
    /// The drafts open in an editor, and the text each editor holds.
    private(set) var editingTexts: [UUID: String] = [:]
    /// The batch waiting in the agent's queue, while it waits.
    private(set) var queuedBatch: SentBatch?

    struct SentBatch: Equatable {
        let tabID: UUID
        let blocks: [UserContentBlock]
    }

    var writtenComments: [ReviewComment] {
        comments.filter { !$0.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// Pass `side` when the reader picked one, as in a split layout; else
    /// the side follows from the lines' numbers. The new draft opens in an
    /// editor.
    @discardableResult
    func addComment(path: String, lines: [DiffLine], side: DiffSide? = nil) -> UUID? {
        guard let comment = side.flatMap({ ReviewComment(path: path, lines: lines, side: $0) })
            ?? ReviewComment(path: path, lines: lines) else { return nil }
        comments.append(comment)
        editingTexts[comment.id] = ""
        persistComments()
        return comment.id
    }

    func updateComment(_ id: UUID, body: String) {
        guard let index = comments.firstIndex(where: { $0.id == id }) else { return }
        comments[index].body = body
        if editingTexts[id] != nil { editingTexts[id] = body }
        persistComments()
    }

    func isEditing(_ id: UUID) -> Bool { editingTexts[id] != nil }

    func beginEditing(_ id: UUID) {
        guard let comment = comments.first(where: { $0.id == id }) else { return }
        editingTexts[id] = comment.body
    }

    func setEditingText(_ text: String, for id: UUID) {
        guard editingTexts[id] != nil, editingTexts[id] != text else { return }
        editingTexts[id] = text
    }

    /// Keeps the editor's text; an empty one deletes the draft.
    func saveEditing(_ id: UUID) {
        guard let text = editingTexts[id] else { return }
        editingTexts[id] = nil
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            deleteComment(id)
        } else {
            updateComment(id, body: text)
        }
    }

    /// Drops the editor's text. A draft never saved goes with it.
    func cancelEditing(_ id: UUID) {
        editingTexts[id] = nil
        if comments.first(where: { $0.id == id })?.body.isEmpty == true { deleteComment(id) }
    }

    func deleteComment(_ id: UUID) {
        comments.removeAll { $0.id == id }
        editingTexts[id] = nil
        persistComments()
    }

    func markQueued(_ batch: SentBatch?) {
        queuedBatch = batch
    }

    func clearComments() {
        comments = []
        editingTexts = [:]
        queuedBatch = nil
        persistComments()
    }

    /// Removes the drafts a sink delivered, keeping any written since.
    func markDelivered(_ ids: Set<UUID>) {
        comments.removeAll { ids.contains($0.id) }
        for id in ids { editingTexts[id] = nil }
        persistComments()
    }

    /// Drafts written before the load lands stay, after the loaded ones.
    private func loadDrafts() {
        guard let draftStore else {
            draftsLoaded = true
            return
        }
        let key = key
        Task {
            let loaded = await draftStore.load(key: key)
            let known = Set(comments.map(\.id))
            comments = loaded.filter { !known.contains($0.id) } + comments
            draftsLoaded = true
            persistComments()
        }
    }

    /// A draft with no saved body lives only in its editor, so a restart
    /// never brings back an empty card.
    private func persistComments() {
        guard let draftStore, draftsLoaded else { return }
        draftStore.save(comments.filter { !$0.body.isEmpty }, key: key)
    }

    // MARK: Threads

    /// Review threads from elsewhere, such as a forge, shown in the document
    /// after the line each one ends at.
    private(set) var inlineThreads: [ReviewInlineThread] = []
    /// The host's view for a thread, by id. Nil shows no thread rows.
    var threadContent: ((String) -> AnyView)?
    /// Bumped per thread whose content changed size without a new view.
    private(set) var threadHeightRevisions: [String: Int] = [:]

    func setInlineThreads(_ threads: [ReviewInlineThread]) {
        guard threads != inlineThreads else { return }
        inlineThreads = threads
    }

    /// Asks the document to measure the thread's row again.
    func invalidateThreadHeight(_ id: String) {
        threadHeightRevisions[id, default: 0] += 1
    }

    // MARK: Context

    /// Per file, how much of each gap the reader expanded. A load that
    /// changes the file's diff resets it.
    private(set) var expansions: [String: [Int: DiffContextExpander.Expansion]] = [:]
    /// Highlights for expanded context lines, by new line number.
    private(set) var contextSpans: [String: [Int: [CodeSyntax.Span]]] = [:]

    enum ExpandDirection: String, Equatable, Sendable {
        /// Shows lines at the bottom of the gap, above the hunk below it.
        case up
        /// Shows lines at the top of the gap, below the hunk above it.
        case down
        case all
    }

    static let expandStep = 20

    /// Shows more of the gap at `gap.index`, counting from what is already
    /// shown rather than from `gap`, which a quick second click can carry
    /// stale. Highlights for the new lines arrive later, off the main actor.
    func expand(_ path: String, gap: DiffContextExpander.Gap, _ direction: ExpandDirection) {
        guard case .loaded(.text(let body), let version) = contents[path], let newLines = body.newLines,
              let original = DiffContextExpander.gaps(of: body.hunks, newLineCount: newLines.count)
              .compactMap({ $0 }).first(where: { $0.index == gap.index })
        else { return }
        var expansion = expansions[path]?[gap.index] ?? DiffContextExpander.Expansion()
        let firstHidden = original.new.lowerBound + expansion.fromTop
        let endHidden = original.new.upperBound - expansion.fromBottom
        guard firstHidden < endHidden else { return }
        let step = min(Self.expandStep, endHidden - firstHidden)
        let revealed: Range<Int>
        switch direction {
        case .all:
            expansion.fromTop = original.count
            revealed = firstHidden ..< endHidden
        case .down:
            expansion.fromTop += step
            revealed = firstHidden ..< firstHidden + step
        case .up:
            expansion.fromBottom += step
            revealed = endHidden - step ..< endHidden
        }
        expansions[path, default: [:]][gap.index] = expansion
        let language = (path as NSString).pathExtension
        let known = contextSpans[path] ?? [:]
        let wanted = revealed.filter { known[$0] == nil && newLines.indices.contains($0 - 1) }
        guard !wanted.isEmpty else { return }
        let texts = wanted.map { newLines[$0 - 1] }
        Task {
            let spans = await Task.detached(priority: .userInitiated) {
                Dictionary(uniqueKeysWithValues: zip(wanted, texts.map { ReviewDocument.spans(for: $0, language: language) }))
            }.value
            guard case .loaded(_, let current) = contents[path], current == version else { return }
            contextSpans[path, default: [:]].merge(spans) { _, new in new }
        }
    }

    func selectBase(_ base: ReviewBase) {
        guard base != self.base else { return }
        chosenBase = base
        refresh()
    }

    /// Takes a view's reference. The first starts watching the folder,
    /// unless the range is fixed.
    func retain() {
        viewers += 1
        guard viewers == 1 else { return }
        if !source.isFixed { startWatching() }
        refresh()
    }

    func release() {
        viewers -= 1
        guard viewers <= 0 else { return }
        viewers = 0
        watcher?.stop()
        watcher = nil
        scope = nil
        baseRefIsStale = true
        headRefIsStale = true
        listGeneration += 1
        loadTokens = [:]
        triage = ReviewChangeTriage()
        pendingTouched = []
        pendingForcesReload = false
        liftedCaps = []
        staleContents = []
        wantedPaths = []
        untrackedCounts.keepOnly([])
        ignoredDirectories.removeAll()
        releaseCount += 1
        contents = [:]
        files = []
        tree = .empty
        changedTree = .empty
        range = nil
        phase = .idle
    }

    func selectFile(offset: Int) {
        guard !files.isEmpty else { return }
        let current = files.firstIndex { $0.path == selectedPath } ?? (offset > 0 ? -1 : files.count)
        let next = min(max(current + offset, 0), files.count - 1)
        reveal(files[next].path)
    }

    /// Selects `path` and asks the diff to scroll to it.
    func reveal(_ path: String) {
        selectedPath = path
        revealSerial += 1
        revealRequest = RevealRequest(path: path, serial: revealSerial)
    }

    /// Selects the thread's file and asks the diff to scroll to the thread
    /// once its row is there.
    func reveal(threadID: String, in path: String) {
        selectedPath = path
        revealSerial += 1
        revealRequest = RevealRequest(path: path, threadID: threadID, serial: revealSerial)
    }

    func consumeReveal(_ request: RevealRequest) {
        if revealRequest == request { revealRequest = nil }
    }

    /// The diff scrolled `path` to its top.
    func noteTopFile(_ path: String) {
        if selectedPath != path { selectedPath = path }
    }

    func toggleCollapsed(_ path: String) {
        if collapsedPaths.contains(path) { collapsedPaths.remove(path) } else { collapsedPaths.insert(path) }
    }

    /// The diff's files near its viewport, nearest first.
    func want(_ paths: [String]) {
        guard paths != wantedPaths else { return }
        wantedPaths = paths
        loadWanted()
    }

    private func startWatching() {
        let directory = directory
        Task {
            let scope = await Task.detached(priority: .utility) {
                try? RepositoryWatchScope.resolve(in: directory)
            }.value
            guard viewers > 0, watcher == nil, let scope else { return }
            self.scope = scope
            let watcher = DirectoryTreeWatcher(paths: scope.watchedPaths) { [weak self] batch in
                self?.handle(batch)
            }
            watcher.start()
            self.watcher = watcher
            // The stream reports only from now on; the first listing may
            // have read the tree before it started.
            refresh(reloadingSelection: false)
        }
    }

    private func handle(_ batch: DirectoryTreeWatcher.Batch) {
        guard let scope, !batch.mustRescan else {
            baseRefIsStale = true
            headRefIsStale = true
            ignoredDirectories.removeAll()
            refresh()
            return
        }
        let outcome = triage.triage(batch.paths.map(scope.classify))
        pendingTouched.formUnion(outcome.touched)
        if outcome.touched.contains(where: { ($0 as NSString).lastPathComponent == ".gitignore" }) {
            ignoredDirectories.removeAll()
        }
        if outcome.headMoved { headRefIsStale = true }
        if outcome.baseRefChanged { baseRefIsStale = true }
        if outcome.relists {
            refresh(reloadingSelection: outcome.headMoved || outcome.baseRefChanged)
            return
        }
        let unknown = outcome.unknown.filter { !ignoredDirectories.covers($0) }
        guard !unknown.isEmpty else { return }
        // Anything not ignored is a new file, or a directory holding some.
        let root = scope.root
        Task {
            let ignored = await Task.detached(priority: .utility) {
                (try? GitDiffEngine.ignoredPaths(IgnoredDirectories.queries(for: unknown), in: root)) ?? []
            }.value
            ignoredDirectories.record(ignored: ignored, above: unknown)
            let relevant = unknown.filter { !ignored.contains($0) && !ignoredDirectories.covers($0) }
            if !relevant.isEmpty { refresh(reloadingSelection: false) }
        }
    }

    private struct Listing: Sendable {
        let root: String
        /// Nil for a fixed range, which has no base to pick.
        let baseOptions: ReviewBaseOptions?
        let base: ReviewBase
        let headRef: String?
        let range: ResolvedDiffRange
        let files: [DiffFileSummary]
        let tree: ReviewFileTree
        let changedTree: ReviewFileTree
        let knownPaths: Set<String>
        let nestedRepositories: Set<String>
        /// Compared off the main actor against what the model showed when the
        /// listing started; a large tree costs real time to compare.
        let filesUnchanged: Bool
        let treeUnchanged: Bool
        let changedTreeUnchanged: Bool
        let releaseCount: Int
    }

    /// Pass `reloadingSelection: false` when only the files the watcher
    /// named should reload the selected diff.
    func refresh(reloadingSelection: Bool = true) {
        guard viewers > 0 else { return }
        if reloadingSelection { pendingForcesReload = true }
        guard !isListing else {
            needsRelist = true
            return
        }
        isListing = true
        switch phase {
        case .idle, .failed: phase = .loading
        case .loading, .loaded: break
        }
        let directory = directory
        let untrackedCounts = untrackedCounts
        let cachedRoot = repositoryRoot
        let cachedHeadRef: String?? = headRefIsStale ? nil : .some(headRef)
        // A moved `HEAD` can change the branch, and with it the stack parent
        // and upstream.
        let cachedOptions = baseRefIsStale || headRefIsStale ? nil : baseOptions
        let chosenBase = chosenBase
        let fixedRange = source.diffRange
        let shown = (files: files, tree: tree, changedTree: changedTree, releaseCount: releaseCount)
        baseRefIsStale = false
        headRefIsStale = false
        let reload = ContentReload(touched: pendingTouched, forced: pendingForcesReload)
        pendingTouched = []
        pendingForcesReload = false
        Task {
            let signpost = Log.reviewSignposter.beginInterval("ReviewList")
            let started = ContinuousClock.now
            let result = await Task.detached(priority: .userInitiated) {
                Result { () throws -> Listing in
                    if let fixedRange {
                        return try ReviewModel.fixedListing(fixedRange, directory: directory, shown: shown)
                    }
                    let root = try cachedRoot ?? GitDiffEngine.repositoryRoot(of: directory)
                    // Exit 1 means a detached `HEAD`.
                    let headRef = cachedHeadRef ?? (try? GitRunner.run(["symbolic-ref", "-q", "HEAD"], in: root))
                    let options = cachedOptions ?? GitDiffEngine.baseOptions(in: root, headRef: headRef)
                    let base = ReviewModel.effectiveBase(chosen: chosenBase, options: options)
                    let range = try GitDiffEngine.resolveWorkingTree(base: base, options: options, root: root)
                    let snapshot = try GitDiffEngine.snapshot(in: range, cache: untrackedCounts)
                    let files = snapshot.files
                    let scope = ReviewModel.scope(of: directory, under: root)
                    let tree = ReviewFileTree(paths: snapshot.listedPaths, files: files, scope: scope)
                    let changedTree = ReviewFileTree(paths: [], files: files, scope: scope)
                    return Listing(
                        root: root,
                        baseOptions: options,
                        base: base,
                        headRef: headRef,
                        range: range,
                        files: files,
                        tree: tree,
                        changedTree: changedTree,
                        knownPaths: Set(snapshot.listedPaths + files.flatMap { [$0.path, $0.oldPath].compactMap { $0 } }),
                        nestedRepositories: snapshot.nestedRepositories,
                        filesUnchanged: files == shown.files,
                        treeUnchanged: tree == shown.tree,
                        changedTreeUnchanged: changedTree == shown.changedTree,
                        releaseCount: shown.releaseCount
                    )
                }
            }.value
            let elapsed = ContinuousClock.now - started
            Log.reviewSignposter.endInterval("ReviewList", signpost)
            isListing = false
            apply(result, reload: reload, elapsed: elapsed)
            if needsRelist {
                needsRelist = false
                refresh(reloadingSelection: false)
            }
        }
    }

    private nonisolated static func fixedListing(
        _ range: DiffRange,
        directory: String,
        shown: (files: [DiffFileSummary], tree: ReviewFileTree, changedTree: ReviewFileTree, releaseCount: Int)
    ) throws -> Listing {
        let resolved = try GitDiffEngine.resolve(range, in: directory)
        let files = try GitDiffEngine.snapshot(in: resolved, listsPaths: false).files
        let scope = ReviewModel.scope(of: directory, under: resolved.repositoryRoot)
        let changedTree = ReviewFileTree(paths: [], files: files, scope: scope)
        return Listing(
            root: resolved.repositoryRoot,
            baseOptions: nil,
            base: .originDefault,
            headRef: nil,
            range: resolved,
            files: files,
            tree: changedTree,
            changedTree: changedTree,
            knownPaths: [],
            nestedRepositories: [],
            filesUnchanged: files == shown.files,
            treeUnchanged: changedTree == shown.tree,
            changedTreeUnchanged: changedTree == shown.changedTree,
            releaseCount: shown.releaseCount
        )
    }

    private struct ContentReload {
        let touched: Set<String>
        let forced: Bool
    }

    private func apply(_ result: Result<Listing, any Error>, reload: ContentReload, elapsed: Duration) {
        guard viewers > 0 else { return }
        switch result {
        case .failure(let error):
            baseRefIsStale = true
            headRefIsStale = true
            phase = .failed(error.localizedDescription)
        case .success(let listing):
            lastListDuration = elapsed
            Log.review.info("Listed \(listing.files.count) files in \(String(describing: elapsed), privacy: .public)")
            let previous = Dictionary(files.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
            listGeneration += 1
            loadTokens = [:]
            repositoryRoot = listing.root
            baseOptions = listing.baseOptions
            headRef = listing.headRef
            range = listing.range
            if let options = listing.baseOptions {
                triage = ReviewChangeTriage(
                    knownPaths: listing.knownPaths,
                    nestedRepositories: listing.nestedRepositories,
                    headRef: listing.headRef,
                    baseRef: options.watchedRef(for: listing.base)
                )
            }
            let compared = listing.releaseCount == releaseCount
            if !(compared && listing.filesUnchanged) { files = listing.files }
            if !(compared && listing.treeUnchanged) { tree = listing.tree }
            if !(compared && listing.changedTreeUnchanged) { changedTree = listing.changedTree }
            liftedCaps.formIntersection(listing.files.map(\.path))
            phase = .loaded
            // A loaded diff keeps showing until its reload lands, and reloads
            // only if this relist could have changed it.
            let listed = Dictionary(files.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
            contents = contents.filter { listed[$0.key] != nil }
            expansions = expansions.filter { listed[$0.key] != nil }
            contextSpans = contextSpans.filter { listed[$0.key] != nil }
            staleContents.formIntersection(contents.keys)
            for path in contents.keys {
                guard let file = listed[path] else { continue }
                let touched = ([file.path] + [file.oldPath].compactMap { $0 }).contains(where: reload.touched.contains)
                if reload.forced || touched || file != previous[path] { staleContents.insert(path) }
            }
            if selectedPath.flatMap({ listed[$0] }) == nil {
                selectedPath = files.first?.path
            }
            loadWanted()
        }
    }

    /// Wanted files load a few at a time, nearest first.
    private static let maxConcurrentLoads = 4

    private func loadWanted() {
        for path in wantedPaths where loadTokens.count < Self.maxConcurrentLoads {
            guard loadTokens[path] == nil else { continue }
            switch contents[path] {
            case nil, .failed: loadContent(for: path)
            // A relist dropped its load.
            case .loading: loadContent(for: path, reloading: true)
            case .loaded: if staleContents.contains(path) { loadContent(for: path, reloading: true) }
            }
        }
    }

    func loadContent(for path: String, liftingCap: Bool = false, reloading: Bool = false) {
        if liftingCap {
            // Every load after the lift is uncapped, so one in flight already
            // answers a repeated click.
            if liftedCaps.contains(path), loadTokens[path] != nil { return }
            liftedCaps.insert(path)
        }
        guard let range, let file = files.first(where: { $0.path == path }) else { return }
        let isCached = switch contents[path] {
        case .loading, .loaded: true
        case .failed, nil: false
        }
        if !liftingCap, !reloading, isCached { return }
        nextLoadToken += 1
        let token = nextLoadToken
        let generation = listGeneration
        loadTokens[path] = token
        if liftingCap || !isCached { contents[path] = .loading }
        let lineCap = liftedCaps.contains(path) ? nil : GitDiffEngine.defaultLineCap
        let previous: ReviewTextBody? = if case .loaded(.text(let body), _) = contents[path] { body } else { nil }
        Task {
            let signpost = Log.reviewSignposter.beginInterval("ReviewFile")
            let started = ContinuousClock.now
            let result = await Task.detached(priority: .userInitiated) {
                Result { () throws -> (ReviewFileBody, Bool) in
                    let content = try GitDiffEngine.content(for: file, in: range, lineCap: lineCap)
                    var newLines: [String]?
                    if case .text = content { newLines = try? GitDiffEngine.newSideLines(for: file, in: range) }
                    let body = ReviewDocument.body(for: content, path: path, newLines: newLines)
                    var unchanged = false
                    if let previous, case .text(let text) = body {
                        unchanged = text.hunks == previous.hunks && text.newLines == previous.newLines
                    }
                    return (body, unchanged)
                }
            }.value
            let elapsed = ContinuousClock.now - started
            Log.reviewSignposter.endInterval("ReviewFile", signpost)
            guard loadTokens[path] == token, generation == listGeneration else { return }
            loadTokens[path] = nil
            staleContents.remove(path)
            switch result {
            case .success(let (body, unchanged)):
                if !unchanged {
                    expansions[path] = nil
                    contextSpans[path] = nil
                }
                lastContentDuration = elapsed
                Log.review.info("Loaded \(path, privacy: .public) in \(String(describing: elapsed), privacy: .public)")
                nextContentVersion += 1
                contents[path] = .loaded(body, version: nextContentVersion)
            case .failure(let error):
                contents[path] = .failed(error.localizedDescription)
            }
            loadWanted()
        }
    }
}

/// One `ReviewModel` per key, created on first use and kept for the
/// session. A folder's own review is keyed by the folder. Deliberately not
/// observable: creating a model from a view's body must not invalidate that
/// view.
@MainActor
final class ReviewStore {
    static let shared = ReviewStore(draftStore: .shared)

    private let draftStore: ReviewDraftStore?
    private var models: [String: ReviewModel] = [:]

    init(draftStore: ReviewDraftStore? = nil) {
        self.draftStore = draftStore
    }

    func model(for directory: String) -> ReviewModel {
        model(forKey: directory, source: .workingTree(directory))
    }

    /// The model under `key`. A different source than the model's replaces
    /// it, so a key that follows a moving head, such as a pull request's,
    /// gets a fresh model; views holding the old one keep it until they go.
    func model(forKey key: String, source: ReviewSource) -> ReviewModel {
        if let model = models[key], model.source == source { return model }
        let model = ReviewModel(source: source, key: key, draftStore: draftStore)
        models[key] = model
        return model
    }
}
