import AppKit
import SwiftUI

/// A person's avatar in a circle, or a bot's in a rounded square, with their
/// initial while the image loads or when there is none.
struct AvatarView: View, ThemedView {
    @Environment(\.theme) var theme

    let actor: PullRequestDetail.Actor?
    var size: CGFloat = 20

    private var shape: AnyShape {
        actor?.isBot == true ? AnyShape(RoundedRectangle(cornerRadius: size * 0.25)) : AnyShape(Circle())
    }

    var body: some View {
        Group {
            if let url = actor?.avatarURL {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else {
                        monogram
                    }
                }
            } else {
                monogram
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .overlay(shape.stroke(colors.divider, lineWidth: 0.5))
        .help(actor?.name.map { "\($0) (\(actor?.login ?? ""))" } ?? actor?.login ?? "ghost")
        .accessibilityHidden(true)
    }

    private var monogram: some View {
        ZStack {
            colors.surface(.divider)
            Text(String((actor?.login ?? "?").prefix(1)).uppercased())
                .font(.system(size: size * 0.5, weight: .semibold))
                .emphasis(.secondary)
        }
    }
}

/// A label as GitHub draws it in dark mode: its color as a faint fill and a
/// hairline, with text in its hue made legible.
struct LabelPill: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.colorScheme) private var colorScheme

    let label: PullRequestDetail.Label

    var body: some View {
        let isDark = colorScheme == .dark
        let rgb = HexRGB(hex: label.colorHex) ?? HexRGB(red: 0.5, green: 0.5, blue: 0.5)
        let text = LabelPillStyle.textColor(for: rgb, background: colors.backgroundRGB, isDark: isDark)
        Text(label.name)
            .font(typography.caption.medium)
            .lineLimit(1)
            .foregroundStyle(Color(text))
            .padding(.horizontal, Spacing.xs)
            .padding(.vertical, Spacing.xxxs)
            .background(Color(rgb).opacity(LabelPillStyle.fillOpacity(isDark: isDark)), in: Capsule())
            .overlay(Capsule().strokeBorder(Color(rgb).opacity(LabelPillStyle.borderOpacity(isDark: isDark)), lineWidth: 1))
            .help(label.description ?? label.name)
            .plumeID(AccessibilityID.prLabelPill, label: label.name)
    }
}

/// Lays subviews left to right, wrapping onto new lines.
struct FlowLayout: Layout {
    var spacing: CGFloat = Spacing.xxs
    var lineSpacing: CGFloat = Spacing.xxs
    /// Centers each item on its line; otherwise items hang from the line's top.
    var centersLines = true

    private func lines(_ subviews: Subviews, maxWidth: CGFloat) -> [[(index: Int, size: CGSize)]] {
        var lines: [[(index: Int, size: CGSize)]] = [[]]
        var width: CGFloat = 0
        for (index, subview) in subviews.enumerated() {
            var size = subview.sizeThatFits(.unspecified)
            if size.width > maxWidth { size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil)) }
            let needed = lines[lines.count - 1].isEmpty ? size.width : width + spacing + size.width
            if needed > maxWidth, !lines[lines.count - 1].isEmpty {
                lines.append([])
                width = size.width
            } else {
                width = needed
            }
            lines[lines.count - 1].append((index, size))
        }
        return lines.filter { !$0.isEmpty }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let lines = lines(subviews, maxWidth: proposal.width ?? .infinity)
        let widths = lines.map { line in line.map(\.size.width).reduce(0, +) + spacing * CGFloat(max(line.count - 1, 0)) }
        let heights = lines.map { line in line.map(\.size.height).max() ?? 0 }
        let height = heights.reduce(0, +) + lineSpacing * CGFloat(max(lines.count - 1, 0))
        return CGSize(width: widths.max() ?? 0, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for line in lines(subviews, maxWidth: bounds.width) {
            let height = line.map(\.size.height).max() ?? 0
            var x = bounds.minX
            for (index, size) in line {
                subviews[index].place(
                    at: CGPoint(x: x, y: centersLines ? y + (height - size.height) / 2 : y),
                    proposal: ProposedViewSize(size)
                )
                x += size.width + spacing
            }
            y += height + lineSpacing
        }
    }
}

/// Where a failed write's message goes: the Overview's banner, when the view
/// sits inside one.
struct PullRequestFailureReporter {
    let report: @MainActor (String) -> Void
}

extension EnvironmentValues {
    @Entry var pullRequestFailureReporter: PullRequestFailureReporter?
}

extension PullRequestGlyph.Tint {
    func color(for colorScheme: ColorScheme) -> AnyShapeStyle {
        switch self {
        case .success: AnyShapeStyle(ChatRole.success(for: colorScheme))
        case .danger, .conflict: AnyShapeStyle(ChatRole.danger(for: colorScheme))
        case .attention: AnyShapeStyle(ChatRole.warning(for: colorScheme))
        case .merged: AnyShapeStyle(ChatRole.merged(for: colorScheme))
        case .neutral: AnyShapeStyle(Emphasis.secondary.textHierarchy)
        }
    }
}

extension MergeBoxState.Tone {
    var glyphTint: PullRequestGlyph.Tint {
        switch self {
        case .success: .success
        case .warning: .attention
        case .danger: .danger
        case .neutral: .neutral
        }
    }

    var symbol: String {
        switch self {
        case .success: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .danger: "xmark.circle.fill"
        case .neutral: "circle.dotted"
        }
    }
}

/// A relative time that shows the absolute one on hover. Formatted when the
/// view renders, so it never ticks.
struct RelativeTimeText: View {
    let date: Date

    var body: some View {
        Text(date.formatted(.relative(presentation: .named)))
            .help(date.formatted(date: .abbreviated, time: .shortened))
    }
}

/// The surface every Overview card sits on.
struct PullRequestCardBackground: ViewModifier, ThemedView {
    @Environment(\.theme) var theme

    func body(content: Content) -> some View {
        content
            .background(colors.surface(.backgroundTint).opacity(0.5), in: .rect(cornerRadius: CornerRadius.medium))
            .overlay(RoundedRectangle(cornerRadius: CornerRadius.medium).strokeBorder(colors.divider, lineWidth: 1))
    }
}

extension View {
    func pullRequestCard() -> some View { modifier(PullRequestCardBackground()) }
}

/// Avatar, login, a phrase and the time, the header of every comment.
struct PullRequestAuthorLine: View, ThemedView {
    @Environment(\.theme) var theme

    let author: PullRequestDetail.Actor?
    var phrase: String?
    let date: Date?
    var avatarSize: CGFloat = 20

    var body: some View {
        HStack(spacing: Spacing.xs) {
            HStack(spacing: Spacing.xxs) {
                AvatarView(actor: author, size: avatarSize)
                Text(author?.login ?? "ghost")
                    .font(typography.caption.semibold)
                    .emphasis(.primary)
            }
            if author?.isBot == true {
                Text("bot")
                    .font(typography.caption.font)
                    .emphasis(.subtle)
                    .padding(.horizontal, Spacing.xxs)
                    .overlay(Capsule().strokeBorder(colors.divider))
            }
            if let phrase {
                Text(phrase)
                    .font(typography.caption.font)
                    .emphasis(.secondary)
            }
            if let date {
                RelativeTimeText(date: date)
                    .font(typography.caption.font)
                    .emphasis(.subtle)
            }
        }
        .lineLimit(1)
    }
}

/// One comment: its author line and markdown body. A minimized comment
/// folds to its author line until expanded.
struct PullRequestCommentBody: View, ThemedView {
    @Environment(\.theme) var theme

    let comment: PullRequestDetail.Comment
    var avatarSize: CGFloat = 20

    @State private var showsMinimized = false

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(spacing: Spacing.xs) {
                PullRequestAuthorLine(author: comment.author, date: comment.createdAt, avatarSize: avatarSize)
                if comment.isMinimized {
                    Button(showsMinimized ? "Hide" : "Show hidden comment") { showsMinimized.toggle() }
                        .buttonStyle(.link)
                        .font(typography.caption.font)
                }
                Spacer(minLength: 0)
                if let url = comment.url {
                    Button {
                        NSWorkspace.shared.open(url)
                    } label: {
                        Image(systemName: "arrow.up.right.square")
                    }
                    .buttonStyle(.borderless)
                    .emphasis(.subtle)
                    .help("Open on GitHub")
                }
            }
            if !comment.isMinimized || showsMinimized {
                MarkdownView(comment.body.isEmpty ? "_No content._" : comment.body)
                    .fixedSize(horizontal: false, vertical: true)
                    .environment(\.markdownSourceTrust, .forge)
            }
        }
    }
}

/// Runs a write with in-flight state, sending its failure to the banner.
@MainActor
func performPullRequestWrite(
    isWorking: Binding<Bool>,
    reporter: PullRequestFailureReporter?,
    onFailure: ((String) -> Void)? = nil,
    _ write: @escaping @MainActor () async throws -> Void,
    onSuccess: @escaping @MainActor () -> Void = {}
) {
    guard !isWorking.wrappedValue else { return }
    isWorking.wrappedValue = true
    Task { @MainActor in
        defer { isWorking.wrappedValue = false }
        do {
            try await write()
            onSuccess()
        } catch {
            let message = error.localizedDescription
            reporter?.report(message)
            onFailure?(message)
        }
    }
}
