import SwiftUI

extension View {
    /// Holds a `StackStore` watch on `directory` for as long as the view is
    /// mounted, refreshing it whenever `GitStateStore` publishes a change.
    /// The caller must hold the git watch itself.
    func stackWatch(directory: String?, fetchesPullRequests: Bool) -> some View {
        modifier(StackWatch(wanted: directory, fetchesPullRequests: fetchesPullRequests))
    }
}

private struct StackWatch: ViewModifier {
    let wanted: String?
    let fetchesPullRequests: Bool

    @State private var watched: String?

    private struct Key: Equatable {
        let directory: String?
        let gitState: GitState?
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: Key(directory: wanted, gitState: GitStateStore.shared.state(for: wanted)), initial: true) { old, key in
                if key.directory != watched {
                    if let watched { StackStore.shared.release(watched) }
                    if let directory = key.directory {
                        StackStore.shared.watch(directory, fetchesPullRequests: fetchesPullRequests)
                    }
                    watched = key.directory
                } else if let directory = key.directory {
                    if old.gitState != nil {
                        StackStore.shared.gitStateDidChange(for: directory)
                    } else if key.gitState != nil {
                        StackStore.shared.gitStateAppeared(for: directory)
                    }
                }
            }
            .onChange(of: fetchesPullRequests) { _, fetches in
                if let watched { StackStore.shared.setFetchesPullRequests(fetches, for: watched) }
            }
            .onDisappear {
                if let watched { StackStore.shared.release(watched) }
                watched = nil
            }
    }
}
