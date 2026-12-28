import AppKit
import SwiftData
import SwiftUI

/// Per-repository settings for `plume wt`, over a defaults row. Projects come
/// from the tasks' repositories plus any added by hand. An unset field shows
/// what it falls back to.
struct ProjectsSettingsPane: View {
    enum Scope: Hashable {
        case defaults
        case project(String)

        var root: String? {
            if case .project(let root) = self { return root }
            return nil
        }
    }

    @State private var settings = AppSettings.shared
    @Query private var tasks: [WorkTask]
    @State private var discoveredRoots: [String] = []
    @State private var scope: Scope = .defaults
    @State private var fallbacks = ProjectFallbacks.unloaded
    @State private var addError: String?

    private var configuration: ProjectsConfiguration { settings.projectsConfiguration }

    private var projectRoots: [String] {
        Set(discoveredRoots).union(configuration.repositories.keys).sorted {
            let left = ($0 as NSString).lastPathComponent.lowercased()
            let right = ($1 as NSString).lastPathComponent.lowercased()
            return (left, $0) < (right, $1)
        }
    }

    private var repoPaths: [String] {
        Array(Set(tasks.flatMap(\.tabRepositories))).sorted()
    }

    private var current: ProjectSettings {
        guard let root = scope.root else { return configuration.defaults }
        return configuration.repositories[root] ?? ProjectSettings()
    }

    /// What a nil field means in this scope: the defaults row for a project,
    /// then git.
    private var inherited: ProjectSettings {
        let derived = ProjectSettings(
            baseBranch: fallbacks.baseBranch,
            branchPrefix: fallbacks.branchPrefix,
            forge: fallbacks.forge,
            protectedWorktrees: [],
            ignoredPendingChecks: []
        )
        return scope.root == nil ? derived : configuration.defaults.overriding(derived)
    }

    private var ownerPrefix: Binding<OwnerPrefixMode> {
        Binding(
            get: { configuration.reviewQueueOwnerPrefix ?? .auto },
            set: { settings.projectsConfiguration.reviewQueueOwnerPrefix = $0 == .auto ? nil : $0 }
        )
    }

    private func update(_ change: (inout ProjectSettings) -> Void) {
        var configuration = settings.projectsConfiguration
        if let root = scope.root {
            var project = configuration.repositories[root] ?? ProjectSettings()
            change(&project)
            configuration.repositories[root] = project
        } else {
            change(&configuration.defaults)
        }
        settings.projectsConfiguration = configuration
    }

    var body: some View {
        Form {
            Section {
                projectList
            } header: {
                Text("Projects")
            }

            Section {
                ProjectSettingsFields(settings: current, inherited: inherited, isDefaults: scope == .defaults, update: update)
            } header: {
                Text(scope.root.map { ($0 as NSString).lastPathComponent } ?? "Defaults")
            }

            // The review queue is part of the Review lab.
            if settings.labsReviewEnabled {
                Section {
                    Picker("Owner in repository names", selection: ownerPrefix) {
                        Text("Auto").tag(OwnerPrefixMode.auto)
                        Text("Always").tag(OwnerPrefixMode.always)
                        Text("Never").tag(OwnerPrefixMode.never)
                    }
                    .plumeID(
                        AccessibilityID.settingsReviewQueueOwnerPrefixPicker,
                        value: ownerPrefix.wrappedValue.rawValue,
                        setValue: { value in
                            if let mode = OwnerPrefixMode(rawValue: value) { ownerPrefix.wrappedValue = mode }
                        }
                    )
                } header: {
                    Text("Review queue")
                } footer: {
                    Text("Auto shows the owner, as in owner/repo, only when two repositories share a name.")
                }
            }
        }
        .formStyle(.grouped)
        .task(id: repoPaths) {
            let paths = repoPaths
            let roots = await Task.detached { Set(paths.compactMap(ProjectRoot.containing)) }.value
            // The detached work outlives cancellation, so a superseded scan
            // would otherwise overwrite a newer one.
            guard !Task.isCancelled, paths == repoPaths else { return }
            discoveredRoots = Array(roots)
        }
        .task(id: scope) {
            let root = scope.root
            let loaded = await Task.detached { ProjectFallbacks.load(root: root) }.value
            guard !Task.isCancelled, root == scope.root else { return }
            fallbacks = loaded
        }
    }

    private var projectList: some View {
        VStack(alignment: .leading, spacing: Spacing.xxxs) {
            projectRow(.defaults, title: "Defaults", subtitle: "Every project unless it sets its own")
            ForEach(projectRoots, id: \.self) { root in
                projectRow(
                    .project(root),
                    title: (root as NSString).lastPathComponent,
                    subtitle: (root as NSString).abbreviatingWithTildeInPath
                )
            }
            Button(action: addProject) {
                HStack(spacing: Spacing.xs) {
                    Image(systemName: "plus").frame(width: Self.leadingIconWidth)
                    Text("Add Project…")
                }
                .padding(.horizontal, Self.rowPadding)
                .padding(.vertical, Spacing.rowEdge)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(Self.accent)
            .plumeID(AccessibilityID.settingsProjectAddButton, invoke: addProject)
            if let addError {
                Text(addError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal, Self.rowPadding)
            }
        }
    }

    private static var accent: Color { Color(nsColor: ThemeChrome.accentNSColor()) }

    /// Keeps the project names and the "Add Project…" text in one column.
    private static let leadingIconWidth: CGFloat = 18
    private static let rowPadding: CGFloat = Spacing.xs

    private func projectRow(_ rowScope: Scope, title: String, subtitle: String) -> some View {
        let isSelected = scope == rowScope
        return HStack(spacing: Spacing.xs) {
            removeButton(for: rowScope)
            VStack(alignment: .leading, spacing: Spacing.xxxs) {
                Text(title)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Self.rowPadding)
        .padding(.vertical, Spacing.rowEdge)
        .background(
            RoundedRectangle(cornerRadius: CornerRadius.medium)
                .fill(isSelected ? Self.accent.opacity(0.15) : .clear)
        )
        .contentShape(Rectangle())
        .onTapGesture { scope = rowScope }
        .plumeID(
            AccessibilityID.settingsProjectRow,
            label: rowScope.root ?? "defaults",
            value: isSelected ? "selected" : nil,
            invoke: { scope = rowScope }
        )
    }

    /// Only a row with stored settings has anything to delete. A project
    /// found through a task keeps its row once its settings are gone.
    @ViewBuilder
    private func removeButton(for rowScope: Scope) -> some View {
        if let root = rowScope.root, configuration.repositories[root] != nil {
            let help = discoveredRoots.contains(root) ? "Clear this project's settings" : "Remove this project"
            Button {
                remove(root)
            } label: {
                Image(systemName: "minus.circle")
                    .foregroundStyle(.red)
                    .frame(width: Self.leadingIconWidth)
            }
            .buttonStyle(.borderless)
            .help(help)
            .plumeID(AccessibilityID.settingsProjectRemoveButton, label: root, invoke: { remove(root) })
        } else {
            Color.clear.frame(width: Self.leadingIconWidth, height: 1)
        }
    }

    private func remove(_ root: String) {
        settings.projectsConfiguration.repositories[root] = nil
        if !discoveredRoots.contains(root), scope == .project(root) { scope = .defaults }
    }

    private func addProject() {
        addError = nil
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Add"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let path = url.path
        Task {
            guard let root = await Task.detached(operation: { ProjectRoot.containing(path) }).value else {
                addError = "\((path as NSString).lastPathComponent) is not a git repository"
                return
            }
            if settings.projectsConfiguration.repositories[root] == nil {
                settings.projectsConfiguration.repositories[root] = ProjectSettings()
            }
            scope = .project(root)
        }
    }
}

/// One scope's fields. A nil field shows `inherited` as its placeholder.
private struct ProjectSettingsFields: View {
    let settings: ProjectSettings
    let inherited: ProjectSettings
    /// The defaults row has no repository to read an origin from.
    let isDefaults: Bool
    let update: ((inout ProjectSettings) -> Void) -> Void

    var body: some View {
        TextField("Base branch", text: text(\.baseBranch), prompt: Text(isDefaults ? "origin's default branch, else main" : inherited.baseBranch ?? "main"))
            .plumeID(AccessibilityID.settingsProjectField, label: "baseBranch", value: settings.baseBranch ?? "", setValue: { value in
                update { $0.baseBranch = value.isEmpty ? nil : value }
            })

        LabeledContent("Branch prefix") {
            HStack {
                TextField("Branch prefix", text: text(\.branchPrefix), prompt: Text(prefixPlaceholder))
                    .labelsHidden()
                    .onSubmit(normalizePrefix)
                    .plumeID(AccessibilityID.settingsProjectField, label: "branchPrefix", value: settings.branchPrefix ?? "", setValue: { value in
                        update { $0.branchPrefix = value.isEmpty ? nil : value }
                        normalizePrefix()
                    })
                    .disabled(settings.branchPrefix == "")
                Toggle("No prefix", isOn: noPrefix)
                    .plumeID(AccessibilityID.settingsProjectNoPrefixToggle, value: settings.branchPrefix == "" ? "on" : "off", invoke: {
                        noPrefix.wrappedValue.toggle()
                    })
            }
        }

        Picker("Forge", selection: Binding(get: { settings.forge }, set: { value in update { $0.forge = value } })) {
            Text(isDefaults ? "Automatic (from the origin URL)" : "Automatic (\(Self.name(inherited.forge ?? .none)))").tag(ForgeKind?.none)
            ForEach([ForgeKind.github, .gitlab, .none], id: \.self) { kind in
                Text(Self.name(kind)).tag(ForgeKind?.some(kind))
            }
        }
        .plumeID(AccessibilityID.settingsProjectForgePicker, value: settings.forge?.rawValue ?? "auto")

        Picker("Open GitHub pull requests in", selection: Binding(get: { settings.pullRequestDestination }, set: { value in update { $0.pullRequestDestination = value } })) {
            let labEnabled = AppSettings.shared.labsReviewEnabled
            let automatic = PullRequestRouting.effectiveDestination(isDefaults ? nil : inherited.pullRequestDestination, labEnabled: labEnabled)
            Text("Automatic (\(automatic.displayName))")
                .tag(PullRequestDestination?.none)
            ForEach(PullRequestDestination.allCases.filter { $0 != .plume || labEnabled || settings.pullRequestDestination == .plume }) { Text($0.displayName).tag(PullRequestDestination?.some($0)) }
        }
        .plumeID(
            AccessibilityID.pullRequestDestinationPicker,
            value: settings.pullRequestDestination?.rawValue ?? "auto",
            setValue: { value in update { $0.pullRequestDestination = PullRequestDestination(rawValue: value) } }
        )

        if AppSettings.shared.labsIssuesEnabled {
            Picker("Open Linear issues in", selection: Binding(get: { settings.linearIssueDestination }, set: { value in update { $0.linearIssueDestination = value } })) {
                let automatic = LinearIssueRouting.effectiveDestination(isDefaults ? nil : inherited.linearIssueDestination, labEnabled: true)
                Text("Automatic (\(automatic.displayName))")
                    .tag(LinearIssueDestination?.none)
                ForEach(LinearIssueDestination.allCases) { Text($0.displayName).tag(LinearIssueDestination?.some($0)) }
            }
            .plumeID(
                AccessibilityID.linearIssueDestinationPicker,
                value: settings.linearIssueDestination?.rawValue ?? "auto",
                setValue: { value in update { $0.linearIssueDestination = LinearIssueDestination(rawValue: value) } }
            )
        }

        LinearWorkspacesField(settings: settings, inherited: inherited, isDefaults: isDefaults, update: update)

        NameListEditor(
            title: "Protected worktrees",
            caption: "Worktree folders that wt refuses to delete, rename or foreground.",
            prompt: "Name of worktree folder",
            display: NameListDisplay(own: settings.protectedWorktrees, inherited: inherited.protectedWorktrees ?? [], isDefaults: isDefaults),
            set: { names in update { $0.protectedWorktrees = names } }
        )
        NameListEditor(
            title: "Ignored pending checks",
            caption: "Checks whose pending state doesn't count, e.g. ones waiting for approval to run. A pass or fail still counts.",
            prompt: "Name of check",
            display: NameListDisplay(own: settings.ignoredPendingChecks, inherited: inherited.ignoredPendingChecks ?? [], isDefaults: isDefaults),
            set: { names in update { $0.ignoredPendingChecks = names } }
        )
    }

    private var prefixPlaceholder: String {
        switch inherited.branchPrefix {
        case nil: "None (no user.email)"
        case "": "No prefix"
        case let prefix?: WTSettings.normalizedBranchPrefix(prefix)
        }
    }

    /// Applied on submit rather than per keystroke, which would add the `/`
    /// mid-word. Resolution normalizes too, so a field left unsubmitted
    /// still resolves the same.
    private func normalizePrefix() {
        update { settings in
            guard let prefix = settings.branchPrefix, !prefix.isEmpty else { return }
            let normalized = WTSettings.normalizedBranchPrefix(prefix)
            settings.branchPrefix = normalized.isEmpty ? nil : normalized
        }
    }

    private var noPrefix: Binding<Bool> {
        Binding(
            get: { settings.branchPrefix == "" },
            set: { isOn in update { $0.branchPrefix = isOn ? "" : nil } }
        )
    }

    /// An empty field stores nil, so the fallback applies.
    private func text(_ keyPath: WritableKeyPath<ProjectSettings, String?>) -> Binding<String> {
        Binding(
            get: { settings[keyPath: keyPath] ?? "" },
            set: { value in update { $0[keyPath: keyPath] = value.isEmpty ? nil : value } }
        )
    }

    private static func name(_ kind: ForgeKind) -> String {
        switch kind {
        case .github: "GitHub"
        case .gitlab: "GitLab"
        case .none: "None"
        }
    }
}

/// Which connected Linear workspaces a project's tasks see, all by default.
private struct LinearWorkspacesField: View {
    let settings: ProjectSettings
    let inherited: ProjectSettings
    let isDefaults: Bool
    let update: ((inout ProjectSettings) -> Void) -> Void

    private var accounts: [LinearAccount] { LinearStore.shared.accounts.accounts }

    var body: some View {
        if accounts.count > 1 {
            LabeledContent("Linear workspaces") {
                VStack(alignment: .leading) {
                    ForEach(accounts) { account in
                        Toggle(account.orgName, isOn: binding(for: account.orgID))
                    }
                    Text(caption)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var caption: String {
        let inheriting = settings.linearOrgIDs == nil && !isDefaults && inherited.linearOrgIDs != nil
        return inheriting
            ? "Shared with the defaults row until changed."
            : "Tasks here see only the workspaces switched on."
    }

    private func binding(for orgID: String) -> Binding<Bool> {
        let effective = settings.linearOrgIDs ?? inherited.linearOrgIDs
        return Binding(
            get: { effective?.contains(orgID) ?? true },
            set: { isOn in
                let selection = LinearAccountScope.toggling(
                    orgID, on: isOn, selection: effective, connected: accounts.map(\.orgID)
                )
                update { $0.linearOrgIDs = selection }
            }
        )
    }
}

/// What a list setting shows. A project's nil list inherits the defaults
/// row's; once edited, its own list replaces the inherited one, even when
/// emptied, until "Use Default" clears it. The defaults row has nothing to
/// inherit, so it never offers "Use Default".
struct NameListDisplay: Equatable {
    let names: [String]
    let isInherited: Bool
    let offersUseDefault: Bool

    init(own: [String]?, inherited: [String], isDefaults: Bool) {
        if isDefaults {
            names = own ?? []
            isInherited = false
            offersUseDefault = false
        } else if let own {
            names = own
            isInherited = false
            offersUseDefault = true
        } else {
            names = inherited
            isInherited = true
            offersUseDefault = false
        }
    }

    /// The list after adding comma-separated `input`, skipping blanks and
    /// names already there. Edits start from whatever is shown, inherited
    /// or not.
    func adding(_ input: String) -> [String] {
        var updated = names
        for name in input.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !name.isEmpty {
            if !updated.contains(name) { updated.append(name) }
        }
        return updated
    }

    func removing(_ name: String) -> [String] {
        names.filter { $0 != name }
    }
}

private struct NameListEditor: View {
    let title: String
    let caption: String
    let prompt: String
    let display: NameListDisplay
    let set: ([String]?) -> Void
    @State private var draft = ""

    var body: some View {
        LabeledContent {
            VStack(alignment: .trailing, spacing: Spacing.xs) {
                ForEach(display.names, id: \.self) { name in
                    HStack {
                        Text(name)
                            .foregroundStyle(display.isInherited ? .secondary : .primary)
                        Button {
                            set(display.removing(name))
                        } label: {
                            Image(systemName: "minus.circle")
                                .foregroundStyle(.red)
                        }
                        .buttonStyle(.borderless)
                        .help(display.isInherited ? "Stop inheriting, and remove \(name) from this project" : "Remove \(name)")
                        .plumeID(AccessibilityID.settingsProjectListRemoveButton, label: "\(title): \(name)", invoke: {
                            set(display.removing(name))
                        })
                    }
                }
                if display.names.isEmpty {
                    Text("None").foregroundStyle(.secondary)
                }
                if display.isInherited {
                    Text("Inherited from Defaults")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if display.offersUseDefault {
                    Button("Use Default") { set(nil) }
                        .buttonStyle(.bordered)
                        .tint(.yellow)
                        .help("Inherit this list from Defaults")
                        .plumeID(AccessibilityID.settingsProjectListUseDefaultButton, label: title, invoke: { set(nil) })
                }
                HStack {
                    TextField(title, text: $draft, prompt: Text(prompt))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(minWidth: 160)
                        .onSubmit(add)
                        .plumeID(AccessibilityID.settingsProjectField, label: title, value: draft, setValue: { draft = $0 })
                    Button("Add", action: add)
                        .plumeID(AccessibilityID.settingsProjectListAddButton, label: title, invoke: add)
                        .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        } label: {
            Text(title)
            Text(caption)
        }
    }

    private func add() {
        guard !draft.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let updated = display.adding(draft)
        draft = ""
        set(updated)
    }
}
