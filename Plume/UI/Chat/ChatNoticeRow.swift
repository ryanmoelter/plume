import SwiftUI

/// A transcript aside: an API error, a harness warning, a compaction
/// boundary. Compact and full-width — a thing that happened to the session
/// rather than a thing anyone said.
struct ChatNoticeRow: View, ThemedView {
    @Environment(\.theme) var theme

    let notice: ChatNotice

    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            VStack(alignment: .leading, spacing: Spacing.xxxs) {
                header
                if let subtitle = notice.subtitle {
                    Text(subtitle)
                        .font(typography.caption.mono)
                        .emphasis(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.leading, subtitleIndent)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if isExpanded, let detail = notice.detail {
                Text(detail)
                    .font(typography.caption.mono)
                    .emphasis(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, Spacing.s)
        .padding(.vertical, Spacing.xs)
        .background(tintFill, in: .rect(cornerRadius: CornerRadius.medium))
        .overlay {
            RoundedRectangle(cornerRadius: CornerRadius.medium)
                .strokeBorder(tintBorder, lineWidth: 1)
        }
        .listItemPadding(vertical: false)
        .plumeID(notice.kind == .moved ? AccessibilityID.chatDirectoryMove : AccessibilityID.chatNotice, value: notice.title)
    }

    @ViewBuilder
    private var header: some View {
        let label = HStack(spacing: Spacing.xxs) {
            Image(systemName: symbol)
                .imageScale(.small)
                .foregroundStyle(tintStyle)
            Text(notice.title)
                .foregroundStyle(
                    AnyShapeStyle.role(
                        colors.danger,
                        when: notice.kind == .error,
                        otherwise: .secondary
                    )
                )
                .frame(maxWidth: .infinity, alignment: .leading)
            if notice.detail != nil {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .imageScale(.small)
                    .emphasis(.secondary)
            }
        }
        .font(typography.caption.font)
        .multilineTextAlignment(.leading)

        if notice.detail == nil {
            label
        } else {
            Button { isExpanded.toggle() } label: { label.contentShape(.rect) }
                .buttonStyle(.plain)
        }
    }

    /// Lines the subtitle up under the title rather than the symbol.
    @ScaledMetric(relativeTo: .caption) private var subtitleIndent: CGFloat = 16

    /// Only error and warning carry a hue. An info or compaction notice is
    /// a boundary marker, so it takes the surface wash and the text hierarchy
    /// instead of a color no one needs to decode.
    private var roleTint: Color? {
        switch notice.kind {
        case .error: colors.danger
        case .warning: colors.warning
        case .info, .compaction, .moved: nil
        }
    }

    private var tintStyle: AnyShapeStyle {
        roleTint.map(AnyShapeStyle.init) ?? AnyShapeStyle(Emphasis.secondary.textHierarchy)
    }

    private var tintFill: Color {
        roleTint?.emphasized(.backgroundTint, in: colors)
            ?? colors.surfaceTint
    }

    private var tintBorder: Color {
        roleTint?.emphasized(.disabled, in: colors)
            ?? colors.divider
    }

    private var symbol: String {
        if let symbol = notice.symbol { return symbol }
        return switch notice.kind {
        case .error: "exclamationmark.triangle.fill"
        case .warning: "exclamationmark.circle"
        case .info: "info.circle"
        case .compaction: "arrow.down.right.and.arrow.up.left"
        case .moved: "folder"
        }
    }
}

#Preview {
    VStack(alignment: .leading, spacing: Spacing.s) {
        ChatNoticeRow(notice: ChatNotice(
            kind: .error,
            title: "API error",
            detail: "HTTP 401: Invalid authentication credentials"
        ))
        ChatNoticeRow(notice: ChatNotice(
            kind: .compaction,
            title: "Conversation compacted",
            detail: "manual compaction · 185k → 9k tokens"
        ))
        ChatNoticeRow(notice: ChatNotice(kind: .warning, title: "Your worktree no longer exists.", detail: nil))
    }
    .padding()
    .frame(width: 480)
}
