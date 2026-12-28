import AppKit
import Observation
import SwiftData
import SwiftUI

/// Which task, and which of its panes, the open palette is showing for.
@MainActor
@Observable
final class MarkdownOpenPrompt {
    static let shared = MarkdownOpenPrompt()

    struct Request: Equatable {
        let id = UUID()
        let taskID: UUID
        /// Nil for the focused pane.
        let pane: Int?
        /// The folder of the tab that pane shows, which the search starts from.
        let directory: String?
    }

    private(set) var request: Request?

    func show(for task: WorkTask, pane: Int? = nil) {
        let directory = TaskStore.shownTab(inPane: pane, of: task).flatMap { TabDirectoryStore.shared.directory(for: $0) }
        request = Request(taskID: task.id, pane: pane, directory: directory)
    }

    func dismiss(_ id: UUID? = nil) {
        guard let request, id == nil || request.id == id else { return }
        self.request = nil
    }
}

/// The search behind the palette: lists each scope's openable files once,
/// then ranks them off the main actor as the query changes.
@MainActor
@Observable
final class MarkdownOpenPaletteModel {
    /// The folder the rows are relative to.
    private(set) var listedRoot: String?
    private(set) var hasLoaded = false
    private(set) var rows: [MarkdownOpenRow] = []
    private(set) var selectedIndex = 0
    /// Set only once a search has taken longer than `searchingDelay`.
    private(set) var isSearching = false
    var errorMessage: String?
    var query = "" {
        didSet { if query != oldValue { search() } }
    }

    /// The tree the current query searches, ahead of its results.
    var scope: MarkdownOpenScope? {
        directory.map { MarkdownOpenScope(query: query, directory: $0, homeDirectory: homeDirectory) }
    }

    private struct Listing: Sendable {
        let files: [FileMentionMatcher.Prepared]
        let recent: [String]
        let existing: Set<String>
    }

    @ObservationIgnored private let directory: String?
    @ObservationIgnored private let homeDirectory: String
    @ObservationIgnored private var listings: [String: Listing] = [:]
    @ObservationIgnored private var loads: [String: Task<Listing, Never>] = [:]
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var finishedGeneration = 0
    /// The query `rows` answer. A refresh that answers it again keeps the
    /// selection, so Return opens the row the user arrowed to.
    @ObservationIgnored private var rowsQuery: String?
    @ObservationIgnored private let debounce: Duration
    @ObservationIgnored private let searchingDelay: Duration
    @ObservationIgnored private let listEntries: @Sendable (String) async -> [MentionCandidate.FileEntry]
    @ObservationIgnored private let refreshedEntries: @Sendable (String) async -> [MentionCandidate.FileEntry]

    init(
        directory: String?,
        homeDirectory: String = NSHomeDirectory(),
        debounce: Duration = .milliseconds(40),
        searchingDelay: Duration = .milliseconds(250),
        listEntries: @escaping @Sendable (String) async -> [MentionCandidate.FileEntry] = {
            await FileMentionIndex.shared.entries(in: $0)
        },
        refreshedEntries: (@Sendable (String) async -> [MentionCandidate.FileEntry])? = nil
    ) {
        self.refreshedEntries = refreshedEntries ?? { directory in
            await FileMentionIndex.shared.settle()
            return await FileMentionIndex.shared.entries(in: directory)
        }
        self.directory = directory
        self.homeDirectory = homeDirectory
        self.debounce = debounce
        self.searchingDelay = searchingDelay
        self.listEntries = listEntries
    }

    var selectedRow: MarkdownOpenRow? {
        rows.indices.contains(selectedIndex) ? rows[selectedIndex] : nil
    }

    func start() {
        guard !hasLoaded, searchTask == nil else { return }
        search()
    }

    private func listing(for root: String) async -> Listing {
        if let listing = listings[root] { return listing }
        if let load = loads[root] { return await load.value }
        let listEntries = listEntries
        let load = Task { await Self.prepare(listEntries(root), root: root) }
        loads[root] = load
        let listing = await load.value
        listings[root] = listing
        loads[root] = nil
        refresh(root)
        return listing
    }

    /// The index answers with a stale listing while it refreshes, so a file
    /// made since the last listing shows up once it lands.
    private func refresh(_ root: String) {
        let refreshedEntries = refreshedEntries
        Task {
            let refreshed = await Self.prepare(refreshedEntries(root), root: root)
            guard refreshed.existing != listings[root]?.existing else { return }
            listings[root] = refreshed
            if scope?.root == root { search() }
        }
    }

    private nonisolated static func prepare(_ entries: [MentionCandidate.FileEntry], root: String) async -> Listing {
        await Task.detached(priority: .userInitiated) {
            let files = MarkdownOpenSearch.openableFiles(in: entries)
            let prepared = files.map(FileMentionMatcher.Prepared.init)
            return Listing(
                files: prepared,
                recent: MarkdownOpenSearch.byRecency(files, root: root).prefix(MarkdownOpenSearch.resultLimit).map(\.path),
                existing: Set(prepared.map(\.entry.path))
            )
        }.value
    }

    /// Waits for the search the current query started.
    func settle() async {
        await searchTask?.value
    }

    func moveSelection(by delta: Int) {
        guard !rows.isEmpty else { return }
        selectedIndex = min(max(selectedIndex + delta, 0), rows.count - 1)
    }

    func select(_ row: MarkdownOpenRow) {
        if let index = rows.firstIndex(of: row) { selectedIndex = index }
    }

    private func search() {
        generation += 1
        let generation = generation
        searchTask?.cancel()
        errorMessage = nil
        let query = query
        let scope = scope
        let debounce = query.isEmpty ? nil : debounce
        searchTask = Task {
            if let debounce { try? await Task.sleep(for: debounce) }
            guard !Task.isCancelled, generation == self.generation else { return }
            guard let scope else {
                rows = []
                rowsQuery = query
                listedRoot = nil
                hasLoaded = true
                finishedGeneration = generation
                isSearching = false
                return
            }
            let listing = await listing(for: scope.root)
            guard !Task.isCancelled, generation == self.generation else { return }
            let results: [String]
            if scope.text.trimmingCharacters(in: .whitespaces).isEmpty {
                results = listing.recent
            } else {
                results = await Task.detached(priority: .userInitiated) {
                    let unlisted = MarkdownOpenSearch.unlistedMedia(scope.text, listed: listing.existing, root: scope.root)
                    return (unlisted.map { [$0] } ?? []) + MarkdownOpenSearch.matches(scope.text, in: listing.files)
                }.value
            }
            guard generation == self.generation else { return }
            let selectedID = rowsQuery == query ? selectedRow?.id : nil
            rows = MarkdownOpenSearch.rows(
                results: results, query: scope.text, existing: listing.existing, scopePrefix: scope.prefix)
            rowsQuery = query
            listedRoot = scope.root
            hasLoaded = true
            selectedIndex = selectedID.flatMap { id in rows.firstIndex { $0.id == id } } ?? 0
            finishedGeneration = generation
            isSearching = false
        }
        let searchingDelay = searchingDelay
        Task {
            try? await Task.sleep(for: searchingDelay)
            if generation == self.generation, finishedGeneration < generation { isSearching = true }
        }
    }

    /// The absolute path of the file `row` names, creating it first for a
    /// create row.
    func path(for row: MarkdownOpenRow) async throws -> String? {
        switch row {
        case .file(let relative):
            guard let listedRoot else { return nil }
            return URL(fileURLWithPath: listedRoot, isDirectory: true).appending(path: relative).path
        case .create(let typed):
            guard let directory else { return nil }
            let scope = MarkdownOpenScope(query: typed, directory: directory, homeDirectory: homeDirectory)
            return try await Task.detached(priority: .userInitiated) {
                try MarkdownNewFilePath.create(scope.text, in: scope.root)
            }.value
        case .cannotCreate(let problem):
            throw problem
        }
    }
}

/// Shows the open palette over a task's tabs while `MarkdownOpenPrompt`
/// asks for it.
struct MarkdownOpenPaletteHost: View {
    let task: WorkTask
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var height: CGFloat = 0

    private var request: MarkdownOpenPrompt.Request? {
        MarkdownOpenPrompt.shared.request.flatMap { $0.taskID == task.id ? $0 : nil }
    }

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            .overlay(alignment: .top) {
                if let request {
                    MarkdownOpenPalette(task: task, request: request)
                        .id(request.id)
                        .padding(.top, max(Spacing.base, height * 0.16))
                        .padding(.horizontal, Spacing.l)
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .scale(scale: 0.96, anchor: .top).combined(with: .opacity)
                        )
                }
            }
            .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.28, bounce: 0.18), value: request?.id)
    }
}

/// A Spotlight-style finder for the project's markdown, images and
/// videos, with a row that creates the typed markdown file and a button for
/// the open panel.
struct MarkdownOpenPalette: View {
    let task: WorkTask
    let request: MarkdownOpenPrompt.Request
    @Environment(\.modelContext) private var context
    @State private var model: MarkdownOpenPaletteModel
    @State private var monitor = MarkdownOpenPaletteMonitor()
    // Safe here, unlike the composer: the palette holds no selectable text,
    // and nothing ever writes `false`; dismissing removes the field instead.
    @FocusState private var fieldFocused: Bool

    init(task: WorkTask, request: MarkdownOpenPrompt.Request) {
        self.task = task
        self.request = request
        _model = State(initialValue: MarkdownOpenPaletteModel(directory: request.directory))
    }

    private static let width: CGFloat = 600
    private static let listInset = Spacing.xs
    fileprivate static let rowCornerRadius = ComposerPanelMetrics.concentricRadius(outer: CornerRadius.panel, inset: listInset)

    var body: some View {
        VStack(spacing: 0) {
            field
            if showsList {
                Divider()
                list
            }
            if let error = model.errorMessage {
                Divider()
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Spacing.base)
                    .padding(.vertical, Spacing.xs)
                    .plumeID(AccessibilityID.markdownOpenError, value: error)
            }
        }
        .frame(maxWidth: Self.width)
        .glassEffect(.regular, in: .rect(cornerRadius: CornerRadius.panel))
        .shadow(color: .black.opacity(0.18), radius: 24, y: 10)
        .background(MarkdownOpenPaletteMonitor.Anchor(monitor: monitor))
        .plumeID(AccessibilityID.markdownOpenPalette, label: model.scope?.root, value: model.isSearching ? "searching" : "ready")
        .onAppear {
            monitor.onKey = handleKey
            monitor.onClickOutside = { MarkdownOpenPrompt.shared.dismiss(request.id) }
            model.start()
            fieldFocused = true
        }
        .task {
            // The menu that opened the palette may still hold focus on the
            // first pass.
            await Task.yield()
            fieldFocused = true
        }
    }

    private var showsList: Bool {
        !model.rows.isEmpty || model.isSearching || model.hasLoaded
    }

    private var scopeLine: String? {
        model.scope.map { "In \(($0.root as NSString).abbreviatingWithTildeInPath)" }
    }

    private var field: some View {
        HStack(spacing: Spacing.xs) {
            Image(systemName: "magnifyingglass")
                .font(.title2)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: Spacing.xxxs) {
                TextField("Search markdown, images and videos", text: $model.query)
                    .textFieldStyle(.plain)
                    .font(.title2)
                    .focused($fieldFocused)
                    .plumeID(AccessibilityID.markdownOpenField, value: model.query, setValue: { model.query = $0 })
                if let scopeLine {
                    Text(scopeLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                        .help("Start with ../ to search the parent folder")
                }
            }
            Button(action: chooseInFinder) {
                Image(systemName: "folder")
                    .font(.title3)
                    .frame(width: 28, height: 28)
                    .contentShape(.rect)
            }
            .buttonStyle(.borderless)
            .help("Choose a File in Finder…")
            .accessibilityLabel("Choose a File in Finder…")
            .plumeID(AccessibilityID.markdownOpenFolder, invoke: chooseInFinder)
        }
        .padding(.horizontal, Spacing.base)
        .padding(.vertical, Spacing.s)
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: Spacing.xxxs) {
                    if model.rows.isEmpty {
                        Text(model.isSearching ? "Searching…" : emptyMessage)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, Spacing.s)
                            .padding(.vertical, Spacing.xs)
                    }
                    ForEach(Array(model.rows.enumerated()), id: \.element.id) { index, row in
                        if !row.isFile, index > 0 {
                            Divider().padding(.vertical, Spacing.xxs)
                        }
                        MarkdownOpenRowView(
                            row: row,
                            query: model.scope?.text ?? model.query,
                            isSelected: index == model.selectedIndex,
                            activate: { activate(row) },
                            hover: { model.select(row) }
                        )
                        .id(row.id)
                    }
                }
                .padding(Self.listInset)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 340)
            .fixedSize(horizontal: false, vertical: true)
            .onChange(of: model.selectedIndex) { _, index in
                guard model.rows.indices.contains(index) else { return }
                proxy.scrollTo(model.rows[index].id)
            }
        }
    }

    private var emptyMessage: String {
        guard let scope = model.scope else { return "This tab has no folder. Choose a file in Finder." }
        // Any other name offers to create it.
        if !scope.text.trimmingCharacters(in: .whitespaces).isEmpty { return "No image or video matches." }
        if FileMentionIndex.standardizedPath(scope.root) == FileMentionIndex.standardizedPath(NSHomeDirectory()) {
            return "The home folder itself isn't searched. Type a name to create a file here."
        }
        return "No markdown, images or videos here yet."
    }

    private func handleKey(_ key: MarkdownOpenPaletteMonitor.Key) -> Bool {
        switch key {
        case .up: model.moveSelection(by: -1)
        case .down: model.moveSelection(by: 1)
        case .escape: dismiss(restoringFocus: true)
        case .return: Task { await model.settle(); if let row = model.selectedRow { activate(row) } }
        case .commandReturn:
            Task {
                await model.settle()
                guard case .file = model.selectedRow, let row = model.selectedRow,
                      let path = try? await model.path(for: row) else { return }
                FileTabActions.revealInFinder(path: path)
            }
        }
        return true
    }

    private func activate(_ row: MarkdownOpenRow) {
        Task {
            do {
                guard let path = try await model.path(for: row) else { return }
                guard MarkdownOpenPrompt.shared.request?.id == request.id, task.modelContext != nil else { return }
                TaskStore.openFileTab(path: path, in: task, pane: request.pane, context: context)
                dismiss(restoringFocus: false)
            } catch {
                model.errorMessage = error.localizedDescription
            }
        }
    }

    private func chooseInFinder() {
        let pane = request.pane
        let directory = model.scope?.root ?? request.directory
        dismiss(restoringFocus: false)
        // After the dismissal commits, so the palette leaves while the
        // panel opens rather than waiting behind it.
        DispatchQueue.main.async { [task, context] in
            FileTabActions.chooseAndOpen(in: task, pane: pane, directory: directory, context: context)
        }
    }

    private func dismiss(restoringFocus: Bool) {
        if restoringFocus { monitor.restorePreviousFocus() }
        MarkdownOpenPrompt.shared.dismiss(request.id)
    }
}

private struct MarkdownOpenRowView: View {
    let row: MarkdownOpenRow
    let query: String
    let isSelected: Bool
    let activate: () -> Void
    let hover: () -> Void

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Spacing.xs)
            .background(
                RoundedRectangle(cornerRadius: MarkdownOpenPalette.rowCornerRadius)
                    .fill(isSelected ? AnyShapeStyle(.tint.opacity(0.2)) : AnyShapeStyle(.clear))
            )
            .contentShape(.rect)
            .onTapGesture(perform: activate)
            .plumeHover { if $0 { hover() } }
            .modifier(RowID(row: row, isSelected: isSelected, activate: activate))
    }

    @ViewBuilder private var content: some View {
        switch row {
        case .file(let path):
            HStack(spacing: Spacing.xs) {
                Image(systemName: FileTabContent.shown(for: path).symbol)
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: Spacing.xxxs) {
                    Text(highlightedName((path as NSString).lastPathComponent))
                        .lineLimit(1)
                    let folder = (path as NSString).deletingLastPathComponent
                    if !folder.isEmpty {
                        Text(folder)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
            }
        case .create(let path):
            HStack(spacing: Spacing.xs) {
                Image(systemName: "plus")
                    .foregroundStyle(.tint)
                    .frame(width: 18)
                Text("Create “\(path)”")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        case .cannotCreate(let problem):
            HStack(spacing: Spacing.xs) {
                Image(systemName: "nosign")
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: Spacing.xxxs) {
                    Text("Can't create this file")
                        .foregroundStyle(.secondary)
                    Text(problem.message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func highlightedName(_ name: String) -> AttributedString {
        let offsets = Set(MarkdownOpenSearch.highlightedOffsets(in: name, for: query))
        var text = AttributedString()
        for (offset, character) in name.enumerated() {
            var piece = AttributedString(String(character))
            if offsets.contains(offset) { piece.inlinePresentationIntent = .stronglyEmphasized }
            text.append(piece)
        }
        return text
    }

    private struct RowID: ViewModifier {
        let row: MarkdownOpenRow
        let isSelected: Bool
        let activate: () -> Void

        func body(content: Content) -> some View {
            switch row {
            case .file(let path):
                content.plumeID(
                    AccessibilityID.markdownOpenRow, label: path, value: isSelected ? "selected" : nil, invoke: activate)
            case .create(let path):
                content.plumeID(
                    AccessibilityID.markdownOpenCreate, label: path, value: isSelected ? "selected" : nil, invoke: activate)
            case .cannotCreate(let problem):
                content.plumeID(AccessibilityID.markdownOpenCreate, value: "refused: \(problem.message)")
            }
        }
    }
}

/// The palette's keys and outside clicks. A local monitor rather than the
/// field's own key handling, so the arrows, Return and Esc work wherever
/// focus is in the window, and the control server's `key` reaches them.
@MainActor
final class MarkdownOpenPaletteMonitor {
    enum Key { case up, down, `return`, commandReturn, escape }

    var onKey: ((Key) -> Bool)?
    var onClickOutside: (() -> Void)?
    fileprivate weak var view: NSView?
    private weak var previousResponder: NSResponder?
    private var monitor: Any?

    fileprivate func attach(_ view: NSView, to window: NSWindow?) {
        guard let window else {
            stop()
            return
        }
        self.view = view
        guard monitor == nil else { return }
        previousResponder = window.firstResponder
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self else { return event }
            return self.handle(event) ? nil : event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    func restorePreviousFocus() {
        guard let window = view?.window, let previousResponder,
              (previousResponder as? NSView)?.window === window else { return }
        window.makeFirstResponder(previousResponder)
    }

    private func handle(_ event: NSEvent) -> Bool {
        guard let view, let window = view.window, event.window === window else { return false }
        if event.type != .keyDown {
            if !view.bounds.contains(view.convert(event.locationInWindow, from: nil)) { onClickOutside?() }
            return false
        }
        // An input method's composition owns these keys: Return commits it
        // and Esc cancels it.
        if let editor = window.firstResponder as? NSTextView, editor.hasMarkedText() { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.function, .numericPad])
        let key: Key
        switch (event.keyCode, flags) {
        case (126, []): key = .up
        case (125, []): key = .down
        case (36, []), (76, []): key = .return
        case (36, [.command]), (76, [.command]): key = .commandReturn
        case (53, []): key = .escape
        default: return false
        }
        return onKey?(key) ?? false
    }

    struct Anchor: NSViewRepresentable {
        let monitor: MarkdownOpenPaletteMonitor

        func makeNSView(context: Context) -> AnchorView {
            let view = AnchorView()
            view.monitor = monitor
            return view
        }

        func updateNSView(_ view: AnchorView, context: Context) {
            view.monitor = monitor
        }

        static func dismantleNSView(_ view: AnchorView, coordinator: ()) {
            view.monitor?.stop()
        }
    }

    final class AnchorView: NSView {
        var monitor: MarkdownOpenPaletteMonitor?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            monitor?.attach(self, to: window)
        }
    }
}
