import SwiftUI

struct IssueActivityView: View {
    let detail: LinearBrowserDetail

    enum Entry: Identifiable {
        case activity(LinearBrowserActivity)
        case comment(LinearBrowserComment)

        var id: String {
            switch self {
            case .activity(let event): "event-" + event.id
            case .comment(let comment): "comment-" + comment.id
            }
        }

        var date: Date {
            switch self {
            case .activity(let event): event.createdAt
            case .comment(let comment): comment.createdAt
            }
        }

        static func timeline(_ activity: [LinearBrowserActivity], _ comments: [LinearBrowserComment]) -> [Entry] {
            (activity.map(Entry.activity) + comments.map(Entry.comment)).sorted { $0.date < $1.date }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.base) {
            Text("Activity").font(.title3.weight(.semibold))
            ForEach(Entry.timeline(detail.activity, detail.comments)) { entry in
                switch entry {
                case .activity(let event):
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                        avatar(event.author)
                        TimelineView(.everyMinute) { _ in
                            Text("\(Text(event.author).fontWeight(.medium)) \(event.action) · \(timestamp(entry.date))")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .plumeID("issues-activity", label: event.author, value: event.action)
                case .comment(let comment):
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        HStack(spacing: Spacing.xs) {
                            avatar(comment.author)
                            Text(comment.author).fontWeight(.medium)
                            TimelineView(.everyMinute) { _ in
                                timestamp(entry.date).foregroundStyle(.secondary)
                            }
                        }
                        IssueMarkdownView(source: comment.body)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Spacing.s)
                    .background(.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: CornerRadius.large))
                    .overlay(RoundedRectangle(cornerRadius: CornerRadius.large).strokeBorder(.primary.opacity(0.1)))
                    .plumeID("issues-comment", label: comment.author, value: comment.body)
                }
            }
        }
    }

    private func avatar(_ name: String) -> some View {
        Image(nsImage: IssuePropertyMenu.Icon.avatar(name))
            .alignmentGuide(.firstTextBaseline) { $0.height - 3 }
            .accessibilityHidden(true)
    }

    private func timestamp(_ date: Date) -> Text {
        Text(date.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))).font(.caption)
    }
}
