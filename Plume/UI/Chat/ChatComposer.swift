import AppKit
import Dispatch
import SwiftUI

/// The chat composer: multiline text, sending on a configurable key.
///
/// A chat that sends on bare Return makes a half-typed multi-line message
/// unrecoverable the instant you press it, where the terminal underneath
/// would have just kept editing. ⌘↩ to send, ↩ to insert a newline, matches
/// the terminal's own forgiveness — still the default for anyone who used
/// Plume before plain Return became the default for new installs; see
/// `AppSettings.resolveComposerSendKey`. Whichever key sends, the other
/// (with Shift) inserts a newline instead.
struct ChatComposer: View, ThemedView {
    @Bindable var task: WorkTask
    let tab: TaskTab
    var isVisible = true
    var focusRequests = 0
    /// Whether this composer's tab takes first responder: false for the
    /// other pane of a split.
    var isFocused = true
    /// Whether something else in the panel already sits above the composer
    /// (the docked plan bar) — the caller is the only one who knows.
    var hasContentAbove = false
    /// Whether the panel continues below the composer (the statusline footer).
    var hasContentBelow = false
    /// Set by `ChatTabView` to pull a queued message (rendered there, above
    /// the panel) back into the draft for editing — the same operation the
    /// Up-arrow recall path below already does, since only this view knows
    /// how to keep `hasSendableText` in sync with the draft it writes.
    var editQueuedMessageIndex: Binding<Int?> = .constant(nil)
    /// Set by `ChatTabView` with a delivering message the CLI gave back, to
    /// put in the draft the same way as a queued one.
    var withdrawnMessageToEdit: Binding<[UserContentBlock]?> = .constant(nil)
    /// Set by `ChatTabView`'s queued rows to run `sendNow`, which takes the
    /// draft along.
    var sendNowRequested: Binding<Bool> = .constant(false)
    /// Pages the transcript above the composer on Page Up and Page Down.
    var onPageScroll: ((_ up: Bool) -> Void)?
    /// The message that just launched the agent, so the caller can open the
    /// conversation on it rather than waiting for the transcript. Fires only
    /// on the launch path, which is a tab's first message.
    var onLaunch: (String) -> Void = { _ in }
    var suggestionDirection = ComposerSuggestionDirection.up
    /// Set when the tab has no agent of its own and sends somewhere else.
    var handOff: ComposerHandOff?
    /// Inside the panel, over the field.
    var aboveField: AnyView?

    @State private var inputFocused = false
    @Environment(\.chatFontSize) private var fontSize
    @Environment(\.theme) var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    @State private var settings = AppSettings.shared
    @State private var drafts = DraftStore.shared
    @State private var commandMemory = SlashCommandMemory.shared
    @State private var tabDirectories = TabDirectoryStore.shared
    @State private var caretLocation = 0
    @State private var pendingCaretLocation: Int?
    @State private var autocomplete = ComposerAutocompleteRouter()
    /// The panel that just closed, kept on screen while it collapses.
    @State private var closingSuggestionPanel: SuggestionPanel?
    @State private var textAreaTop: CGFloat = 0
    @State private var isRunningCodexCommand = false
    /// Kept until the draft that caused it is edited.
    @State private var sideQuestionError: String?
    @State private var addDirectoryError: (message: String, draft: String)?

    private var changeDirectory: ChangeDirectoryCommand { .forTab(tab.id) }

    private var headlessSession: (any AgentSession)? {
        guard tab.transport == .headless else { return nil }
        return AgentSessionManager.shared.existingSession(for: tab.id)
    }

    private var message: Binding<String> {
        let drafts = drafts
        let tabID = tab.id
        return Binding(
            get: { drafts.draft(forTab: tabID) },
            set: { drafts.setDraft($0, forTab: tabID) }
        )
    }

    /// Tracked separately from the draft text so a keystroke does not
    /// invalidate this whole body. The draft changes on every character; only
    /// its emptiness matters here, and that flips twice a message.
    ///
    /// Seeded from whatever draft already exists on `.onAppear`, so a
    /// composer that mounts already holding text — returning from another
    /// task, say — starts with its send button enabled rather than waiting
    /// for the next keystroke to catch it up.
    @State private var hasSendableText = false

    private func sendableText(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var attachedImages: [ChatImage] {
        drafts.attachments(forTab: tab.id)
    }

    /// An image alone is a message worth sending, so the send button tracks
    /// both halves of the draft.
    private var canSend: Bool {
        (hasSendableText || !attachedImages.isEmpty) && handOff?.isReady != false
    }

    private var supportsSendNow: Bool {
        Self.supportsSendNow(
            provider: tab.provider,
            sessionSupportsSendNow: headlessSession?.supportsSendNow
        )
    }

    static func supportsSendNow(
        provider: AgentProviderKind,
        sessionSupportsSendNow: Bool?
    ) -> Bool {
        provider.supportsSendNow && sessionSupportsSendNow != false
    }

    static func canRunSendNowCommand(
        isVisible: Bool,
        isFocused: Bool,
        transport: AgentTransport,
        provider: AgentProviderKind,
        sessionSupportsSendNow: Bool?,
        canSend: Bool,
        hasQueuedMessages: Bool
    ) -> Bool {
        guard isVisible, isFocused, transport == .headless else { return false }
        guard supportsSendNow(provider: provider, sessionSupportsSendNow: sessionSupportsSendNow) else {
            return false
        }
        return canSend || hasQueuedMessages
    }

    /// What the Send Now menu command runs. Only the visible composer of the
    /// focused pane publishes one, so the command never acts on a hidden tab.
    /// Home's composer publishes it too, and sends through its hand-off.
    private var sendNowCommand: (() -> Void)? {
        let hasQueue = !(headlessSession?.queuedMessages.isEmpty ?? true)
        guard Self.canRunSendNowCommand(
            isVisible: isVisible,
            isFocused: isFocused,
            transport: tab.transport,
            provider: tab.provider,
            sessionSupportsSendNow: headlessSession?.supportsSendNow,
            canSend: canSend,
            hasQueuedMessages: hasQueue
        ) else { return nil }
        return sendNow
    }

    /// What the model cycling commands run. As with Send Now, only the visible
    /// composer of the focused pane publishes them.
    private var modelCycleCommands: ModelCycleCommands? {
        guard isVisible, isFocused, !isCommandMode else { return nil }
        let state = ComposerSettings(session: headlessSession, tab: tab, defaults: .resolved(task: task))
        let installed = AgentCLIInstallation.displayedProviders(AgentCLIAvailability.shared.providers ?? [])
        let hasOtherProvider = installed.contains { $0 != state.provider }
        return ModelCycleCommands(
            nextModel: { cycleModel() },
            nextProvider: state.canChangeProvider && hasOtherProvider ? { cycleProvider(installed: installed) } : nil
        )
    }

    private func cycleModel() {
        let state = ComposerSettings(session: headlessSession, tab: tab, defaults: .resolved(task: task))
        if state.cycleModel() { return }
        Task {
            await state.refreshModels(installed: AgentCLIInstallation.displayedProviders(AgentCLIAvailability.shared.providers ?? []))
            state.cycleModel()
        }
    }

    private func cycleProvider(installed: Set<AgentProviderKind>) {
        ComposerSettings(session: headlessSession, tab: tab, defaults: .resolved(task: task))
            .cycleProvider(installed: installed)
    }

    /// Images ride only on the headless transport, and only when a ready
    /// Antigravity session advertises image prompt support. A terminal tab's
    /// input is a paste into a real TUI, which has no way to carry one.
    private var acceptsImages: Bool {
        guard tab.transport == .headless else { return false }
        if let antigravity = headlessSession as? AntigravitySession,
           antigravity.isReady,
           !antigravity.supportsImages {
            return false
        }
        return true
    }

    private func attach(_ images: [ChatImage]) {
        drafts.attach(images, toTab: tab.id)
    }

    private var attachHandler: (([ChatImage]) -> Void)? {
        guard acceptsImages else { return nil }
        let drafts = drafts
        let tabID = tab.id
        return { drafts.attach($0, toTab: tabID) }
    }

    private var skillDirectory: String? {
        tab.provider == .codex && tab.transport == .headless ? tabDirectories.directory(for: tab) : nil
    }

    private var availableSkills: [CodexSkill] {
        CodexSkillStore.shared.skills(in: skillDirectory)
    }

    private var completionPrefix: String { completionPrefix(in: drafts.draft(forTab: tab.id)) }

    private func completionPrefix(in text: String) -> String {
        tab.provider == .codex && !text.trimmingCharacters(in: .whitespaces).hasPrefix("/") ? "$" : "/"
    }

    /// The CLI's commands, from this session when it has reported and from
    /// the last one to report in this tab's directory until then, so a cold
    /// tab still completes them.
    ///
    /// Plume's own join them only once there is something to run them
    /// against. `/rc` drives a control request, which needs a live process.
    /// `/btw` needs a conversation instead, and resumes one that has no
    /// process. `/add-dir` changes the tab's own list, so it needs neither,
    /// and so does `/cd`, which moves only the tab until a conversation exists.
    /// They never shadow a name the CLI reports: if a later CLI serves `/rc`
    /// headlessly, its version wins.
    private var availableSlashCommands: [SlashCommand] { availableSlashCommands(prefix: completionPrefix) }

    private func availableSlashCommands(prefix: String) -> [SlashCommand] {
        guard tab.transport == .headless else { return [] }
        switch tab.provider {
        case .codex:
            return CodexComposerCommand.completions(prefix: prefix, skills: CodexSkillStore.shared.catalog(in: skillDirectory))
        case .antigravity:
            let reported = headlessSession?.slashCommands ?? []
            let plumeCommands = PlumeSlashCommand.commands(
                for: .antigravity,
                hasConversation: hasConversation,
                hasLiveSession: headlessSession != nil,
                reportedNames: Set(reported.map(\.name))
            )
            return reported + plumeCommands
        case .claudeCode:
            let remembered = commandMemory.commands(inDirectory: tabDirectories.directory(for: tab))
            let reported = headlessSession.map { $0.slashCommands.isEmpty ? remembered : $0.slashCommands } ?? remembered
            let plumeCommands = PlumeSlashCommand.commands(
                for: .claudeCode,
                hasConversation: hasConversation,
                hasLiveSession: headlessSession != nil,
                reportedNames: Set(reported.map(\.name))
            )
            return reported + plumeCommands
        }
    }

    /// True while the CLI list on offer is the last session's rather than this
    /// one's, so the popup can say the names are a guess.
    private var slashCommandsAreRemembered: Bool {
        tab.provider == .claudeCode && (headlessSession?.slashCommands.isEmpty ?? true)
    }

    private var isCommandMode: Bool {
        drafts.isCommandMode(forTab: tab.id)
    }

    /// Enters command mode when a draft starts with `!`, taking the `!` out
    /// of the text: the chip and the monospaced field say what mode this is,
    /// so the marker has nothing left to add.
    private func updateCommandMode(for text: String) {
        guard !isCommandMode, handOff == nil, tab.transport == .headless else { return }
        guard let stripped = CommandModeMatcher.enteringCommandMode(text) else { return }
        drafts.setCommandMode(true, forTab: tab.id)
        drafts.setDraft(stripped, forTab: tab.id)
        hasSendableText = sendableText(stripped)
        pendingCaretLocation = max(0, caretLocation - 1)
    }

    private var composerPlaceholder: String {
        if isCommandMode { return "Run a shell command…" }
        if let handOff { return handOff.placeholder }
        guard let headlessSession, !headlessSession.queuedMessages.isEmpty else {
            if headlessSession == nil, tab.agentSessionID?.isEmpty != false,
               tab.sessionJSONLPath?.isEmpty != false {
                return "Message…"
            }
            return "Message \(tab.provider.displayName)…"
        }
        return "Press ↑ to edit a queued message"
    }

    /// Accepts `command`, replacing the leading `/token` with `/name ` and
    /// moving the caret to the end of it, ahead of any arguments the user
    /// goes on to type.
    private func acceptSlashCommand(_ command: SlashCommand) {
        let tabID = tab.id
        let accepted = SlashCommandMatcher.accepting(command, in: drafts.draft(forTab: tabID), prefix: completionPrefix)
        drafts.setDraft(accepted.text, forTab: tabID)
        hasSendableText = sendableText(accepted.text)
        pendingCaretLocation = accepted.caretLocation
    }

    private func acceptMention(_ accepted: SlashCommandMatcher.AcceptedCommand) {
        drafts.setDraft(accepted.text, forTab: tab.id)
        hasSendableText = sendableText(accepted.text)
        pendingCaretLocation = accepted.caretLocation
    }

    private func updateCommandCompletion(text: String, caretLocation: Int) {
        let prefix = completionPrefix(in: text)
        autocomplete.slash.update(text: isCommandMode ? "" : text, caretLocation: caretLocation,
                                  commands: availableSlashCommands(prefix: prefix), prefix: prefix)
    }

    private func updateMentions(text: String, caretLocation: Int) {
        autocomplete.mention.updateCheckingGitLab(
            text: text,
            caretLocation: caretLocation,
            directory: tabDirectories.directory(for: tab),
            isCommandMode: isCommandMode
        )
    }

    /// Types an `@` at the caret, apart from any word it would otherwise
    /// join, and puts the caret after it so the menu opens there.
    private func insertMentionTrigger() {
        let text = drafts.draft(forTab: tab.id) as NSString
        let location = min(caretLocation, text.length)
        let previous = location > 0 ? text.substring(with: NSRange(location: location - 1, length: 1)) : ""
        let trigger = previous.isEmpty || previous.allSatisfy(\.isWhitespace) ? "@" : " @"
        let newText = text.replacingCharacters(in: NSRange(location: location, length: 0), with: trigger)
        let caret = location + (trigger as NSString).length
        drafts.setDraft(newText, forTab: tab.id)
        hasSendableText = sendableText(newText)
        pendingCaretLocation = caret
        caretLocation = caret
        updateMentions(text: newText, caretLocation: caret)
        claimInputFocus()
    }

    /// Only a change to true claims focus, so a stale true has to drop for
    /// one update first.
    private func claimInputFocus() {
        if inputFocused {
            inputFocused = false
            DispatchQueue.main.async { inputFocused = true }
        } else {
            inputFocused = true
        }
    }

    /// Pulls a queued message back into the composer for editing — the
    /// operation behind both the queued row's edit button and Up-arrow
    /// recall from an empty composer. Takes an index rather than always the
    /// last message so recall can later walk further back through the queue.
    private func editQueuedMessage(at index: Int) {
        guard let headlessSession, headlessSession.canEditQueuedMessage(at: index),
              let blocks = headlessSession.removeQueuedMessage(at: index)
        else { return }
        loadIntoDraft(blocks)
    }

    private func loadIntoDraft(_ blocks: [UserContentBlock]) {
        TaskStore.returnToComposer([blocks], of: tab)
        hasSendableText = sendableText(drafts.draft(forTab: tab.id))
    }

    private enum SuggestionPanel: Equatable {
        case slash([SlashCommand], selectedIndex: Int)
        case mention([MentionCandidate], selectedIndex: Int, isLoading: Bool)
    }

    private var suggestionPanel: SuggestionPanel? {
        if autocomplete.slash.isShowing {
            return .slash(autocomplete.slash.matches, selectedIndex: autocomplete.slash.selectedIndex)
        }
        let mention = autocomplete.mention
        if mention.isPresented {
            return .mention(mention.candidates, selectedIndex: mention.selectedIndex, isLoading: mention.isLoading)
        }
        return nil
    }

    @ViewBuilder
    private func suggestionPanelView(_ panel: SuggestionPanel) -> some View {
        switch panel {
        case .slash(let commands, let selectedIndex):
            SlashCommandAutocompleteView(
                commands: commands,
                selectedIndex: selectedIndex,
                onSelect: { autocomplete.slash.select($0) },
                isTopOfPanel: opensUp && !hasContentAbove,
                isBottomOfPanel: !opensUp,
                isRemembered: slashCommandsAreRemembered,
                tokenPrefix: completionPrefix
            )
        case .mention(let candidates, let selectedIndex, let isLoading):
            MentionAutocompleteView(
                candidates: candidates,
                selectedIndex: selectedIndex,
                isLoading: isLoading,
                onSelect: { autocomplete.mention.select($0) },
                isTopOfPanel: opensUp && !hasContentAbove,
                isBottomOfPanel: !opensUp
            )
        }
    }

    private var opensUp: Bool { suggestionDirection == .up }

    /// The panel steps out past the composer's content on the sides, and
    /// past the panel's edge on the side it opens toward when nothing else
    /// sits there.
    private var suggestionPanelOverhang: EdgeInsets {
        let inset = ComposerPanelMetrics.suggestionTextInset(contentInset: dimensions.panelContentInset)
        return EdgeInsets(
            top: opensUp && !hasContentAbove ? inset : 0,
            leading: inset,
            bottom: opensUp ? 0 : inset,
            trailing: inset
        )
    }

    private func trackClosingPanel(from old: SuggestionPanel?, to new: SuggestionPanel?) {
        if new == nil {
            closingSuggestionPanel = old
        } else if closingSuggestionPanel != nil {
            closingSuggestionPanel = nil
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // A composer pinned to the bottom grows its panel upward from the
            // field; one anchored to the top grows it downward.
            if opensUp {
                ZStack(alignment: .bottom) {
                    if let panel = suggestionPanel ?? closingSuggestionPanel {
                        suggestionPanelView(panel)
                            .plumeControlsHidden(suggestionPanel == nil)
                            .padding(.bottom, dimensions.panelContentInset)
                    }
                }
                .bottomReveal(
                    isRevealed: suggestionPanel != nil,
                    overhang: suggestionPanelOverhang,
                    animation: Self.suggestionPanelAnimation,
                    onHidden: { closingSuggestionPanel = nil }
                )
            }

            ComposerFieldStack(
                animation: ComposerHeightMotion.editAnimation(reducesMotion: reducesMotion, animatesTypedText: settings.animateTypedText),
                crossfadeAnimation: ComposerHeightMotion.crossfadeAnimation(reducesMotion: reducesMotion, animatesTypedText: settings.animateTypedText),
                slideAnimation: ComposerHeightMotion.slideAnimation(reducesMotion: reducesMotion, animatesTypedText: settings.animateTypedText),
                growsUp: opensUp
            ) {
                if let aboveField {
                    aboveField
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.bottom, dimensions.panelContentInset)
                }
                if !attachedImages.isEmpty {
                    ComposerAttachmentStrip(
                        images: attachedImages,
                        onRemove: { drafts.removeAttachment(at: $0, fromTab: tab.id) }
                    )
                    .padding(.bottom, dimensions.panelContentInset)
                }
                if let addDirectoryError {
                    composerErrorRow(addDirectoryError.message, id: AccessibilityID.composerAddDirectoryError)
                }
                if let sideQuestionError {
                    composerErrorRow(sideQuestionError, id: AccessibilityID.composerSideQuestionError)
                }
                if changeDirectory.prompt != nil {
                    ChangeDirectoryPromptRow(command: changeDirectory)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
                if isCommandMode {
                    commandModeChip
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            } field: {
                MarkdownComposerTextView(
                    text: message,
                    placeholder: composerPlaceholder,
                    fontSize: fontSize,
                    isFocused: $inputFocused,
                    sendKey: settings.composerSendKey,
                    onSend: send,
                    onTextChange: { text in
                        ConversationSearchService.shared.composerDidEdit(tabID: tab.id)
                        let sendable = sendableText(text)
                        if sendable != hasSendableText { hasSendableText = sendable }
                        if let error = addDirectoryError, error.draft != text { addDirectoryError = nil }
                        changeDirectory.draftChanged(text)
                        sideQuestionError = nil
                        updateCommandMode(for: text)
                        updateCommandCompletion(text: text, caretLocation: caretLocation)
                    },
                    onCaretChange: { location in
                        caretLocation = location
                        let text = drafts.draft(forTab: tab.id)
                        handOff?.rememberCaret(location, text)
                        updateCommandCompletion(text: text, caretLocation: location)
                        updateMentions(text: text, caretLocation: location)
                    },
                    pendingCaretLocation: $pendingCaretLocation,
                    autocompleteHandler: autocomplete,
                    onEditQueuedMessage: editQueuedHandler,
                    onPageScroll: pageScrollHandler,
                    onEscape: handleEscape,
                    onTogglePlanMode: togglePlanModeHandler,
                    recognizedSlashCommandNames: Set(availableSlashCommands(prefix: "/").map(\.name)),
                    recognizedDollarCommandNames: tab.provider == .codex && tab.transport == .headless
                        ? Set(availableSlashCommands(prefix: "$").filter(\.isPlumeProvided).map(\.name)) : [],
                    recognizedSkillNames: Set(availableSkills.map(\.name)),
                    onAttachImages: attachHandler,
                    isCommandMode: isCommandMode,
                    onDeleteBackwardWhenEmpty: isCommandMode
                        ? { drafts.setCommandMode(false, forTab: tab.id) }
                        : nil,
                    referenceResolver: ComposerReferenceResolver(tabID: tab.id, directory: tabDirectories.directory(for: tab)),
                    referencePalette: ReferenceChipPalette(colors: colors, colorScheme: colorScheme),
                    activeMention: autocomplete.mention.isPresented ? autocomplete.mention.query?.range : nil,
                    accessibilityIdentifier: AccessibilityID.composerField
                )
                // Its own line-fragment padding already covers part of the
                // composer's inset, so the first glyph lands over the control
                // strip's left edge rather than beside it. Its vertical inset
                // comes from its own `textContainerInset`, not from here.
                .padding(.horizontal, -Self.lineFragmentPadding)
                .plumeID(AccessibilityID.composerField)
            } controls: {
                HStack(spacing: dimensions.panelContentInset) {
                    if !isCommandMode {
                        mentionButton
                    }
                    ComposerControlsRow(
                        task: task,
                        tab: tab,
                        headlessSession: headlessSession
                    )
                    if headlessSession?.isWorking == true || stopsSubagents {
                        stopButton
                    }
                    if headlessSession?.supportsSteering == true,
                       headlessSession?.isWorking == true {
                        steerButton
                    }
                    sendButton
                }
                .padding(.top, dimensions.panelContentInset)
            }
            .animation(.snappy(duration: 0.2), value: isCommandMode)
            .animation(.snappy(duration: 0.2), value: sideQuestionError)
            .animation(.snappy(duration: 0.2), value: changeDirectory.prompt)
            .onGeometryChange(for: CGFloat.self) {
                $0.frame(in: .named(Self.rootSpace)).minY
            } action: { top in
                // Only the suggestion panel moves the text area within the
                // root, so the mode icon eases with its reveal rather than
                // jumping to where the reveal will end.
                withAnimation(textAreaTop == 0 ? nil : Self.suggestionPanelAnimation) { textAreaTop = top }
            }

            if !opensUp {
                ZStack(alignment: .top) {
                    if let panel = suggestionPanel ?? closingSuggestionPanel {
                        suggestionPanelView(panel)
                            .plumeControlsHidden(suggestionPanel == nil)
                            .padding(.top, dimensions.panelContentInset)
                    }
                }
                .topReveal(
                    isRevealed: suggestionPanel != nil,
                    overhang: suggestionPanelOverhang,
                    animation: Self.suggestionPanelAnimation,
                    onHidden: { closingSuggestionPanel = nil }
                )
            }
        }
        .onChange(of: suggestionPanel) { old, new in
            trackClosingPanel(from: old, to: new)
        }
        // The composer's whole content sits at one inset from the glass
        // edge, on every side — the text view's own correction above is what
        // keeps its glyphs level with the controls below it.
        .padding(dimensions.composerFieldInset)
        // On the root, whose frame is the glass's: the text area clips its
        // own content while its height animates.
        .background {
            ComposerModeBackdrop(
                task: task,
                tab: tab,
                headlessSession: headlessSession,
                textAreaTop: textAreaTop,
                tint: colors.foreground
            )
            .clipShape(.rect(
                topLeadingRadius: hasContentAbove ? 0 : dimensions.panelCornerRadius,
                bottomLeadingRadius: hasContentBelow ? 0 : dimensions.panelCornerRadius,
                bottomTrailingRadius: hasContentBelow ? 0 : dimensions.panelCornerRadius,
                topTrailingRadius: hasContentAbove ? 0 : dimensions.panelCornerRadius
            ))
        }
        #if DEBUG
        .composerResizeProbe(.panel)
        #endif
        .coordinateSpace(.named(Self.rootSpace))
        .onChange(of: isVisible, initial: true) { _, visible in
            if !visible { inputFocused = false }
        }
        .claimsPaneFocus(isVisible: isVisible, isFocused: isFocused) {
            inputFocused = true
        }
        .onChange(of: focusRequests) { claimInputFocus() }
        .onChange(of: editQueuedMessageIndex.wrappedValue) { _, index in
            guard let index else { return }
            editQueuedMessage(at: index)
            editQueuedMessageIndex.wrappedValue = nil
        }
        .onChange(of: withdrawnMessageToEdit.wrappedValue) { _, blocks in
            guard let blocks else { return }
            loadIntoDraft(blocks)
            withdrawnMessageToEdit.wrappedValue = nil
        }
        .onChange(of: sendNowRequested.wrappedValue) { _, requested in
            guard requested else { return }
            sendNowRequested.wrappedValue = false
            guard supportsSendNow else { return }
            sendNow()
        }
        .focusedSceneValue(\.sendNowAction, sendNowCommand)
        .focusedSceneValue(\.modelCycleCommands, modelCycleCommands)
        .task(id: skillDirectory) {
            if let directory = skillDirectory { await CodexSkillStore.shared.refresh(directory: directory) }
        }
        .onChange(of: availableSlashCommands) {
            updateCommandCompletion(text: drafts.draft(forTab: tab.id), caretLocation: caretLocation)
        }
        // The text view reports only the user's edits, so a draft written from
        // elsewhere — the file load, a prefill, a launch — catches up here.
        // Keyed on sendability, which flips only when the text turns blank or
        // not, so an attached image doesn't mask it and typing doesn't fire it.
        .onChange(of: sendableText(drafts.draft(forTab: tab.id))) {
            hasSendableText = sendableText(drafts.draft(forTab: tab.id))
        }
        .onChange(of: isCommandMode) {
            let text = drafts.draft(forTab: tab.id)
            updateCommandCompletion(text: text, caretLocation: caretLocation)
            updateMentions(text: text, caretLocation: caretLocation)
        }
        .onChange(of: tabDirectories.directory(for: tab)) {
            updateMentions(text: drafts.draft(forTab: tab.id), caretLocation: caretLocation)
        }
        .onAppear {
            autocomplete.slash.onAccept = acceptSlashCommand
            autocomplete.mention.onAccept = acceptMention
            let tabID = tab.id
            autocomplete.mention.onResolve = { kind, resolution in
                MentionResolver.shared.remember(resolution, for: kind, tabID: tabID, directory: tabDirectories.directory(for: tab))
            }
            let draft = drafts.draft(forTab: tab.id)
            hasSendableText = sendableText(draft)
            pendingCaretLocation = handOff?.recallCaret(draft) ?? draft.utf16.count
        }
    }

    /// `NSTextView` draws its first glyph one line-fragment padding in from
    /// its frame, which the composer's own inset has to account for.
    private static let lineFragmentPadding: CGFloat = 5
    private nonisolated static let rootSpace = "ChatComposer.root"
    private static let suggestionPanelAnimation = Animation.easeOut(duration: 0.18)

    private var sendButtonHelp: String {
        guard headlessSession?.isWorking == true else { return "Send" }
        if headlessSession is HeadlessSession, settings.queuedMessageDelivery == .afterToolCall {
            return "Send after the current tool call"
        }
        return "Queue for the next turn"
    }

    private var mentionButton: some View {
        Button(action: insertMentionTrigger) {
            Image(systemName: "plus")
                .font(.system(size: 11, weight: .bold))
                .frame(width: dimensions.composerControlHeight, height: dimensions.composerControlHeight)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.circle)
        .help(autocomplete.mention.gitLabDirectory == nil ? "Mention a file, issue or pull request" : "Mention a file, issue or merge request")
        .accessibilityLabel("Mention")
        .plumeID(AccessibilityID.composerMentionButton, invoke: insertMentionTrigger)
    }

    private var sendButton: some View {
        Button(action: send) {
            Image(systemName: "arrow.up")
                .font(.system(size: 11, weight: .bold))
                .frame(width: dimensions.composerControlHeight, height: dimensions.composerControlHeight)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.circle)
        .plumeID(AccessibilityID.composerSendButton, invoke: send)
        .disabled(!canSend || headlessSession?.isSteering == true)
        .help(sendButtonHelp)
        .accessibilityLabel(headlessSession?.isWorking == true ? "Queue" : "Send")
    }

    /// Only Claude Code stops background subagents from outside a turn.
    private var stopsSubagents: Bool {
        guard headlessSession?.isWorking != true,
              let claude = headlessSession as? HeadlessSession else { return false }
        return claude.hasWorkingSubagents
    }

    /// Matches `sendButton`'s size and shape but not its accent-colored fill,
    /// so the pair reads as two related controls with send as the primary.
    private var stopButton: some View {
        Button {
            headlessSession?.interrupt()
        } label: {
            Image(systemName: "stop.fill")
                .font(.system(size: 11, weight: .bold))
                .frame(width: dimensions.composerControlHeight, height: dimensions.composerControlHeight)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.circle)
        .help(stopsSubagents ? "Stop the subagents" : "Stop the current turn")
        .accessibilityLabel("Stop")
        .plumeID(AccessibilityID.composerStopButton)
    }

    /// Esc after Return opened this tab from the sidebar search goes back
    /// to the search, ahead of interrupting.
    private func handleEscape(_ modifiers: NSEvent.ModifierFlags) -> Bool {
        if modifiers.isDisjoint(with: [.command, .option, .control, .shift]),
           ConversationSearchService.shared.returnToSearch(fromTab: tab.id) {
            return true
        }
        return interruptOnEscape(modifiers)
    }

    /// Unlike the stop button, never stops subagents outside a turn: Esc is
    /// too easy to press by accident to kill background work with.
    private func interruptOnEscape(_ modifiers: NSEvent.ModifierFlags) -> Bool {
        guard let headlessSession,
              EscapeInterrupt.shouldInterrupt(
                  isEnabled: settings.escapeInterruptsTurn,
                  isTurnRunning: headlessSession.isWorking,
                  modifiers: modifiers
              ) else { return false }
        headlessSession.interrupt()
        return true
    }

    private var editQueuedHandler: (() -> Void)? {
        guard let session = headlessSession,
              let last = session.queuedMessages.indices.last(where: { session.canEditQueuedMessage(at: $0) })
        else { return nil }
        return { editQueuedMessage(at: last) }
    }

    private var pageScrollHandler: ((Bool) -> Void)? { onPageScroll }

    private var togglePlanModeHandler: (() -> Void)? {
        isCommandMode ? nil : { togglePlanMode() }
    }

    private func togglePlanMode() {
        let state = ComposerSettings(session: headlessSession, tab: tab, defaults: .resolved(task: task))
        if state.provider == .codex {
            state.setCollaborationMode(state.collaborationMode == .plan ? .default : .plan)
            return
        }
        let memory = LastNonPlanModeStore.shared
        if let current = state.permissionPreset { memory.remember(current, forTab: tab.id) }
        guard let next = ComposerShiftTab.togglePlan(
            current: state.permissionPreset,
            lastNonPlan: memory.preset(forTab: tab.id),
            in: state.permissionPresets
        ) else { return }
        state.setPermissionPreset(next)
    }

    /// Says what the composer will do with what is being typed. Its button
    /// leaves the mode, as Delete in an empty field does.
    private var commandModeChip: some View {
        HStack(spacing: Spacing.xxs) {
            Image(systemName: "terminal")
                .font(typography.caption.font)
            Text("bash command")
                .font(typography.caption.font)
            Button(action: leaveCommandMode) {
                Image(systemName: "xmark.circle.fill")
                    .font(typography.caption.font)
            }
            .buttonStyle(.plain)
            .help("Leave command mode")
            .accessibilityLabel("Leave command mode")
            .plumeID(AccessibilityID.composerCommandModeExitButton, invoke: leaveCommandMode)
        }
        .emphasis(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, dimensions.panelContentInset)
    }

    private func leaveCommandMode() {
        drafts.setCommandMode(false, forTab: tab.id)
    }

    private var steerButton: some View {
        Button(action: steer) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 11, weight: .bold))
                .frame(width: dimensions.composerControlHeight, height: dimensions.composerControlHeight)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.circle)
        .disabled(!canSend || isCommandMode || headlessSession?.canSteer != true)
        .help("Steer the current turn")
        .accessibilityLabel("Steer")
        .plumeID(AccessibilityID.composerSteerButton, invoke: steer)
    }

    private func steer() {
        guard canSend, !isCommandMode, let headlessSession else { return }
        let text = drafts.draft(forTab: tab.id)
        if handleCodexCommand(text) { return }
        let images = attachedImages
        let blocks: [UserContentBlock] = [.text(expandingMentions(in: text))] + images.map { .image($0) }
        Task {
            guard await headlessSession.steer(blocks: blocks) else { return }
            // Do not erase text typed while the request was awaiting its
            // reply. Only the exact acknowledged draft has been sent.
            guard drafts.draft(forTab: tab.id) == text, attachedImages == images else { return }
            drafts.setDraft("", forTab: tab.id)
            drafts.clearAttachments(forTab: tab.id)
            hasSendableText = false
        }
    }

    private func send() {
        guard canSend, headlessSession?.isSteering != true else { return }
        ConversationSearchService.shared.composerDidEdit(tabID: tab.id)
        let text = drafts.draft(forTab: tab.id)
        // Plume's own commands act on a session, which a hand-off has none
        // of, so they stay in the draft rather than reaching a new agent as
        // prose.
        if handleCodexCommand(text) || handleEffortCommand(text) { return }
        if handOff != nil, tab.provider != .codex, PlumeSlashCommand.parse(text, for: tab.provider) != nil {
            NSSound.beep()
            return
        }
        let images = attachedImages
        drafts.setDraft("", forTab: tab.id)
        drafts.clearAttachments(forTab: tab.id)
        hasSendableText = false
        // Only on the headless transport: a terminal tab's composer feeds the
        // real TUI, where `/rc` already works. And only with a session live —
        // the launch path below is a tab's first message, which has no bridge
        // to attach to, so the command is dropped rather than sent as prose.
        if !isCommandMode, images.isEmpty, tab.transport == .headless,
           let command = PlumeSlashCommand.parse(text, for: tab.provider) {
            switch command {
            case .addDirectory(let path):
                addDirectory(path, typed: text)
            case .changeDirectory(let path):
                let tabID = tab.id
                changeDirectory.run(path, typed: text, tab: tab, task: tab.task ?? task) { typed in
                    // Never over text typed while the move was in flight.
                    guard drafts.draft(forTab: tabID).isEmpty, drafts.attachments(forTab: tabID).isEmpty else { return }
                    drafts.setDraft(typed, forTab: tabID)
                    hasSendableText = true
                    autocomplete.slash.dismiss()
                }
            case .remoteControl(let name):
                if tab.reconnectsRemoteControlOnResume(session: headlessSession) {
                    tab.cancelRemoteControlOnResume()
                    return
                }
                guard let headlessSession = liveClaudeSession(for: command) else { return }
                headlessSession.setRemoteControl(
                    enabled: !headlessSession.remoteControl.isOnOrConnecting,
                    name: name
                )
            case .sideQuestion(let question):
                guard let headlessSession = liveClaudeSession(for: command) else {
                    // A question has nothing to read until a conversation
                    // exists, so it goes back in the composer rather than
                    // vanishing.
                    drafts.setDraft(text, forTab: tab.id)
                    hasSendableText = true
                    return
                }
                headlessSession.askSideQuestion(question)
            }
            return
        }
        // Command mode, headless only: a terminal tab's composer feeds the
        // real TUI, whose own bash mode already handles a leading `!`.
        let wasCommandMode = isCommandMode
        if isCommandMode {
            drafts.setCommandMode(false, forTab: tab.id)
            if let command = CommandModeMatcher.parse(text) {
                runCommand(command, images: images)
                return
            }
        }
        let sentText = wasCommandMode ? text : expandingMentions(in: text)
        let blocks: [UserContentBlock] =
            [.text(CommandModeMatcher.unescaped(sentText))] + images.map { .image($0) }
        if let handOff {
            handOver(.init(typedText: text, blocks: blocks), images: images, to: handOff)
        } else {
            dispatch(blocks)
        }
    }

    private func handOver(_ message: ComposerHandOff.Message, images: [ChatImage], to handOff: ComposerHandOff) {
        let tabID = tab.id
        Task {
            guard !(await handOff.send(message)) else { return }
            // Never over text typed while the send was in flight.
            guard drafts.draft(forTab: tabID).isEmpty, drafts.attachments(forTab: tabID).isEmpty else { return }
            drafts.setDraft(message.typedText, forTab: tabID)
            drafts.attach(images, toTab: tabID)
            hasSendableText = sendableText(message.typedText)
        }
    }

    private func expandingMentions(in text: String) -> String {
        MentionResolver.shared.expandingReferences(in: text, tabID: tab.id, directory: tabDirectories.directory(for: tab))
    }

    /// Sends the queue, then the draft, as one message, without waiting for
    /// the running turn (`AgentSession.sendNow`). A shell command or a Plume
    /// command in the draft stays put: each runs on its own, so neither can
    /// ride along as prose.
    private func sendNow() {
        guard supportsSendNow else { return }
        guard let headlessSession, headlessSession.isSteering != true,
              headlessSession.isWorking || !headlessSession.queuedMessages.isEmpty
        else {
            send()
            return
        }
        if canSend { _ = handleEffortCommand(drafts.draft(forTab: tab.id)) }
        let text = drafts.draft(forTab: tab.id)
        var draftBlocks: [UserContentBlock] = []
        let isPlumeCommand = tab.provider == .codex
            ? codexCommand(in: text) != nil
            : PlumeSlashCommand.parse(text, for: tab.provider) != nil
        if canSend, !isCommandMode, !isPlumeCommand {
            draftBlocks = [.text(CommandModeMatcher.unescaped(expandingMentions(in: text)))]
                + attachedImages.map { .image($0) }
            drafts.setDraft("", forTab: tab.id)
            drafts.clearAttachments(forTab: tab.id)
            hasSendableText = false
        }
        guard headlessSession.hasExited else {
            headlessSession.sendNow(appending: draftBlocks)
            return
        }
        // Merged with others, a first message is no longer a row of its own.
        if headlessSession.queuedMessages.count > 1 || draftBlocks.hasContent, headlessSession.holdsOpeningMessage {
            PendingFirstMessageStore.shared.withdraw(fromTab: tab.id)
        }
        AgentLauncher.sendNowAfterExit(headlessSession, appending: draftBlocks, task: tab.task ?? task, tab: tab)
    }

    /// Runs a command-mode command and hands the agent what it printed, so
    /// the result lands in the transcript rather than only on screen.
    ///
    /// Detached from `send` so the composer clears at once: the command owns
    /// however long it takes to run, and `ChatTabView` shows it meanwhile.
    ///
    /// The command and its output go as one turn, tagged the way the CLI's
    /// own bash mode writes them, so the agent reads them as a shell command
    /// rather than as prose quoting one.
    private func runCommand(_ command: String, images: [ChatImage]) {
        let tabID = tab.id
        CommandModeRuns.shared.start(
            command,
            in: TabDirectoryStore.shared.directory(for: tab),
            tabID: tabID,
            taskID: task.id
        ) { runID, result in
            // Sent outright rather than queued, so the transcript takes over
            // telling the story and the chip has nothing left to say. Read
            // from the delivery, not from `isWorking` afterwards: sending
            // starts a turn, which would make every send look like a queue.
            if dispatch([.text(result.transcriptText)] + images.map { .image($0) }) != .queued {
                CommandModeRuns.shared.finish(runID, tabID: tabID)
            }
        }
    }

    /// A bare `/add-dir` opens the folder picker. A path that is not a
    /// folder goes back in the draft, to be corrected rather than retyped.
    private func addDirectory(_ path: String, typed text: String) {
        guard !path.isEmpty else {
            AddFolderPanel.present(for: tab)
            return
        }
        Task {
            guard await !AdditionalDirectoryStore.add([path], to: tab).isEmpty else { return }
            drafts.setDraft(text, forTab: tab.id)
            hasSendableText = true
            addDirectoryError = (message: "Not a folder: \(path)", draft: text)
        }
    }

    private func composerErrorRow(_ error: String, id: String) -> some View {
        HStack(spacing: Spacing.xxs) {
            Image(systemName: "exclamationmark.triangle")
                .font(typography.caption.font)
            Text(error)
                .font(typography.caption.font)
                .lineLimit(2)
                .truncationMode(.middle)
        }
        .foregroundStyle(colors.danger)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, dimensions.panelContentInset)
        .plumeID(id, value: error)
    }

    private func handleEffortCommand(_ text: String) -> Bool {
        guard !isCommandMode, attachedImages.isEmpty else { return false }
        let settings = ComposerSettings(session: headlessSession, tab: tab, defaults: .resolved(task: task))
        guard settings.runEffortCommand(text) else { return false }
        drafts.setDraft("", forTab: tab.id)
        hasSendableText = false
        return true
    }

    private func codexCommand(in text: String) -> CodexComposerCommand? {
        guard tab.provider == .codex, tab.transport == .headless, !isCommandMode else { return nil }
        return CodexComposerCommand.resolve(text, skills: CodexSkillStore.shared.catalog(in: skillDirectory))
    }

    private func handleCodexCommand(_ text: String) -> Bool {
        guard let command = codexCommand(in: text) else { return false }
        guard handOff == nil else {
            sideQuestionError = "Run this command in a Codex chat."
            return true
        }
        guard attachedImages.isEmpty else {
            sideQuestionError = "Remove the attachments to run this command."
            return true
        }
        guard !isRunningCodexCommand else { return true }
        let live = headlessSession as? CodexSession
        switch command {
        case .invalid(let reason):
            sideQuestionError = reason
        case .addDirectory(let path):
            if path.isEmpty {
                isRunningCodexCommand = true
                AddFolderPanel.present(for: tab) { added in
                    isRunningCodexCommand = false
                    if added, attachedImages.isEmpty { clearCodexDraft(text) }
                }
            } else {
                runCodexCommand(text) {
                    await AdditionalDirectoryStore.add([path], to: tab).isEmpty ? nil : "Not a folder: \(path)"
                }
            }
        case .remoteControl:
            guard let live, !live.hasExited, live.sessionID != nil else {
                sideQuestionError = "Reconnect this chat before using Remote Control."
                return true
            }
            let remote = live.effectiveRemoteControl
            runCodexCommand(text) {
                await remote.setEnabled(!remote.isAvailableForRemoteAccess)
                return remote.operationError ?? (live.hasExited ? "Codex disconnected." : nil)
            }
        case .compact:
            guard let live else {
                sideQuestionError = "Connect this chat before compacting."
                return true
            }
            runCodexCommand(text) { await live.compact() }
        case .sideQuestion(let question):
            guard let threadID = live?.sessionID ?? tab.agentSessionID, !threadID.isEmpty else {
                sideQuestionError = "Complete a turn in this chat before asking a side question."
                return true
            }
            let session: CodexSession?
            if let live, !live.hasExited {
                session = live
            } else if tab.agentSessionID == threadID {
                session = AgentLauncher.relaunchHeadless(
                    task: tab.task ?? task, tab: tab, requiresEmptyQueue: true
                ) as? CodexSession
            } else {
                session = nil
            }
            guard let session else {
                sideQuestionError = "Reconnect this chat before asking a side question."
                return true
            }
            runCodexCommand(text) {
                return await session.askSideQuestion(question, threadID: threadID)
            }
        }
        return true
    }

    private func runCodexCommand(_ text: String, operation: @escaping @MainActor () async -> String?) {
        isRunningCodexCommand = true
        Task {
            defer { isRunningCodexCommand = false }
            let error = await operation()
            guard drafts.draft(forTab: tab.id) == text, attachedImages.isEmpty else { return }
            if let error {
                sideQuestionError = error
            } else {
                clearCodexDraft(text)
            }
        }
    }

    private func clearCodexDraft(_ text: String) {
        guard drafts.draft(forTab: tab.id) == text else { return }
        drafts.setDraft("", forTab: tab.id)
        hasSendableText = false
        sideQuestionError = nil
    }

    /// The session a Plume command runs against. A side question needs a
    /// conversation to ask about, so it is never a chat's first message. On a
    /// tab with a conversation but no running process — every tab, after a
    /// relaunch — it resumes the conversation first, since the CLI answers
    /// from the one it has loaded.
    private func liveClaudeSession(for command: PlumeSlashCommand.Parsed) -> HeadlessSession? {
        let session = headlessSession as? HeadlessSession
        guard case .sideQuestion = command else { return session }
        guard hasConversation else { return nil }
        guard session?.hasExited ?? true else { return session }
        return AgentLauncher.relaunchHeadless(task: tab.task ?? task, tab: tab) as? HeadlessSession
    }

    /// Recorded once the CLI reports the session, so a chat whose first
    /// message has yet to reach it has none.
    private var hasConversation: Bool {
        guard let sessionID = tab.agentSessionID else { return false }
        return !sessionID.isEmpty
    }

    /// Sends `blocks` to whichever backend the tab has, launching one when
    /// it has none. Only a headless session can queue; the other two paths
    /// deliver outright. Nil when no session could be made, which puts the
    /// message back in the composer.
    @discardableResult
    private func dispatch(_ blocks: [UserContentBlock]) -> HeadlessSession.Delivery? {
        let text = blocks.plainText
        if let headlessSession, !headlessSession.hasExited {
            return headlessSession.submit(blocks: blocks)
        } else if headlessSession != nil {
            return AgentLauncher.relaunchHeadless(task: tab.task ?? task, tab: tab, returning: blocks)?
                .submit(blocks: blocks)
        } else if let session = SurfaceManager.shared.existingSession(for: tab.id) {
            session.submit(text: text)
        } else {
            onLaunch(text)
            AgentLauncher.launch(blocks: blocks, task: tab.task ?? task, tab: tab, resumeSessionID: tab.agentSessionID)
            if let launched = AgentSessionManager.shared.existingSession(for: tab.id) {
                return launched.hasExited ? .queued : .sent
            }
            return tab.transport == .headless ? nil : .sent
        }
        return .sent
    }
}

#Preview {
    ChatComposer(task: WorkTask(title: "Preview", orderIndex: 0), tab: TaskTab(kind: .agent, orderIndex: 0))
        .padding()
}


/// A faint icon for the composer mode, behind the text. It hangs from the
/// text area's top rather than the composer's, so an autocomplete panel
/// growing above never moves it.
private struct ComposerModeBackdrop: View {
    let task: WorkTask
    let tab: TaskTab
    let headlessSession: (any AgentSession)?
    let textAreaTop: CGFloat
    /// A concrete color with the alpha baked in: inside glass, `.primary`
    /// renders vibrant, and once clipped it ignores an `.opacity` modifier.
    let tint: Color

    var body: some View {
        let state = ComposerSettings(session: headlessSession, tab: tab, defaults: .resolved(task: task))
        let symbol = state.provider == .codex ? state.collaborationMode.symbol : state.permissionPreset?.symbol
        // An overlay, so the icon never grows the frame the caller clips to.
        Color.clear.overlay(alignment: .topTrailing) {
            if let symbol {
                Image(systemName: symbol)
                    .id(symbol)
                    .font(.system(size: 88))
                    .foregroundStyle(tint.opacity(0.07))
                    .padding(.top, textAreaTop)
                    .offset(x: 20, y: -34)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: symbol)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
