import SwiftUI

/// A pull request's description, timeline, reviewers and checks.
struct PullRequestOverview: View {
    let reviewing: any PullRequestReviewing

    var body: some View {
        ScrollView {
            if let detail = reviewing.detail {
                VStack(alignment: .leading, spacing: 12) {
                    Text(detail.title)
                        .font(.title2.weight(.semibold))
                    Text(detail.body)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }
        }
    }
}

#Preview {
    PullRequestOverview(reviewing: FixturePullRequestReviewing())
        .frame(width: 600, height: 400)
}
