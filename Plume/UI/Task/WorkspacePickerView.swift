import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// What a loaded worktree listing is keyed on.
private struct WorktreeListingKey: Equatable {
    let repository: String?
    let directory: String?
}

/// A tab's workspace, as two chips in the statusline: the folder to run
/// in, and — when that folder is a git repository — which of its worktrees,
/// with that worktree's ahead/behind and dirty markers beside it. Worktree
/// and branch answer one question, so they read as one group.
///
/// A running agent's working directory is fixed at launch, so `isEditable`
/// renders the same chips as plain labels rather than hiding them.
struct WorkspacePickerView: View, ThemedView {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.theme) var theme

    @Bindable var tab: TaskTab
    var isEditable = true
    /// How much room the branch name may take. The statusline row decides
    /// this, since it is the row's one compressible segment.
    var branchWidth: BranchWidth = .natural
    var prominence: WorkspacePickerProminence = .statusline
    /// Ahead/behind and dirty for the directory the agent is actually in.
    /// The chip names its branch when there is one, so the name and the
    /// markers beside it always come from the same `git` run.
    var state: GitState?
    /// The directory `state` describes. Usually the tab's own directory, but
    /// the caller resolves it (from the transcript, say), so it passes it in
    /// rather than leaving this view to assume the two agree.
    var stateDirectory: String?

    /// The line the resume affordance sits on, supplied by the empty state.
    /// Nil everywhere else, and the picker draws nothing for it.
    var resumeAction: (() -> Void)?

    @State private var worktrees: [GitWorktree] = []
    @State private var repositoryBranch: String?
    /// Which repository `worktrees` describes. Between choosing a workspace
    /// and `git` answering for it the old listing is still in hand, and
    /// reading it as the new one's names the wrong worktree.
    @State private var loadedRepoPath: String?
    /// The directory `git` has answered "not a repository" for.
    ///
    /// Absence of a `repoPath` cannot say this on its own: it also describes
    /// the wait before the probe returns. Naming the directory that failed
    /// keeps the worktree clause up through that wait and through a move
    /// between repositories, and drops it only once a folder is known to have
    /// no repository behind it.
    @State private var directoryWithoutRepository: String?
    @State private var recentFolders = RecentFolders.load()
    @State private var isTargetedForDrop = false
    @State private var worktreeSheetShown = false
    @State private var subfolderChoices: [String] = []

    var body: some View {
        Group {
            if prominence == .inline {
                inlineSentence
            } else {
                chipRow
            }
        }
        .background(isTargetedForDrop ? ChatRole.selection(for: colorScheme).emphasized(.divider, colorScheme: colorScheme) : .clear)
        .onDrop(
            of: [.fileURL],
            delegate: FolderDropDelegate(
                isEnabled: isEditable,
                isTargeted: $isTargetedForDrop,
                setDirectory: { setDirectory($0) }
            )
        )
        .sheet(isPresented: $worktreeSheetShown) {
            NewWorktreeSheet(tab: tab)
        }
        // `folderName` reads this cache, which only a lifecycle event may
        // fill — see `CheckoutFactsStore.load`.
        .onChange(of: directory, initial: true) { _, path in
            if let path, !path.isEmpty { CheckoutFactsStore.shared.load(path) }
        }
        // The repository answers for the project when the worktree's own
        // facts have not arrived, so it needs loading too.
        .onChange(of: tab.repoPath, initial: true) { _, path in
            if let path, !path.isEmpty { CheckoutFactsStore.shared.load(path) }
        }
        // Only needed when it differs from `directory`, but
        // loading is idempotent, so no need to check.
        .onChange(of: stateDirectory, initial: true) { _, path in
            if let path, !path.isEmpty { CheckoutFactsStore.shared.load(path) }
        }
        // `git` runs off the main actor and lands in state: a subprocess per
        // render would be ruinous, and writing observable state from `body`
        // invalidates the view being rendered.
        // Keyed on the directory as well as the repository: creating or
        // removing a worktree moves the tab inside one repository, leaving
        // `repoPath` untouched while the listing it loaded goes stale.
        .task(id: checkoutDirectory) {
            guard let directory = checkoutDirectory, !directory.isEmpty else {
                subfolderChoices = []
                return
            }
            subfolderChoices = await Task.detached { ProjectSubfolder.childFolders(of: directory) }.value
        }
        .task(id: WorktreeListingKey(repository: tab.repoPath, directory: directory)) {
            guard let repoPath = tab.repoPath else {
                worktrees = []
                repositoryBranch = nil
                loadedRepoPath = nil
                // A tab restored with no repository never passed through
                // `setDirectory`, so nothing has asked `git` about its folder
                // yet. Ask, rather than leaving the clause up forever.
                if let path = directory, !path.isEmpty {
                    let root = await GitService.shared.repositoryRoot(containing: path)
                    tab.repoPath = root
                    directoryWithoutRepository = root == nil ? path : nil
                }
                return
            }
            let loaded = await GitService.shared.worktreeListing(in: repoPath)
            worktrees = loaded.worktrees
            repositoryBranch = loaded.branch
            loadedRepoPath = repoPath
        }
    }

    // MARK: - Chips

    /// The folder chip and the ahead/behind/dirty markers hold their own
    /// intrinsic size (`.fixedSize()`); the branch name is the one segment
    /// that gives way when the row runs out of room, since it's the only
    /// thing here with room to lose without going illegible.
    private var chipRow: some View {
        HStack(spacing: Spacing.xs) {
            folderChip
                .fixedSize()
            if tab.repoPath != nil {
                branchGroup
                    .plumeID(AccessibilityID.statuslineBranch, value: workspaceValue)
            }
            if directory != nil && !directoryExists {
                Label("Folder missing", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .fixedSize()
                    .help("This directory no longer exists.")
            }
        }
    }

    // MARK: - Inline sentence

    /// The sentence broken across lines, each clause on its own, sharing one
    /// leading edge. Stacking rather than wrapping keeps the two dropdowns at
    /// a fixed place on the screen instead of moving with the text around
    /// them.
    ///
    /// Each dropdown gets a line to itself, so a long folder or branch name
    /// has the whole line's width to truncate against instead of splitting it
    /// with static words.
    ///
    /// The worktree clause is unconditional. A plain directory still names the
    /// checkout it is in, so the sentence keeps one shape and the folder
    /// dropdown never shifts as a repository is chosen.
    ///
    /// The sentence is set in the chat's own face, so the empty state reads in
    /// the same voice as the conversation that replaces it. Only the sentence
    /// and its dropdowns take it — the path, the branch and the resume line are
    /// metadata about the choice rather than part of the sentence.
    private var inlineSentence: some View {
        VStack(alignment: .leading, spacing: Spacing.xxxs) {
            Text("Start a conversation in")
                .emphasis(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                inlineFolderMenu
                if hasRepository {
                    inlineSubfolderMenu
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, dimensions.inlineGlyphLeading)
            // Held in the layout even with nothing to say. These notes arrive a
            // subprocess later than the names above them, and letting them come
            // and go moves every line below on the way in.
            Text(folderPathNote ?? " ")
                .font(typography.body.font)
                .emphasis(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.top, dimensions.inlineBranchNoteSpacing)
                .frame(maxWidth: .infinity, alignment: .leading)
            if hasRepository {
                Text("in the worktree")
                    .padding(.top, dimensions.inlineClauseSpacing)
                    .emphasis(.secondary)
                inlineWorktreeMenu
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, dimensions.inlineGlyphLeading)
                HStack(spacing: Spacing.xxs) {
                    Text("on")
                    // Distinct from the worktree's tree: this names the branch
                    // that worktree has out, not the worktree itself.
                    Image(systemName: "arrow.triangle.branch")
                        .imageScale(.small)
                    Text(worktreeBranchNote ?? "")
                        .truncationMode(.tail)
                }
                .font(typography.body.font)
                .emphasis(.secondary)
                .lineLimit(1)
                // The words go with the branch: "on" alone says nothing.
                .opacity(worktreeBranchNote == nil ? 0 : 1)
                .padding(.top, dimensions.inlineBranchNoteSpacing)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let resumeAction {
                // An inline button, not a hyperlink: the accent color alone
                // says it is clickable.
                Button(action: resumeAction) {
                    Text("or resume a conversation \u{2192}")
                        .font(typography.body.font)
                        .foregroundStyle(colors.selection)
                }
                .buttonStyle(.plain)
                .padding(.top, dimensions.inlineClauseSpacing)
                .help(resumeHelp)
                .plumeID(AccessibilityID.workspaceResumeConversation, value: resumeHelp, invoke: resumeAction)
            }
        }
        .font(proseTypography.headline.font)
        .multilineTextAlignment(.leading)
    }

    private var resumeHelp: String {
        "Continue a past \(tab.provider.displayName) conversation in this folder"
    }

    @ViewBuilder
    private var inlineFolderMenu: some View {
        if isEditable {
            Menu {
                folderMenuItems
            } label: {
                inlineLabel(folderName, glyph: .symbol("folder"))
            }
            .modifier(InlineMenuChrome(help: folderHelp))
            .plumeID(AccessibilityID.workspaceFolderMenu, value: workspaceValue)
        } else {
            inlineLabel(folderName, glyph: .symbol("folder"), isControl: false)
                .help(folderHelp)
        }
    }

    @ViewBuilder
    private var inlineSubfolderMenu: some View {
        let title = currentSubfolder ?? ProjectSubfolder.rootTitle
        Group {
            if isEditable {
                Menu {
                    SubfolderMenuItems(
                        choices: subfolderChoices,
                        checkoutRoot: checkoutDirectory,
                        choose: chooseSubfolder,
                        chooseFolder: chooseAnyFolder
                    )
                } label: {
                    inlineLabel(title, glyph: .pathSeparator)
                }
                .modifier(InlineMenuChrome(help: "Subfolder: \(title)"))
                .plumeID(AccessibilityID.workspaceSubfolderMenu, value: workspaceValue)
                .plumeMenuItems(
                    AccessibilityID.workspaceSubfolderItem,
                    [nil] + subfolderChoices.map(Optional.some),
                    label: { $0 ?? ProjectSubfolder.rootTitle },
                    invoke: chooseSubfolder
                )
                .plumeMenuItems(
                    AccessibilityID.workspaceChooseFolderItem,
                    Self.debugChoosableFolders,
                    label: { $0 },
                    invoke: chooseAnyFolder
                )
            } else {
                inlineLabel(title, glyph: .pathSeparator, isControl: false)
                    .help("Subfolder: \(title)")
            }
        }
        .font(ProjectSubfolder.labelStyle(proseTypography.headline, subfolder: currentSubfolder).font)
    }

    @ViewBuilder
    private var inlineWorktreeMenu: some View {
        if isEditable {
            Menu {
                worktreeMenuItems
            } label: {
                inlineLabel(worktreeName, glyph: .symbol("tree"))
            }
            .modifier(InlineMenuChrome(help: worktreeHelp))
            .plumeID(AccessibilityID.workspaceWorktreeMenu, value: workspaceValue)
            .modifier(worktreeItemControls)
        } else {
            inlineLabel(worktreeName, glyph: .symbol("tree"), isControl: false)
                .help(worktreeHelp)
        }
    }

    /// An underline and a trailing chevron are the only marks that this word
    /// is a control — no well, no border, no size change.
    ///
    /// The rule is drawn rather than applied with `.underline()`, which reaches
    /// only the `Text` and takes the text's own color. This one runs the width
    /// of the icon, label and chevron together.
    ///
    /// The symbols take `.imageScale`, which sizes them against whatever font
    /// the sentence is set in; giving them a font of their own would override
    /// the ambient one and freeze them at a size the sentence has outgrown.
    ///
    /// A launched agent's workspace is fixed, so its label keeps the words and
    /// drops both marks rather than advertising a menu that will not open.
    ///
    /// The label carries the sentence's full weight while the words around it
    /// step back: what you can change is what the eye should land on.
    private func inlineLabel(_ title: String, glyph: MenuLabelGlyph, isControl: Bool = true) -> some View {
        HStack(spacing: Spacing.xxs) {
            glyph.view
                .imageScale(.medium)
                .layoutPriority(1)
            // The one compressible part: the marks around it stay whole and
            // the name loses its tail instead.
            unsettledOrName(title)
                .truncationMode(.tail)
                .contentTransition(.numericText())
            if isControl {
                Image(systemName: "chevron.down")
                    .imageScale(.small)
                    .fontWeight(.semibold)
                    .layoutPriority(1)
            }
        }
        .lineLimit(1)
        .emphasis(.primary)
        .animation(.default, value: title)
        .fixedSize(horizontal: false, vertical: true)
        .overlay(alignment: .bottom) {
            if isControl {
                Rectangle()
                    .fill(colors.divider)
                    .frame(height: 1)
                    .offset(y: 2)
            }
        }
    }

    // MARK: - Folder

    @ViewBuilder
    private var folderMenuItems: some View {
        Button("Choose Folder…", action: chooseFolder)
        if !recentFolders.isEmpty {
            Divider()
        }
        ForEach(recentFolders, id: \.self) { path in
            Button(abbreviate(path)) { chooseProject(path) }
        }
    }

    private var folderChip: some View {
        chip(isEditable: isEditable, help: folderHelp) {
            Menu {
                folderMenuItems
            } label: {
                folderLabel
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .plumeID(AccessibilityID.workspaceFolderMenu, value: workspaceValue)
        } readOnly: {
            folderLabel
        }
    }

    private var folderHelp: String {
        guard let path = directory else { return "No folder chosen" }
        return "Working folder: \(abbreviate(path))"
    }

    private var folderLabel: some View {
        Label(folderName, systemImage: "folder")
    }

    /// The project the checkout belongs to, not the checkout's own directory.
    /// Switching to a linked worktree changes the working directory, and
    /// naming that directory here would make the project appear to change with
    /// it.
    private var folderName: String {
        guard let path = directory, !path.isEmpty else { return "Choose Folder" }
        if let projectName = CheckoutFactsStore.shared.facts(for: path)?.projectName {
            return projectName
        }
        // Every worktree of a repository answers with the same project, so the
        // repository's own path names it while a newly chosen directory waits.
        if let repoPath = tab.repoPath,
           let projectName = CheckoutFactsStore.shared.facts(for: repoPath)?.projectName {
            return projectName
        }
        // A folder outside a repository has no project to be named after, and
        // waiting on facts that are never coming would leave the placeholder up
        // for good. Its own name is the whole answer.
        guard hasRepository else { return (path as NSString).lastPathComponent }
        return Self.unsettledName
    }

    /// Stands in for a name that cannot be known yet. An ellipsis rather than
    /// a guess: the directory is in hand, but what it is *called* takes a
    /// subprocess to learn.
    ///
    /// The chip renders it as words, where a symbol would sit oddly among the
    /// other labels; the inline sentence swaps in the symbol through
    /// `unsettledOrName`.
    private static let unsettledName = "\u{2026}"

    /// The ellipsis as a symbol rather than three periods, so the placeholder
    /// keeps the weight and optical size of the glyphs beside it instead of
    /// drifting to the text baseline.
    private func unsettledOrName(_ title: String) -> Text {
        guard title == Self.unsettledName else { return Text(title) }
        return Text(Image(systemName: "ellipsis"))
    }

    // MARK: - Worktree

    /// The branch name and its markers under whatever ceiling the row asked
    /// for. The width belongs to the pair rather than the name alone: a frame
    /// wide enough to truncate against is wider than a short branch name, and
    /// putting it on the name would strand the markers at its far edge.
    /// Truncation comes from `chip`'s own `lineLimit(1)`.
    @ViewBuilder
    private var branchGroup: some View {
        let group = HStack(spacing: Spacing.xxs) {
            worktreeChip
            branchMarkers
            Spacer(minLength: 0)
        }
        switch branchWidth {
        case .natural:
            // Fixed at its natural width so the row's spacer, not this group,
            // absorbs the slack — the two are otherwise both flexible and
            // split it evenly.
            group
                .frame(maxWidth: dimensions.statuslineBranchMaxWidth, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
        case .flexible:
            group
                .frame(
                    minWidth: dimensions.statuslineBranchMinWidth,
                    maxWidth: dimensions.statuslineBranchMaxWidth,
                    alignment: .leading
                )
        }
    }

    @ViewBuilder
    private var worktreeMenuItems: some View {
        // The sheet takes the repository from the tab rather than asking, so
        // it has nothing to work from until one is chosen.
        Button("New Worktree…") { worktreeSheetShown = true }
            .disabled(tab.repoPath == nil)
        Divider()
        ForEach(worktrees, id: \.self) { worktree in
            Button {
                select(worktree)
            } label: {
                Text(name(for: worktree))
                if let branch = worktree.branch {
                    Text(branch)
                }
            }
        }
    }

    private var worktreeItemControls: WorktreeItemControls {
        WorktreeItemControls(
            canCreate: tab.repoPath != nil,
            worktrees: worktrees,
            name: name(for:),
            newWorktree: { worktreeSheetShown = true },
            select: select
        )
    }

    /// The tab's saved workspace as the control server reads it.
    private var workspaceValue: String {
        "kind: \(tab.workspaceKind.rawValue); folder: \(directory ?? "none"); branch: \(tab.branchName ?? "none")"
    }

    private var worktreeChip: some View {
        chip(isEditable: isEditable, help: worktreeHelp) {
            Menu {
                worktreeMenuItems
            } label: {
                worktreeLabel
            }
            .menuStyle(.borderlessButton)
            .plumeID(AccessibilityID.workspaceWorktreeMenu, value: workspaceValue)
            .modifier(worktreeItemControls)
        } readOnly: {
            worktreeLabel
        }
    }

    /// The composer and statusline have no separate branch line, so this
    /// label names the branch itself. A plain `Label(_:systemImage:)` rather
    /// than a custom icon+text row: `.borderlessButton` (below) hands the
    /// menu to an AppKit popup button, which is only reliable about
    /// preserving a real `Label`'s icon.
    @ViewBuilder
    private var worktreeLabel: some View {
        if isLinkedWorktree {
            Label(chipBranchName, systemImage: "tree")
        } else {
            Text(chipBranchName)
        }
    }

    /// The branch shown in the composer and statusline: `git`'s answer for
    /// the directory the agent is actually running in, or the tab's stored
    /// guess before that arrives.
    private var chipBranchName: String {
        guard isSettled else { return Self.unsettledName }
        let branch = GitState.displayedBranch(
            state: state,
            storedBranchName: tab.branchName,
            lastKnownBranch: GitStateStore.shared.lastKnownBranch(for: stateDirectory ?? directory)
        )
        // The repository's branch is the main checkout's, not this folder's.
        if directoryExists { return branch ?? repositoryBranch ?? "Worktree" }
        return branch ?? "Folder missing"
    }

    /// Whether the current checkout is a linked worktree. Keyed on
    /// `stateDirectory` rather than `directory`: they can
    /// differ, and this must agree with `chipBranchName`, which reads the
    /// same directory's `state`.
    private var isLinkedWorktree: Bool {
        CheckoutFactsStore.shared.facts(for: stateDirectory ?? directory)?.isWorktree ?? false
    }

    /// The worktree the tab is working in, matched on a standardized path —
    /// `git` and the stored path can spell one directory differently.
    private var selectedWorktree: GitWorktree? {
        guard isSettled, let path = checkoutDirectory.map(standardized) else { return nil }
        return worktrees.first(where: { standardized($0.path) == path })
    }

    /// Whether to say anything about worktrees at all.
    ///
    /// Assumed true until `git` says otherwise, because nearly every folder
    /// chosen here is a repository. Guessing the other way would make the
    /// common move between two repositories flicker the clause out and back,
    /// to spare a rarer case a clause that was never going to appear.
    private var hasRepository: Bool {
        guard let path = directory, !path.isEmpty else { return false }
        return directoryWithoutRepository != path
    }

    /// Whether `worktrees` describes the repository the tab is in now.
    ///
    /// Only choosing a project moves `repoPath`, so only that leaves the
    /// listing stale. Choosing a worktree stays inside one repository and its
    /// listing is already right.
    ///
    /// `repoPath` is resolved by a subprocess and lands after the directory it
    /// belongs to, so matching it alone still reads as settled in the window
    /// where the new directory sits beside the old repository. Requiring the
    /// directory to be one the listing knows closes that window.
    private var isSettled: Bool {
        guard tab.repoPath == loadedRepoPath else { return false }
        guard let path = checkoutDirectory.map(standardized), !worktrees.isEmpty else { return true }
        return worktrees.contains { standardized($0.path) == path }
    }

    /// A worktree goes by its own name in this sentence: "main" for the
    /// repository's own checkout, the directory name for a linked one (which
    /// is already effectively its branch — that is how `NewWorktreeSheet`
    /// names it). `worktreeBranchNote` names the actual branch on the line
    /// beneath, so "main" here never stands alone as a claim about what
    /// branch is checked out.
    private var worktreeName: String {
        if let worktree = selectedWorktree {
            return name(for: worktree)
        }
        guard isSettled else { return Self.unsettledName }
        return chipBranchName
    }

    /// The folder the name above it stands for — the project's own root, the
    /// same value from any of its worktrees, so the path and the name always
    /// name one thing.
    private var folderPathNote: String? {
        guard let path = directory, !path.isEmpty else { return nil }
        let root = CheckoutFactsStore.shared.facts(for: path)?.projectRoot
            ?? tab.repoPath.flatMap { CheckoutFactsStore.shared.facts(for: $0)?.projectRoot }
        guard let root else { return nil }
        guard let subfolder = currentSubfolder else { return abbreviate(root) }
        return abbreviate((root as NSString).appendingPathComponent(subfolder))
    }

    private var workingFacts: CheckoutFacts? {
        CheckoutFactsStore.shared.facts(for: directory)
    }

    private var currentSplit: ProjectSubfolder? {
        guard let path = directory else { return nil }
        return ProjectSubfolder.split(path: path, facts: workingFacts)
    }

    private var currentSubfolder: String? { currentSplit?.subfolder }

    /// The checkout's own directory, which the worktree listing names; the
    /// working directory is deeper than it when a subfolder is chosen.
    private var checkoutDirectory: String? {
        currentSplit?.checkoutRoot ?? directory
    }

    private func name(for worktree: GitWorktree) -> String {
        guard worktree.isMain else { return (worktree.path as NSString).lastPathComponent }
        return "main"
    }

    /// The branch under the worktree's name. A detached HEAD has none, and
    /// nothing is said rather than inventing a placeholder.
    private var worktreeBranchNote: String? {
        selectedWorktree?.branch ?? state?.branch
    }

    /// Named and pathed the same as whichever label this prominence shows —
    /// a worktree's name and path for the inline sentence, the branch and
    /// the directory it actually names for the composer and statusline.
    private var worktreeHelp: String {
        guard prominence == .inline else {
            let path = stateDirectory ?? directory
            guard let path else { return "Branch: \(chipBranchName)" }
            return "Branch \(chipBranchName): \(abbreviate(path))"
        }
        guard let path = directory else { return "Worktree: \(worktreeName)" }
        return "Worktree \(worktreeName): \(abbreviate(path))"
    }

    /// How this worktree stands against its upstream, and whether it holds
    /// uncommitted work.
    @ViewBuilder
    private var branchMarkers: some View {
        if let state {
            if let ahead = state.ahead, ahead > 0 {
                Text("\u{2191}\(ahead)")
                    .emphasis(.secondary)
                    .fixedSize()
                    .help("\(ahead) ahead of \(state.upstream ?? "upstream")")
            }
            if let behind = state.behind, behind > 0 {
                Text("\u{2193}\(behind)")
                    .emphasis(.secondary)
                    .fixedSize()
                    .help("\(behind) behind \(state.upstream ?? "upstream")")
            }
            // No upstream at all is worth marking: it is the common case on a
            // fresh worktree branch, and silence would read as "level with
            // upstream". An icon rather than words, so it sits beside the
            // ahead/behind markers as one more glyph instead of crowding the
            // branch name off the row.
            if !state.hasUpstream {
                Image(systemName: "network.slash")
                    .emphasis(.subtle)
                    .fixedSize()
                    .help("This branch tracks nothing")
            }
            if state.isDirty {
                Text("\u{2022}")
                    .emphasis(.secondary)
                    .fixedSize()
                    .help("Uncommitted changes")
            }
        }
    }

    private func select(_ worktree: GitWorktree) {
        TabDirectoryStore.shared.setDirectory(directoryKeepingSubfolder(in: worktree.path), forTab: tab)
        tab.branchName = worktree.branch
        tab.workspaceKind = worktree.isMain ? .directory : .worktree
        rememberProject(containing: worktree.path)
    }

    // MARK: - Chrome

    /// Both chips share their frame across edit and read-only rendering, so
    /// launching an agent doesn't reflow the row. Secondary either way: the
    /// statusline is metadata, not the thing the eye should land on.
    private func chip(
        isEditable: Bool,
        help: String,
        @ViewBuilder editable: () -> some View,
        @ViewBuilder readOnly: () -> some View
    ) -> some View {
        // The help lands on the menu itself rather than on this wrapper: the
        // tooltip has to reach the button the menu style draws.
        Group {
            if isEditable {
                editable().help(help)
            } else {
                readOnly().help(help)
            }
        }
        .labelStyle(.titleAndIcon)
        .lineLimit(1)
        .emphasis(.secondary)
    }

    /// `git` and the stored path can spell one directory differently — a
    /// trailing slash, or `..` left in.
    private func standardized(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    /// Records the project a chosen directory belongs to, never the directory
    /// itself when that is a worktree. The facts are usually cached by now;
    /// when they are not, the lookup lands after the fact rather than making
    /// the picker wait on `git`.
    private func rememberProject(containing path: String) {
        if let facts = CheckoutFactsStore.shared.facts(for: path) {
            RecentFolders.remember(facts.projectRoot)
            recentFolders = RecentFolders.load()
            return
        }
        Task {
            let root = await GitService.shared.checkoutFacts(containing: path)?.projectRoot
            RecentFolders.remember(root ?? path)
            recentFolders = RecentFolders.load()
        }
    }

    private func abbreviate(_ path: String) -> String {
        path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
    }

    /// The live value, since a tab that has reported a folder is there
    /// whatever it saved.
    private var directory: String? {
        TabDirectoryStore.shared.directory(for: tab)
    }

    private var directoryExists: Bool {
        guard let path = directory else { return false }
        return FileManager.default.fileExists(atPath: path)
    }

    // MARK: - Choosing

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        setDirectory(url.path)
    }

    /// The current subfolder carried into another checkout, when that checkout
    /// has it.
    private func directoryKeepingSubfolder(in checkout: String) -> String {
        ProjectSubfolder.existingDirectory(checkoutRoot: checkout, subfolder: currentSubfolder)
    }

    private func chooseProject(_ path: String) {
        setDirectory(path)
    }

    private func chooseSubfolder(_ name: String?) {
        guard let checkout = checkoutDirectory else { return }
        setDirectory(ProjectSubfolder.directory(checkoutRoot: checkout, subfolder: name), keepingBranch: true)
    }

    /// Folders a driver can pick without the open panel, named by
    /// `PLUME_DEBUG_CHOOSE_FOLDERS` (comma-separated).
    private static var debugChoosableFolders: [String] {
        #if DEBUG
        ProcessInfo.processInfo.environment["PLUME_DEBUG_CHOOSE_FOLDERS"]?
            .split(separator: ",").map(String.init) ?? []
        #else
        []
        #endif
    }

    /// "Choose folder…" can leave the repository, and a stored branch belongs
    /// to one repository only.
    private func chooseAnyFolder(_ path: String) {
        setDirectory(path, keepingBranch: Self.isInside(path, repository: tab.repoPath))
    }

    static func isInside(_ path: String, repository: String?) -> Bool {
        guard let repository else { return false }
        let child = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let root = URL(fileURLWithPath: repository).resolvingSymlinksInPath().path
        return child == root || child.hasPrefix(root + "/")
    }

    private func setDirectory(_ path: String, keepingBranch: Bool = false) {
        TabDirectoryStore.shared.setDirectory(path, forTab: tab)
        if !keepingBranch {
            tab.workspaceKind = .directory
            tab.branchName = nil
        }
        rememberProject(containing: path)
        // Resolved after the fact: finding the repository root is a
        // subprocess, and the picker should not wait on one to show the
        // folder the user just chose.
        Task {
            let root = await GitService.shared.repositoryRoot(containing: path)
            tab.repoPath = root
            directoryWithoutRepository = root == nil ? path : nil
        }
    }
}

/// Takes a dragged folder as the tab's working directory, and declines
/// anything else.
///
/// A plain `.onDrop(of: [.fileURL])` accepts every file URL and can only
/// inspect it after the drop, so dragging an image across the picker
/// highlights it, consumes the drop and silently discards it — the image
/// never reaches the composer's attachment target underneath. `validateDrop`
/// is the only hook that runs before the drop is claimed.
private struct FolderDropDelegate: DropDelegate {
    let isEnabled: Bool
    @Binding var isTargeted: Bool
    let setDirectory: (String) -> Void

    func validateDrop(info: DropInfo) -> Bool {
        isEnabled && !DroppedFolders.urls(in: info).isEmpty
    }

    func dropEntered(info: DropInfo) { isTargeted = true }
    func dropExited(info: DropInfo) { isTargeted = false }

    func performDrop(info: DropInfo) -> Bool {
        isTargeted = false
        guard let folder = DroppedFolders.urls(in: info).first else { return false }
        setDirectory(folder.path)
        return true
    }
}

/// How loudly the picker should present itself.
enum WorkspacePickerProminence {
    /// Metadata beside the meters: small, secondary, no chrome of its own.
    case statusline
    /// Words in a sentence. The dropdowns take the surrounding text's size and
    /// are marked only by an underline and a chevron, so the sentence reads as
    /// prose the user can edit rather than as a row of controls.
    case inline
}

/// Strips a `Menu` back to its label so it can sit in a run of text: no bezel,
/// no system disclosure arrow (the label draws its own chevron), and no claim
/// on the row's slack — an unfixed menu stretches and pushes the words after
/// it to the far edge.
///
/// `.button` is what preserves a custom label. `.borderlessButton` hands the
/// menu to an AppKit popup button, which re-renders the label as its own title
/// and discards everything else — the icon, the chevron and the rule all
/// vanish, whatever they were built from.
private struct InlineMenuChrome: ViewModifier {
    let help: String

    /// Vertical-only `fixedSize`: the label still hugs its own height, but
    /// leaving the width free is what lets a long name truncate instead of
    /// running past the container.
    func body(content: Content) -> some View {
        content
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize(horizontal: false, vertical: true)
            .help(help)
    }
}

/// How much room the statusline row is giving the branch name.
enum BranchWidth {
    /// As wide as the name needs, up to `statuslineBranchMaxWidth`.
    case natural
    /// Whatever the row has left, between `statuslineBranchMinWidth` and
    /// `statuslineBranchMaxWidth`.
    case flexible
}

/// The worktree menu's items for the control server, which never sees a
/// `Menu`'s items while it is closed.
private struct WorktreeItemControls: ViewModifier {
    let canCreate: Bool
    let worktrees: [GitWorktree]
    let name: (GitWorktree) -> String
    let newWorktree: () -> Void
    let select: (GitWorktree) -> Void

    func body(content: Content) -> some View {
        content
            .plumeMenuItem(AccessibilityID.workspaceNewWorktreeItem, isEnabled: canCreate, invoke: newWorktree)
            .plumeMenuItems(AccessibilityID.workspaceWorktreeItem, worktrees, label: name, invoke: select)
    }
}
