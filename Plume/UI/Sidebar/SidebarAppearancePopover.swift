import AppKit
import SwiftData
import SwiftUI

/// A group's name, icon and color, edited from its context menu or header.
struct GroupAppearancePopover: View {
    @Bindable var group: TaskGroup
    @State private var plumeLabel: String
    @State private var openingName: String
    let selectsName: Bool

    init(group: TaskGroup, selectsName: Bool = false) {
        self.group = group
        self.selectsName = selectsName
        _plumeLabel = State(initialValue: group.name)
        _openingName = State(initialValue: group.name)
    }

    var body: some View {
        SidebarAppearanceEditor(
            tint: $group.tint,
            inheritedTint: nil,
            iconName: $group.iconName,
            iconTint: group.tint,
            iconWeight: SidebarMetrics.headerWeight,
            plumeLabel: plumeLabel,
            isLive: { group.isLive }
        ) {
            SidebarTextField(
                title: "Name",
                placeholder: "Group name",
                font: .title3,
                text: $group.name,
                plumeID: AccessibilityID.sidebarNameField,
                plumeLabel: plumeLabel,
                focusesAndSelects: selectsName
            )
        } onClose: {
            guard group.isLive else { return }
            group.settleName()
        } onCancel: {
            guard group.isLive else { return }
            group.cancelNameEdit(restoring: openingName)
        }
    }
}

/// A task's name, description, icon and color, edited from its context menu.
struct TaskAppearancePopover: View {
    @Bindable var task: WorkTask
    @State private var label: String

    init(task: WorkTask) {
        self.task = task
        _label = State(initialValue: TitleStore.shared.displayTitle(for: task))
    }

    var body: some View {
        let appearance = SidebarTaskAppearance(task: task, settings: .shared)
        let generatedTitle = TitleStore.shared.generatedTitle(for: task)
        SidebarAppearanceEditor(
            tint: $task.tint,
            inheritedTint: task.group?.tint,
            iconName: $task.iconName,
            iconTint: appearance.iconTint,
            iconWeight: appearance.weight,
            plumeLabel: label,
            isLive: { task.isLive }
        ) {
            SidebarTextField(
                title: "Name",
                placeholder: TitleStore.namePlaceholder(generatedTitle: generatedTitle),
                font: .title3,
                text: $task.title,
                plumeID: AccessibilityID.sidebarNameField,
                plumeLabel: label
            )
            SidebarTextField(
                title: "Description",
                placeholder: "Description",
                font: .body,
                text: $task.taskDescription,
                plumeID: AccessibilityID.sidebarDescriptionField,
                plumeLabel: label
            )
        } onClose: {
            guard task.isLive else { return }
            let title = task.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if title != task.title { task.title = title }
            let description = task.taskDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            if description != task.taskDescription { task.taskDescription = description }
        }
    }
}

private struct SidebarTextField: View {
    let title: String
    let placeholder: String
    let font: Font
    @Binding var text: String
    let plumeID: String
    let plumeLabel: String
    var focusesAndSelects = false

    @FocusState private var focused: Bool
    @State private var selection: TextSelection?

    var body: some View {
        TextField(title, text: $text, selection: $selection, prompt: Text(placeholder))
            .focused($focused)
            .onAppear {
                guard focusesAndSelects else { return }
                focused = true
                selection = TextSelection(range: text.startIndex..<text.endIndex)
            }
            .textFieldStyle(.roundedBorder)
            .labelsHidden()
            .font(font)
            .accessibilityLabel(title)
            .plumeID(plumeID, label: plumeLabel, value: text, setValue: { text = $0 })
    }
}

private struct SidebarAppearanceEditor<Fields: View>: View {
    @Binding var tint: SidebarTint?
    let inheritedTint: SidebarTint?
    @Binding var iconName: String?
    /// The color the real icon will take, or nil when it renders untinted.
    let iconTint: SidebarTint?
    let iconWeight: Font.Weight
    let plumeLabel: String
    let isLive: () -> Bool
    @ViewBuilder let fields: Fields
    let onClose: () -> Void
    var onCancel: () -> Void = {}

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            fields
            Divider()
            SidebarTintPicker(selection: $tint, inherited: inheritedTint, plumeLabel: plumeLabel)
            Divider()
            SidebarIconPicker(
                iconName: $iconName,
                tint: iconTint,
                weight: iconWeight,
                plumeLabel: plumeLabel,
                isLive: isLive
            )
        }
        .onSubmit { dismiss() }
        .onExitCommand {
            onCancel()
            dismiss()
        }
        .padding(Spacing.s)
        .frame(width: 290)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Divider()
                Link(destination: URL(string: "https://developer.apple.com/sf-symbols/")!) {
                    HStack {
                        VStack(alignment: .leading, spacing: Spacing.xxxs) {
                            HStack {
                                Text("Download SF Symbols from Apple")
                                Image(systemName: "arrow.up.forward.square")
                            }
                            .foregroundStyle(.tint)
                            Text("to browse icon options")
                                .font(.caption)
                                .emphasis(.secondary)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, Spacing.s)
                    .padding(.vertical, Spacing.xs)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .plumeID(AccessibilityID.sidebarSFSymbolsLink)
            }
        }
        .plumeID(AccessibilityID.sidebarAppearancePopover, label: plumeLabel)
        .onDisappear(perform: onClose)
    }
}

/// No color, the theme's text color, or a palette color.
private struct SidebarTintPicker: View {
    @Binding var selection: SidebarTint?
    /// What a nil selection falls back to — a task's group color.
    let inherited: SidebarTint?
    let plumeLabel: String

    @Environment(\.theme) private var theme
    /// Keeps the extended wheel until the popover closes, so picking another
    /// color doesn't rearrange it under the pointer.
    @State private var openedExtended = false

    private var extended: Bool {
        theme.colors.usesExtendedPalette || openedExtended || selection?.isExtended == true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Text("Color")
                .font(.subheadline.weight(.semibold))
                .emphasis(.secondary)
            HStack(spacing: Spacing.base) {
                PaletteWheel(
                    color: theme.colors.color(for:),
                    ringColor: .primary,
                    selection: selection,
                    extended: extended,
                    lumNames: theme.colors.isLum,
                    plumeID: AccessibilityID.sidebarTintSwatch,
                    plumeLabel: plumeLabel,
                    onSelect: { selection = $0 }
                )
                VStack(alignment: .leading, spacing: Spacing.s) {
                    CaptionedSwatch(inherited == nil ? "None" : "Group color") {
                        noColorSwatch
                    }
                    CaptionedSwatch("Text") {
                        PaletteSwatch(
                            color: theme.colors.foreground,
                            ringColor: .primary,
                            isSelected: selection == .text,
                            help: "The theme's text color",
                            plumeID: AccessibilityID.sidebarTintSwatch,
                            plumeLabel: "\(plumeLabel) text",
                            size: SwatchMetrics.compact,
                            select: { selection = .text }
                        )
                    }
                }
            }
        }
        .onAppear { openedExtended = selection?.isExtended == true }
    }

    private var noColorSwatch: some View {
        PaletteSwatch(
            color: inherited.flatMap(theme.colors.color(for:)),
            ringColor: .primary,
            isSelected: selection == nil,
            help: inherited == nil ? "No color" : "The group's color",
            plumeID: AccessibilityID.sidebarTintSwatch,
            plumeLabel: "\(plumeLabel) none",
            size: SwatchMetrics.compact,
            select: { selection = nil }
        ) {
            if inherited == nil {
                Rectangle()
                    .fill(.secondary)
                    .frame(width: 1, height: SwatchMetrics.compact)
                    .rotationEffect(.degrees(45))
            }
        }
    }
}

/// A field for any SF Symbol's name, the recently used custom icons and a grid of popular ones.
struct SidebarIconPicker: View {
    @Binding var iconName: String?
    let tint: SidebarTint?
    let weight: Font.Weight
    let plumeLabel: String
    let isLive: () -> Bool

    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var original: String?
    @State private var suggestions = SymbolSuggestions()
    @FocusState private var fieldIsFocused: Bool

    private static let cellWidth = SymbolFieldMetrics.iconWidth
    private static let cellHeight: CGFloat = 24
    /// Ends the list above the popover's footer, partway through a row so it reads as scrollable.
    private static let suggestionListHeight: CGFloat = 150
    private static let coveredGridOpacity = 0.3

    static func isSymbol(_ name: String) -> Bool {
        DrawableSymbols.contains(name)
    }

    private var trimmedDraft: String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var draftIsInvalid: Bool {
        SymbolSuggestions.restoresOriginal(onClosingWith: draft)
    }

    private var canRevert: Bool {
        iconName != original || draft != (original ?? "")
    }

    private var popular: [String] {
        SidebarIcons.popular(filled: AppSettings.shared.sidebarSuggestsFilledIcons)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .emphasis(.secondary)
    }

    private var recent: [String] {
        AppSettings.shared.recentSidebarIcons
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack {
                sectionHeader("Icon")
                Spacer()
                if suggestions.hasNoMatch {
                    Text(SymbolSuggestions.noMatchMessage)
                        .font(.subheadline)
                        .transition(.opacity)
                        .plumeID(AccessibilityID.sidebarIconNoMatch, label: plumeLabel)
                }
            }
            .animation(.easeOut(duration: 0.12), value: suggestions.hasNoMatch)
            HStack(spacing: SymbolFieldMetrics.fieldSpacing) {
                preview
                TextField(
                    "Icon name",
                    text: Binding(get: { draft }, set: type),
                    prompt: Text("SF Symbol name")
                )
                    .textFieldStyle(.roundedBorder)
                    .focused($fieldIsFocused)
                    .onKeyPress(keys: [.upArrow, .downArrow, .return, .escape], action: handleKey)
                    // Keypad Enter and Shift-Return never reach `handleKey` as a plain Return.
                    .onSubmit(submit)
                    .submitScope()
                    .plumeID(
                        AccessibilityID.sidebarIconNameField,
                        label: plumeLabel,
                        value: draft,
                        setValue: type
                    )
                Button(action: revert) {
                    Image(systemName: "arrow.uturn.backward")
                }
                .buttonStyle(.plain)
                .emphasis(.secondary)
                .help("Restore the icon from when this opened")
                .plumeID(AccessibilityID.sidebarIconRevertButton, label: plumeLabel, invoke: revert)
                .disabled(!canRevert)
                Button(action: clear) {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .emphasis(.secondary)
                .help("Remove the icon")
                .plumeID(AccessibilityID.sidebarIconClearButton, label: plumeLabel, invoke: clear)
                .disabled(iconName == nil && draft.isEmpty)
            }
            VStack(alignment: .leading, spacing: Spacing.s) {
                if !recent.isEmpty {
                    sectionHeader("Recent")
                    grid(recent)
                }
                sectionHeader("Popular")
                grid(popular)
            }
            .opacity(suggestions.isShowing ? Self.coveredGridOpacity : 1)
            .overlay(alignment: .top) {
                if suggestions.isShowing {
                    suggestionList
                        .offset(y: -4)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.12), value: suggestions.isShowing)
        }
        .onAppear {
            draft = iconName ?? ""
            original = iconName
        }
        .announcesSelection(suggestions.announcement)
        .task {
            await Task.detached { _ = SymbolNameIndex.bundled }.value
        }
        .onChange(of: fieldIsFocused) { _, isFocused in
            if !isFocused { suggestions.dismiss() }
        }
        .onChange(of: draft) { _, _ in
            if draft != suggestions.text { suggestions.dismiss() }
            let name = trimmedDraft
            if name.isEmpty {
                iconName = nil
            } else if Self.isSymbol(name) {
                iconName = name
            }
        }
        .onDisappear {
            guard isLive() else { return }
            if draftIsInvalid {
                iconName = original
            } else {
                AppSettings.shared.recentSidebarIcons =
                    SidebarIcons.recording(iconName, in: AppSettings.shared.recentSidebarIcons)
            }
        }
    }

    @ViewBuilder
    private var preview: some View {
        Group {
            if draftIsInvalid {
                Image(systemName: "nosign")
                    .fontWeight(weight)
                    .emphasis(.subtle)
            } else if !trimmedDraft.isEmpty {
                symbol(trimmedDraft)
            } else {
                Color.clear
            }
        }
        .frame(width: Self.cellWidth, height: Self.cellHeight)
    }

    private var suggestionList: some View {
        // Choosing empties the live list while this one is still fading out.
        let matches = suggestions.matches
        return ComposerSuggestionPanel(
            items: matches.map(SymbolSuggestion.init),
            selectedIndex: suggestions.selectedIndex ?? -1,
            onSelect: { choose(matches[$0]) },
            isTopOfPanel: false,
            maxListHeight: Self.suggestionListHeight,
            scrollResetKey: suggestions.text,
            rowPadding: SymbolFieldMetrics.rowPadding
        ) { index, suggestion in
            HStack(spacing: SymbolFieldMetrics.fieldSpacing + SymbolFieldMetrics.fieldTextInset) {
                symbol(suggestion.name)
                    .frame(width: Self.cellWidth)
                    .accessibilityHidden(true)
                Text(suggestion.name)
                    .font(theme.typography.caption.font)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .help(suggestion.name)
            .plumeID(
                AccessibilityID.sidebarIconSuggestionRow,
                label: "\(plumeLabel) \(suggestion.name)",
                value: index == suggestions.selectedIndex ? "selected" : nil,
                invoke: { choose(suggestion.name) }
            )
        }
        .fixedSize(horizontal: false, vertical: true)
        .shadow(color: .black.opacity(0.2), radius: 8, y: 3)
        .plumeID(AccessibilityID.sidebarIconSuggestions, label: plumeLabel)
    }

    private func type(_ text: String) {
        // The field also writes its unchanged text back when editing ends.
        guard text != draft else { return }
        suggestions.update(text: text)
        draft = text
    }

    private func choose(_ name: String) {
        draft = name
        suggestions.dismiss()
    }

    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        guard SymbolSuggestions.takesKey(with: press.modifiers) else { return .ignored }
        return switch press.key {
        case .downArrow: moveSelection(by: 1)
        case .upArrow: moveSelection(by: -1)
        case .return: pickOnReturn()
        case .escape: closeSuggestions()
        default: .ignored
        }
    }

    private func moveSelection(by delta: Int) -> KeyPress.Result {
        if suggestions.isShowing {
            suggestions.moveSelection(by: delta)
        } else {
            suggestions.update(text: draft)
        }
        return suggestions.isShowing ? .handled : .ignored
    }

    private func submit() {
        switch suggestions.submitAction {
        case .pick(let name): choose(name)
        case .closePopover: dismiss()
        }
    }

    /// Leaves a Return that picks nothing to `submit`.
    private func pickOnReturn() -> KeyPress.Result {
        guard case .pick(let name) = suggestions.submitAction else { return .ignored }
        choose(name)
        return .handled
    }

    private func closeSuggestions() -> KeyPress.Result {
        guard suggestions.isShowing else { return .ignored }
        suggestions.dismiss()
        return .handled
    }

    private func grid(_ names: [String]) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Spacing.xxs), count: SidebarIcons.columns), spacing: Spacing.xxs) {
            ForEach(names, id: \.self) { name in
                symbolButton(name)
            }
        }
    }

    private func symbol(_ name: String) -> some View {
        let color = tint.flatMap(theme.colors.color(for:))
        return Image(systemName: name)
            .symbolRenderingMode(SidebarIcons.renderingMode(twoTone: AppSettings.shared.sidebarTwoToneIcons))
            .fontWeight(weight)
            .foregroundStyle(color.map(AnyShapeStyle.init) ?? AnyShapeStyle(.primary))
    }

    private func clear() {
        draft = ""
    }

    private func revert() {
        draft = original ?? ""
    }

    private func symbolButton(_ name: String) -> some View {
        let isSelected = iconName == name
        return Button {
            draft = name
        } label: {
            symbol(name)
                .frame(maxWidth: .infinity)
                .frame(height: Self.cellHeight)
                .background(
                    isSelected ? AnyShapeStyle(theme.colors.selection.opacity(0.25)) : AnyShapeStyle(.clear),
                    in: .rect(cornerRadius: CornerRadius.medium)
                )
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(name)
        .plumeID(
            AccessibilityID.sidebarIconSwatch,
            label: "\(plumeLabel) \(name)",
            value: isSelected ? "selected" : nil,
            invoke: { draft = name }
        )
    }
}

/// The columns the icon name field and its suggestions share, so a symbol sits
/// under the current icon and a name under the typed text.
enum SymbolFieldMetrics {
    static let iconWidth: CGFloat = 28
    static let fieldSpacing: CGFloat = Spacing.xs
    /// Keeps the list, which steps out past the field, clear of the popover's edge.
    static let rowPadding: CGFloat = Spacing.xxs

    /// Where a rounded field starts its text. AppKit decides this, so ask it.
    static let fieldTextInset: CGFloat = {
        let field = NSTextField(string: "")
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        let fieldEditorPadding: CGFloat = 2
        let bounds = NSRect(x: 0, y: 0, width: 200, height: 24)
        return (field.cell?.drawingRect(forBounds: bounds).minX ?? 0) + fieldEditorPadding
    }()
}

private struct SymbolSuggestion: Identifiable {
    let name: String
    var id: String { name }
}
