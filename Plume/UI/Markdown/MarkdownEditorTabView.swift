import AppKit
import SwiftUI

/// A markdown tab: the file's editor, with a banner when the file changes
/// on disk under unsaved edits. Unmounted while hidden; the document in
/// `MarkdownDocumentStore` keeps the editor across mounts.
struct MarkdownEditorTabView: View {
    let task: WorkTask
    let tab: TaskTab
    let isVisible: Bool
    let isFocused: Bool

    @State private var document: MarkdownDocument?

    var body: some View {
        Group {
            if let document {
                MarkdownDocumentView(document: document, isVisible: isVisible, isFocused: isFocused)
            } else if tab.markdownPath == nil {
                ContentUnavailableView("No File", systemImage: "doc.text")
            } else {
                Color.clear
            }
        }
        .onAppear(perform: openDocument)
        .onChange(of: tab.markdownPath) { openDocument() }
    }

    private func openDocument() {
        guard let path = tab.markdownPath else { return }
        document = MarkdownDocumentStore.shared.document(for: tab.id, path: path)
    }
}

private struct MarkdownDocumentView: View {
    let document: MarkdownDocument
    let isVisible: Bool
    let isFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if document.loadState == .loaded, document.diskState != .inSync {
                MarkdownDiskBanner(document: document)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            switch document.loadState {
            case .loading:
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let message):
                ContentUnavailableView {
                    Label("Can't Open \(document.fileName)", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message)
                } actions: {
                    Button("Reveal in Finder") { FileTabActions.revealInFinder(path: document.path) }
                        .plumeID(AccessibilityID.markdownRevealButton) {
                            FileTabActions.revealInFinder(path: document.path)
                        }
                }
            case .loaded:
                MarkdownEditorSlot(document: document, isVisible: isVisible, isFocused: isFocused)
            }
        }
        .animation(.snappy(duration: 0.2), value: document.diskState)
    }
}

private struct MarkdownDiskBanner: View {
    let document: MarkdownDocument

    var body: some View {
        HStack(spacing: Spacing.xs) {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
            switch document.diskState {
            case .deletedOnDisk:
                Text("This file was deleted. Save to recreate it.")
            case .unreadableOnDisk:
                Text("This file couldn't be read: \(document.diskError ?? "unknown error")")
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer()
                Button("Try Again", action: document.checkDiskAgain)
                    .plumeID(AccessibilityID.markdownReloadButton, invoke: document.checkDiskAgain)
                Button("Keep Mine", action: document.keepMine)
                    .plumeID(AccessibilityID.markdownKeepMineButton, invoke: document.keepMine)
            case .changedOnDisk, .inSync:
                Text("This file changed on disk.")
                Spacer()
                Button("Reload", action: document.reloadFromDisk)
                    .plumeID(AccessibilityID.markdownReloadButton, invoke: document.reloadFromDisk)
                Button("Keep Mine", action: document.keepMine)
                    .plumeID(AccessibilityID.markdownKeepMineButton, invoke: document.keepMine)
            }
            Spacer(minLength: 0)
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.horizontal, Spacing.s)
        .padding(.vertical, Spacing.xs)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .plumeID(AccessibilityID.markdownDiskBanner, value: document.diskState.rawValue)
    }

    private var symbol: String {
        switch document.diskState {
        case .deletedOnDisk: "trash"
        case .unreadableOnDisk: "exclamationmark.triangle"
        case .changedOnDisk, .inSync: "arrow.triangle.2.circlepath"
        }
    }
}

/// Where the document's editor mounts. It holds the editor only while no
/// other window's slot does; otherwise it offers to move it here.
private struct MarkdownEditorSlot: View {
    let document: MarkdownDocument
    let isVisible: Bool
    let isFocused: Bool

    @State private var id = UUID()

    var body: some View {
        // A container, not a `Group`, so appearing and disappearing follow
        // the slot rather than each branch.
        ZStack {
            if document.editorOwner == id {
                MarkdownEditorHost(
                    document: document,
                    fontSize: CGFloat(AppSettings.shared.chatFontSize),
                    accentTint: AppSettings.shared.accentTint
                )
                .plumeID(
                    AccessibilityID.markdownEditor,
                    label: document.fileName,
                    value: document.isDirty ? "dirty" : nil
                )
                .claimsPaneFocus(isVisible: isVisible, isFocused: isFocused) {
                    document.editor.focus()
                }
            } else {
                ContentUnavailableView {
                    Label("Open in another window", systemImage: "macwindow.on.rectangle")
                } actions: {
                    Button("Show Here", action: showHere)
                        .plumeID(AccessibilityID.markdownShowHereButton, invoke: showHere)
                }
            }
        }
        .onAppear(perform: claimIfFree)
        .onChange(of: document.editorOwner) { claimIfFree() }
        .onDisappear {
            if document.editorOwner == id { document.editorOwner = nil }
        }
    }

    private func claimIfFree() {
        if document.editorOwner == nil { document.editorOwner = id }
    }

    private func showHere() {
        document.editorOwner = id
    }
}

/// Hosts the document's editor, which outlives this view: each mount adds
/// the same editor to a fresh container.
private struct MarkdownEditorHost: NSViewRepresentable {
    let document: MarkdownDocument
    let fontSize: CGFloat
    let accentTint: SidebarTint?

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        attach(to: container)
        updateNSView(container, context: context)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        if document.editor.superview !== container { attach(to: container) }
        document.editor.update(fontSize: fontSize, isActive: context.environment.appearsActive, accentTint: accentTint)
    }

    private func attach(to container: NSView) {
        let editor = document.editor
        editor.frame = container.bounds
        editor.autoresizingMask = [.width, .height]
        container.addSubview(editor)
    }
}
