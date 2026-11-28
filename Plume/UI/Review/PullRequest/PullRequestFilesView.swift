import SwiftUI

/// Every file a pull request changes, as one diff document.
struct PullRequestFilesView: View {
    let reviewing: any PullRequestReviewing
    /// The task folder, which may hold a checkout of the repository.
    let directory: String?

    var body: some View {
        ContentUnavailableView("Files", systemImage: "doc.on.doc")
    }
}
