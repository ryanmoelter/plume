import AppKit
import SwiftUI

/// Names a branch and creates its worktree for the tab.
///
/// The repository is not asked for here: it is already chosen on the screen
/// behind this sheet, and `tab.repoPath` is what that choice writes.
struct NewWorktreeSheet: View {
    @Bindable var tab: TaskTab
    @Environment(\.dismiss) private var dismiss

    @State private var branchName = ""
    @State private var stripsBranchPrefix = false
    @State private var isEditingLocation = false
    @State private var locationOverride = ""
    @State private var errorMessage: String?
    @State private var isCreating = false

    private var repositoryPath: String { tab.repoPath ?? "" }

    private var canCreate: Bool {
        !repositoryPath.isEmpty && !branchName.isEmpty && !isCreating
    }

    /// Where the worktree will land, given every choice on the sheet. Also
    /// what seeds the location field the moment the user opens it, so editing
    /// starts from the derived answer rather than from nothing.
    private var derivedPath: String {
        WorkspaceProvisioner.worktreePath(
            repository: repositoryPath,
            branch: branchName,
            basePath: AppSettings.shared.worktreeBasePath,
            strippingPrefix: stripsBranchPrefix
        )
    }

    private var resolvedPath: String {
        isEditingLocation && !locationOverride.isEmpty
            ? (locationOverride as NSString).expandingTildeInPath
            : derivedPath
    }

    private var branchHasPrefix: Bool {
        branchName.contains("/")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.base) {
            Text("New Worktree").font(.headline)

            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text("Branch").font(.callout).foregroundStyle(.secondary)
                TextField("Branch name", text: $branchName)
                    .textFieldStyle(.roundedBorder)
                    .plumeID(AccessibilityID.worktreeBranchField, value: branchName, setValue: { branchName = $0 })
                    .background(InitialFocus())
                if branchHasPrefix {
                    Toggle("Drop the branch prefix from the folder name", isOn: $stripsBranchPrefix)
                        .plumeID(
                            AccessibilityID.worktreeStripPrefixToggle,
                            value: stripsBranchPrefix ? "on" : "off",
                            invoke: { stripsBranchPrefix.toggle() }
                        )
                }
            }

            location

            if let errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .plumeID(AccessibilityID.worktreeCancelButton, invoke: { dismiss() })
                Button("Create", action: create)
                    .keyboardShortcut(.defaultAction)
                    .plumeID(AccessibilityID.worktreeCreateButton, value: errorMessage, invoke: create)
                    .disabled(!canCreate)
            }
        }
        .padding(Spacing.l)
        .frame(width: 480)
        // Chrome, not chat: the sheet is presented from the statusline, which
        // sits under the conversation's ambient font, and inherits it without
        // this. A path is the thing this sheet most needs to show whole.
        .plumeTheme(
            bodySize: CGFloat(AppSettings.defaultChatFontSize),
            setsAmbientFont: false
        )
        .task {
            let prefix = await GitService.shared.configuredBranchPrefix(
                in: tab.repoPath,
                configuration: AppSettings.shared.projectsConfiguration
            ) ?? WorkspaceProvisioner.defaultBranchPrefix
            // The user may have started typing while git answered.
            guard branchName.isEmpty else { return }
            branchName = WorkspaceProvisioner.suggestedBranchName(for: tab.task?.title ?? "", prefix: prefix)
        }
    }

    /// The derived path reads as a caption until the user asks to change it,
    /// which keeps the common case to one field.
    @ViewBuilder
    private var location: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(alignment: .firstTextBaseline) {
                Text("Location").font(.callout).foregroundStyle(.secondary)
                Spacer()
                if !isEditingLocation {
                    Button("Edit") {
                        locationOverride = derivedPath
                        isEditingLocation = true
                    }
                    .buttonStyle(.link)
                    .plumeID(AccessibilityID.worktreeEditLocationButton)
                }
            }
            if isEditingLocation {
                HStack {
                    TextField("Worktree path", text: $locationOverride)
                        .textFieldStyle(.roundedBorder)
                        .plumeID(AccessibilityID.worktreeLocationField, value: locationOverride, setValue: { locationOverride = $0 })
                    Button("Choose…", action: chooseLocation)
                        .plumeID(AccessibilityID.worktreeChooseLocationButton)
                }
            } else if !repositoryPath.isEmpty && !branchName.isEmpty {
                Text(abbreviated(resolvedPath))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .textSelection(.enabled)
            }
        }
    }

    private func abbreviated(_ path: String) -> String {
        path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
    }

    /// The panel picks the *parent* directory; `git worktree add` wants a path
    /// that does not exist yet, so the branch's folder name is appended to it.
    private func chooseLocation() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let name = WorkspaceProvisioner.worktreeDirectoryName(
            for: branchName,
            strippingPrefix: stripsBranchPrefix
        )
        locationOverride = url.appending(path: name).path
    }

    private func create() {
        isCreating = true
        errorMessage = nil
        let repository = repositoryPath
        let basePath = AppSettings.shared.worktreeBasePath
        let override = isEditingLocation && !locationOverride.isEmpty ? locationOverride : nil
        let strippingPrefix = stripsBranchPrefix
        let branch = branchName
        Task {
            do {
                // `git worktree add` checks out a whole tree, so this is the
                // slowest call the app makes. On the main thread it froze the
                // sheet before the spinner could draw.
                let path = try await GitService.shared.createWorktree(
                    repository: repository,
                    branch: branch,
                    basePath: basePath,
                    strippingPrefix: strippingPrefix,
                    explicitPath: override
                )
                TabDirectoryStore.shared.setDirectory(path, forTab: tab)
                tab.repoPath = repository
                tab.branchName = branch
                tab.workspaceKind = .worktree
                tab.task?.recordOwnedWorktree(OwnedWorktree(path: path, repoPath: repository, branch: branch))
                RecentFolders.remember(repository)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                isCreating = false
            }
        }
    }
}
