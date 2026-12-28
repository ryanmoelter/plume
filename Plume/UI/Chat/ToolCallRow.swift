import SwiftUI

/// One tool call, collapsed to a glyph plus `ToolCall.summary` by default.
/// Expanding shows the raw input and result, bounded so a huge result scrolls
/// in place instead of growing the page.
struct ToolCallRow: View, ThemedView {
    @Environment(\.theme) var theme

    let call: ToolCall
    /// Whether the agent is still waiting on this call, passed down so a
    /// pending plan or question reads as live.
    var isPending: Bool = false
    /// Opens the plan panel from a plan row. Nil where there is no panel to
    /// open, as inside a subagent's own transcript, or where there is no
    /// plan to show.
    var onOpenPlan: (() -> Void)? = nil

    @Environment(\.chatSubagentOpener) private var subagentOpener
    @Environment(\.chatProposalBoard) private var proposalBoard
    @Environment(\.chatLinkTabID) private var linkTabID

    @State private var expanded = false
    @State private var isHoveringArtifact = false

    var body: some View {
        if let interactive = call.interactive {
            InteractiveToolRow(
                payload: interactive,
                isPending: isPending,
                resultText: call.result,
                didFail: call.didFail,
                openPlan: onOpenPlan
            )
        } else if let artifactURL = call.artifactURL {
            artifactButton(artifactURL)
        } else if let sent = call.sentFiles, !call.didFail {
            SentFilesView(sent: sent)
        } else if let proposalBoard,
                  let offer = ChildSessionOfferCard.card(for: call, chatTabID: proposalBoard.tabID, terms: proposalBoard.terms) {
            offer
        } else if let proposalBoard, let proposalID = ChildSessionFormats.proposalID(of: call) {
            ChildSessionProposalCard(
                proposalID: proposalID,
                board: proposalBoard,
                proposedSubagent: call.proposesSubagent,
                fallback: { ChildSessionFormats.proposalFallback(of: call) }
            )
        } else if let subagentOpener, let runID = call.workflowLaunch?.runID,
                  let run = subagentOpener.workflowRun(forRunID: runID) {
            WorkflowRunRow(run: run, opener: subagentOpener)
        } else if let subagentOpener, let subagent = spawnedSubagent(opener: subagentOpener) {
            SubagentRow(
                subagent: subagent,
                tabID: subagentOpener.tabID,
                controlID: AccessibilityID.toolCallSubagentRow
            ) { subagentOpener.open(subagent) }
                // The hover wash hangs into the gutter, so the badge lines up
                // with the glyphs of the tool rows around it.
                .padding(.horizontal, -SubagentRow.Columns.washInset)
                .listItemPadding(vertical: false)
        } else {
            collapsibleBody
        }
    }

    /// The subagent this call spawned, once its transcript exists.
    private func spawnedSubagent(opener: ChatSubagentOpener) -> SubagentTranscript? {
        if PlumeMCPTool.startSession.matches(call.name), !call.didFail, let result = call.result,
           let started = ChildSessionFormats.startedSession(in: result) {
            return opener.plumeSubagent(sessionID: started.sessionID)
        }
        guard ChatSubagentOpener.spawnToolNames.contains(call.name) else { return nil }
        return opener.subagent(forToolUseID: call.id)
    }

    private var collapsibleBody: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                if let shell = shellTranscript {
                    ShellCommandRow(
                        shell: shell,
                        bleeds: false,
                        maxHeight: ChatPieceMetrics.maxDisclosedHeight
                    )
                } else {
                    if !call.input.isEmpty {
                        inputBody
                    }
                    if let result = call.result, !result.isEmpty {
                        resultBody(result)
                    }
                }
                ForEach(call.resultImages.indices, id: \.self) { index in
                    ChatImageView(image: call.resultImages[index])
                }
            }
            .padding(.top, Spacing.xxs)
        } label: {
            VStack(alignment: .leading, spacing: Spacing.xxxs) {
                HStack(spacing: Spacing.xxs) {
                    HStack(alignment: .firstTextBaseline, spacing: Self.iconSpacing) {
                        icon.frame(width: Self.iconWidth)
                        Text(summaryText)
                    }
                    .lineLimit(1)
                    .truncationMode(.tail)
                    if isAwaitingResult {
                        WorkingEllipsis(color: colors.activity)
                            .fixedSize()
                    }
                }
                if let specifics = specificsLine {
                    Text(specifics)
                        .font(call.summary.specificsStyle == .code ? typography.caption.mono : typography.caption.font)
                        .emphasis(.subtle)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.leading, Self.iconWidth + Self.iconSpacing)
                }
                if call.isBlockedByAutoMode {
                    AutoModeBlockedTag(toolUseID: call.id)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .font(typography.caption.font)
            .emphasis(.secondary)
        }
        .disclosureGroupStyle(FirstLineChevronStyle(
            controlID: AccessibilityID.toolCallRow,
            key: call.id,
            accessibilityLabel: summaryText,
            accessibilityHint: "Shows or hides the call's input and result"
        ))
        .listItemPadding(vertical: false)
    }

    /// The description alone, or for a tool with none, its name and the detail
    /// it carries in whichever face suits it.
    private var summaryText: AttributedString {
        if let description = call.summary.description {
            var text = AttributedString(description)
            if call.summary.descriptionStyle == .code { text.font = typography.caption.mono }
            return text
        }
        var text = AttributedString(call.summary.name)
        guard let detail = call.summary.detail else { return text }
        text.append(AttributedString(": "))
        var tail = AttributedString(detail)
        if call.summary.detailStyle == .code {
            tail.font = typography.caption.mono
        }
        text.append(tail)
        return text
    }

    /// The specifics under the description. The
    /// expanded body repeats them, except a multi-file change, whose diff
    /// carries no single path.
    private var specificsLine: String? {
        guard call.summary.description != nil,
              !expanded || !expandedBodyRepeatsSpecifics else { return nil }
        return call.summary.specifics
    }

    private var expandedBodyRepeatsSpecifics: Bool {
        if case .diff(let diff) = call.input { return diff.path != nil }
        return true
    }

    static let iconWidth: CGFloat = 16
    static let iconSpacing: CGFloat = Spacing.xxs

    /// Whether the call has been sent and nothing has come back, which the
    /// collapsed line says with a working indicator so a slow command reads
    /// as running rather than as finished with no output.
    private var isAwaitingResult: Bool {
        call.result == nil && call.resultImages.isEmpty
    }

    /// A `Bash` call as the command and output pair the chat already draws
    /// for a `!` command, so the same shell run reads the same whether the
    /// user or the agent started it. Nil for every other tool, and for a
    /// `Bash` call carrying neither half.
    private var shellTranscript: ShellTranscript? {
        guard call.name == "Bash", case .code(_, let command) = call.input else { return nil }
        let output = call.result.flatMap { $0.isEmpty ? nil : $0 }
        let shell = ShellTranscript(
            command: command.isEmpty ? nil : command,
            output: output,
            // The call reports its own failure, which beats guessing from
            // stderr the way a parsed `!` line has to.
            didFail: call.didFail
        )
        return shell.isEmpty ? nil : shell
    }

    @ViewBuilder
    private var inputBody: some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            fieldLabel(inputTitle)
            switch call.input {
            case .diff(let diff):
                FileDiffView(diff: diff)
            case .code(let language, let text):
                ScrollView {
                    MarkdownView(blocks: [.codeBlock(language: language, code: text)])
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: ChatPieceMetrics.maxDisclosedHeight)
            case .json(let text):
                ScrollView {
                    Text(text)
                        .font(typography.caption.mono)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: ChatPieceMetrics.maxDisclosedHeight)
                .background(colors.surfaceTint, in: .rect(cornerRadius: CornerRadius.medium))
                .padding(Spacing.xs)
            }
        }
    }

    private var inputTitle: String {
        switch call.input {
        case .diff: "Change"
        case .code, .json: "Input"
        }
    }

    /// What came back, drawn unlike the input above it: outlined and secondary
    /// rather than filled, so an input and its result never read as one pair
    /// of matching blocks.
    private func resultBody(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            fieldLabel("Result")
            ScrollView {
                Text(text)
                    .font(typography.caption.mono)
                    .emphasis(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Spacing.xs)
            }
            .frame(maxHeight: ChatPieceMetrics.maxDisclosedHeight)
            .overlay {
                RoundedRectangle(cornerRadius: CornerRadius.medium)
                    .strokeBorder(colors.divider, lineWidth: 1)
            }
        }
    }

    private func fieldLabel(_ title: String) -> some View {
        Text(title)
            .font(typography.caption.font)
            .emphasis(.subtle)
    }

    /// An artifact the call published or worked on, drawn as a button that
    /// opens it, since opening it is the reason to look at the row at all.
    private func artifactButton(_ url: URL) -> some View {
        Button {
            ChatLinkOpener.open(.web(url), besideTab: linkTabID)
        } label: {
            HStack(spacing: Spacing.xs) {
                Image(systemName: ArtifactSymbol.filled)
                    .emphasis(.secondary)
                Text(call.artifact?.title ?? "Untitled artifact")
                    .lineLimit(1)
                    .truncationMode(.tail)
                LinkOpenIcon(isFilled: true, opensInPlume: ChatLinkOpener.opensInWebTab(url))
            }
            .font(typography.body.font)
            .padding(.horizontal, Spacing.s)
            .padding(.vertical, Spacing.xs)
            .background(isHoveringArtifact ? colors.surfaceTint : .clear, in: .rect(cornerRadius: CornerRadius.medium))
            .overlay {
                RoundedRectangle(cornerRadius: CornerRadius.medium)
                    .strokeBorder(colors.divider, lineWidth: 1)
            }
            .contentShape(.rect(cornerRadius: CornerRadius.medium))
        }
        .buttonStyle(.plain)
        .plumeHover { isHoveringArtifact = $0 }
        .help(url.absoluteString)
        .plumeID(AccessibilityID.toolCallArtifactLink, label: call.id, value: url.absoluteString) {
            ChatLinkOpener.open(.web(url), besideTab: linkTabID)
        }
        // Doubles the gap of a run, so the button stands apart from the
        // calls around it.
        .padding(.vertical, dimensions.toolCallSpacing)
        .frame(maxWidth: .infinity, alignment: .leading)
        .listItemPadding(vertical: false)
    }

    private var icon: some View {
        Image(systemName: call.artifact != nil ? ArtifactSymbol.outline : glyph)
    }

    private var glyph: String {
        switch call.name {
        case "Bash": "terminal"
        case "Read": "doc.text"
        case "Write", "Edit": "pencil"
        case "Grep", "Glob": "magnifyingglass"
        case "Agent", WorkflowLaunch.toolName: StatusSymbol.subagents.name
        case "Skill": "sparkles"
        case "WebFetch", "WebSearch": "globe"
        default: "wrench.and.screwdriver"
        }
    }
}

/// A disclosure whose chevron sits on the label's first line, so a label
/// with a second line beneath it keeps the chevron beside the icon.
struct FirstLineChevronStyle: DisclosureGroupStyle {
    let controlID: String
    let key: String
    let accessibilityLabel: AttributedString
    let accessibilityHint: String

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                configuration.isExpanded.toggle()
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.xxs) {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(configuration.isExpanded ? 90 : 0))
                        .animation(.easeOut(duration: 0.2), value: configuration.isExpanded)
                        .frame(width: 12)
                    configuration.label
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(accessibilityLabel))
            .accessibilityValue(configuration.isExpanded ? "expanded" : "collapsed")
            .accessibilityHint(accessibilityHint)
            .accessibilityAddTraits(.isButton)
            .plumeID(
                controlID,
                label: key,
                value: configuration.isExpanded ? "expanded" : "collapsed",
                invoke: { configuration.isExpanded.toggle() }
            )
            if configuration.isExpanded {
                configuration.content
                    .padding(.leading, Spacing.base)
            }
        }
    }
}

#Preview("Tool descriptions") {
    let call = ToolCall(
        id: "d1",
        name: "Bash",
        summary: ToolCallSummary(
            name: "Bash", detail: "xcodebuild -scheme Plume -destination 'platform=macOS' test -only-testing:PlumeTests",
            description: "Run the unit tests",
            specifics: "xcodebuild -scheme Plume -destination 'platform=macOS' test -only-testing:PlumeTests"
        ),
        input: .code(language: "sh", text: "xcodebuild -scheme Plume test"),
        result: "Test run passed"
    )
    return VStack(alignment: .leading, spacing: Spacing.base) {
        ToolCallRow(call: call)
    }
    .padding()
}

#Preview {
    VStack(alignment: .leading, spacing: Spacing.base) {
        ToolCallRow(call: ToolCall(
            id: "1",
            name: "Bash",
            summary: ToolCallSummary(name: "Bash", detail: "ls -la"),
            input: .code(language: "sh", text: "ls -la"),
            result: "total 0\ndrwxr-xr-x  2 user  staff  64 Jan  1 00:00 ."
        ))
        ToolCallRow(call: ToolCall(
            id: "2",
            name: "Read",
            summary: ToolCallSummary(name: "Read", detail: "CLAUDE.md"),
            input: .json("{\"file_path\":\"/Users/me/Plume/CLAUDE.md\"}"),
            result: nil
        ))
        ToolCallRow(call: ToolCall(
            id: "4",
            name: "Artifact",
            summary: ToolCallSummary(name: "Artifact", detail: "Release notes", detailStyle: .prose),
            input: .json("{\"file_path\":\"notes.html\",\"title\":\"Release notes\"}"),
            result: "Published https://claude.ai/code/artifact/0b6f9a1e-2f4c-4d1a-9c55-3e8a7d2b1f00",
            artifact: ArtifactToolCall(name: "Artifact", input: ["file_path": .string("notes.html")])
        ))
        ToolCallRow(
            call: ToolCall(
                id: "3",
                name: "AskUserQuestion",
                summary: ToolCallSummary(name: "AskUserQuestion"),
                input: .json("{}"),
                interactive: .questions([
                    .init(
                        header: "Scope",
                        question: "How much should this cover?",
                        multiSelect: false,
                        options: [
                            .init(label: "Just the parser", description: "Smallest reviewable slice"),
                            .init(label: "Everything", description: "All five roadmap items"),
                        ]
                    )
                ]),
                result: nil
            ),
            isPending: true
        )
    }
    .padding()
}
