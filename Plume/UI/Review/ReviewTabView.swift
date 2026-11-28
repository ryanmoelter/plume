import SwiftData
import SwiftUI

/// A review tab: the task folder's own changes, or one pull request.
struct ReviewTabView: View {
    let task: WorkTask
    let tab: TaskTab
    let isFocused: Bool

    var body: some View {
        switch tab.reviewTarget {
        case .local:
            LocalReviewTabView(task: task, isFocused: isFocused)
        case .pullRequest(let reference):
            PullRequestTabView(
                tab: tab, reference: reference, directory: task.workingDirectoryPath,
                candidates: cloneCandidates, isFocused: isFocused
            )
            .id(reference)
        }
    }
}

extension ReviewTabView {
    /// Where a pull request's clone may be: this tab's folder, the task's
    /// other tabs', then every configured project.
    var cloneCandidates: [String] {
        let directories = TabDirectoryStore.shared
        let tabs = [tab] + task.orderedTabs.filter { $0.id != tab.id }
        let folders = tabs.compactMap { directories.directory(for: $0) } + [task.workingDirectoryPath].compactMap { $0 }
        let projects = AppSettings.shared.projectsConfiguration.repositories.keys.sorted()
        var seen = Set<String>()
        return (folders + projects).filter { seen.insert($0).inserted }
    }
}

/// Shown for a review tab while the Review lab is off.
struct ReviewLabOffPlaceholder: View {
    var body: some View {
        ContentUnavailableView(
            "Review Is Off",
            systemImage: "flask",
            description: Text("Turn it on in Settings ▸ Labs.")
        )
        .plumeID(AccessibilityID.reviewLabOffPlaceholder)
    }
}

/// The task folder's changes against its merge base with the default
/// branch, as a file list beside every file's diff.
private struct LocalReviewTabView: View {
    let task: WorkTask
    let isFocused: Bool

    var body: some View {
        Group {
            if let directory = task.workingDirectoryPath {
                ReviewTabContent(task: task, model: ReviewStore.shared.model(for: directory), isFocused: isFocused)
                    .id(directory)
            } else {
                ContentUnavailableView("No Folder", systemImage: "folder", description: Text("This task has no folder to review."))
            }
        }
        .plumeTheme(bodySize: CGFloat(AppSettings.defaultChatFontSize), setsAmbientFont: false)
        .plumeID(AccessibilityID.reviewTab)
    }
}

private struct ReviewTabContent: View, ThemedView {
    @Environment(\.theme) var theme
    let task: WorkTask
    let model: ReviewModel
    let isFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ReviewFilesBody(model: model)
        }
        .reviewFileNavigation(model: model, isFocused: isFocused)
        .onAppear { model.retain() }
        .onDisappear { model.release() }
    }

    private var header: some View {
        HStack(spacing: 8) {
            ReviewFileListToggle()
            ReviewBasePicker(model: model)
            Text(summary)
                .font(typography.caption.font)
                .emphasis(.secondary)
                .lineLimit(1)
            Spacer()
            ReviewLayoutSwitch()
            ReviewCommentBar(task: task, model: model)
            if let duration = model.lastListDuration {
                Text("list \(Self.milliseconds(duration))")
                    .font(typography.caption.mono)
                    .emphasis(.subtle)
            }
            if let duration = model.lastContentDuration {
                Text("file \(Self.milliseconds(duration))")
                    .font(typography.caption.mono)
                    .emphasis(.subtle)
            }
            Button {
                model.refresh()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help("Refresh")
            .plumeID(AccessibilityID.reviewRefreshButton, invoke: { model.refresh() })
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private var summary: String {
        switch model.phase {
        case .idle, .loading:
            return "Loading changes…"
        case .failed(let message):
            return "Couldn't list changes: \(message)"
        case .loaded:
            let added = model.files.reduce(0) { $0 + $1.addedLines }
            let removed = model.files.reduce(0) { $0 + $1.removedLines }
            let base = model.range.map { String($0.baseCommit.prefix(8)) } ?? "?"
            return "\(model.files.count) files  +\(added) −\(removed)  at \(base)"
        }
    }

    static func milliseconds(_ duration: Duration) -> String {
        let (seconds, attoseconds) = duration.components
        return "\(Int(Double(seconds) * 1000 + Double(attoseconds) / 1e15))ms"
    }
}

/// The file list beside every file's diff, as a review tab lays them out.
struct ReviewFilesBody: View {
    let model: ReviewModel
    private var settings: AppSettings { .shared }

    static let fileListWidth: CGFloat = 220

    var body: some View {
        HStack(spacing: 0) {
            if settings.reviewShowsFileList {
                ReviewFileList(model: model)
                    .frame(width: Self.fileListWidth)
                Divider()
            }
            ReviewDiffPane(model: model)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// Shows or hides the file list in every review, through
/// `AppSettings.reviewShowsFileList`.
struct ReviewFileListToggle: View {
    @Bindable private var settings = AppSettings.shared

    var body: some View {
        Button {
            settings.reviewShowsFileList.toggle()
        } label: {
            Image(systemName: "sidebar.left")
        }
        .buttonStyle(.borderless)
        .help(settings.reviewShowsFileList ? "Hide File List" : "Show File List")
        .plumeID(
            AccessibilityID.reviewFileListToggle,
            value: settings.reviewShowsFileList ? "shown" : "hidden",
            invoke: { settings.reviewShowsFileList.toggle() }
        )
    }
}

extension View {
    /// Arrow keys and j/k move between files while the review has focus,
    /// which it takes whenever its tab becomes the focused one.
    func reviewFileNavigation(model: ReviewModel, isFocused: Bool) -> some View {
        modifier(ReviewFileNavigation(model: model, isFocused: isFocused))
    }
}

private struct ReviewFileNavigation: ViewModifier {
    let model: ReviewModel
    let isFocused: Bool

    @FocusState private var hasKeyFocus: Bool

    func body(content: Content) -> some View {
        content
            .focusable()
            .focusEffectDisabled()
            .focused($hasKeyFocus)
            .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                model.selectFile(offset: press.key == .upArrow ? -1 : 1)
                return .handled
            }
            .onKeyPress(characters: CharacterSet(charactersIn: "jk")) { press in
                model.selectFile(offset: press.characters == "k" ? -1 : 1)
                return .handled
            }
            .onAppear {
                if isFocused { hasKeyFocus = true }
            }
            .onChange(of: isFocused) { _, focused in
                if focused { hasKeyFocus = true }
            }
    }
}

private struct ReviewFileList: View, ThemedView {
    @Environment(\.theme) var theme
    let model: ReviewModel

    private static let selectedText = Color(nsColor: .alternateSelectedControlTextColor)

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(model.files) { file in
                        row(file)
                    }
                }
                .padding(.vertical, 4)
            }
            .onChange(of: model.selectedPath) { _, path in
                guard let path else { return }
                proxy.scrollTo(path)
            }
        }
        .overlay {
            if model.phase == .loaded, model.files.isEmpty {
                Text("No changes")
                    .emphasis(.secondary)
            }
        }
        .plumeID(AccessibilityID.reviewFileList, value: model.selectedPath)
    }

    private func row(_ file: DiffFileSummary) -> some View {
        let isSelected = file.path == model.selectedPath
        let name = (file.path as NSString).lastPathComponent
        let folder = (file.path as NSString).deletingLastPathComponent
        return Button {
            model.reveal(file.path)
        } label: {
            HStack(spacing: 6) {
                ReviewChangeBadge(kind: file.kind)
                VStack(alignment: .leading, spacing: 1) {
                    Text(name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(isSelected ? Self.selectedText : Color.primary)
                    if !folder.isEmpty || file.oldPath != nil {
                        Text(file.oldPath.map { "from \($0)" } ?? folder)
                            .font(typography.caption.font)
                            .foregroundStyle(isSelected ? AnyShapeStyle(Self.selectedText.opacity(0.75)) : AnyShapeStyle(.tertiary))
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
                Spacer(minLength: 4)
                ReviewChangeMagnitudeView(file: file)
                ReviewLineCounts(file: file)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .contentShape(.rect)
            .background(isSelected ? Color(nsColor: .selectedContentBackgroundColor) : .clear, in: .rect(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 4)
        .id(file.path)
        .plumeID(
            AccessibilityID.reviewFileRow,
            label: file.path,
            value: isSelected ? "selected" : nil,
            invoke: { model.reveal(file.path) }
        )
    }
}

/// Picks what the folder's review compares against. The tab and the pane
/// share one model, so they share the pick.
struct ReviewBasePicker: View, ThemedView {
    @Environment(\.theme) var theme
    let model: ReviewModel

    var body: some View {
        let options = model.baseOptions
        let current = model.base
        Menu {
            ForEach(options?.available ?? [], id: \.self) { base in
                Toggle(
                    options?.menuTitle(for: base) ?? base.rawValue,
                    isOn: Binding(get: { base == current }, set: { if $0 { model.selectBase(base) } })
                )
            }
        } label: {
            Text("vs \(options?.title(for: current) ?? "…")")
                .font(typography.caption.font)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(options == nil)
        .help("Compare against")
        .plumeID(AccessibilityID.reviewBasePicker, value: current.rawValue)
    }
}

struct ReviewChangeBadge: View, ThemedView {
    @Environment(\.theme) var theme
    let kind: DiffChangeKind

    var body: some View {
        Text(kind.badge)
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .foregroundStyle(Self.color(for: kind, in: colors))
            .frame(width: 14, height: 14)
            .background(Self.color(for: kind, in: colors).opacity(0.15), in: .rect(cornerRadius: 3))
    }

    static func color(for kind: DiffChangeKind, in colors: Palette) -> Color {
        switch kind {
        case .added: colors.success
        case .modified: colors.warning
        case .deleted: colors.danger
        case .renamed: colors.attention
        }
    }
}

struct ReviewLineCounts: View, ThemedView {
    @Environment(\.theme) var theme
    let file: DiffFileSummary

    var body: some View {
        if file.isBinary || file.isUncounted {
            Text(file.isBinary ? "bin" : "large")
                .font(typography.caption.mono)
                .emphasis(.subtle)
        } else {
            HStack(spacing: 4) {
                Text("+\(file.addedLines)").foregroundStyle(colors.success)
                Text("−\(file.removedLines)").foregroundStyle(colors.danger)
            }
            .font(typography.caption.mono)
        }
    }
}

/// Every file's diff, or why there is none yet.
private struct ReviewDiffPane: View, ThemedView {
    @Environment(\.theme) var theme
    let model: ReviewModel

    var body: some View {
        ReviewDocumentView(model: model)
            .overlay {
                switch model.phase {
                case .idle, .loading where model.files.isEmpty:
                    ProgressView().controlSize(.small)
                case .loaded where model.files.isEmpty:
                    Text("No changes").emphasis(.secondary)
                default:
                    EmptyView()
                }
            }
            .plumeID(AccessibilityID.reviewDiffBody, label: model.selectedPath)
    }
}
