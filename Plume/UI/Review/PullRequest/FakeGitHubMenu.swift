#if DEBUG
import SwiftUI

/// The fake GitHub backend's knobs, in a pull request tab's ⋯ menu. Shows
/// nothing for a real pull request.
struct FakeGitHubMenuSection: View {
    let reviewing: any PullRequestReviewing

    var body: some View {
        if let fake = reviewing as? FakePullRequestReviewing {
            Divider()
            Section("Fake GitHub") {
                Button("Push New Commits", action: fake.pushNewCommits)
                    .disabled(!fake.canPush)
                Button("Incoming Comment", action: fake.queueIncomingComment)
                Button("Incoming Review", action: fake.queueIncomingReview)
                Button("Fail Next Write", action: fake.failNextWrite)
            }
        }
    }
}

extension View {
    func fakeGitHubMenuItems(_ reviewing: any PullRequestReviewing) -> some View {
        let fake = reviewing as? FakePullRequestReviewing
        return self
            .plumeMenuItem(AccessibilityID.prFakePush, isPresent: fake != nil, isEnabled: fake?.canPush ?? false) { fake?.pushNewCommits() }
            .plumeMenuItem(AccessibilityID.prFakeIncomingComment, isPresent: fake != nil) { fake?.queueIncomingComment() }
            .plumeMenuItem(AccessibilityID.prFakeIncomingReview, isPresent: fake != nil) { fake?.queueIncomingReview() }
            .plumeMenuItem(AccessibilityID.prFakeFailNextWrite, isPresent: fake != nil) { fake?.failNextWrite() }
    }
}
#endif
