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

extension View {
    /// `stackWatch(directory:fetchesPullRequests:)` for each of `directories`.
    func stackWatches(directories: [String], fetchesPullRequests: Bool) -> some View {
        modifier(StackWatches(wanted: directories, fetchesPullRequests: fetchesPullRequests))
    }
}

private struct StackWatches: ViewModifier {
    let wanted: [String]
    let fetchesPullRequests: Bool

    @State private var watched: Set<String> = []

    private var gitStates: [String: GitState?] {
        wanted.reduce(into: [:]) { $0[$1] = GitStateStore.shared.state(for: $1) }
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: gitStates, initial: true) { old, states in
                let directories = Set(states.keys)
                for directory in watched.subtracting(directories) { StackStore.shared.release(directory) }
                for directory in directories.subtracting(watched) {
                    StackStore.shared.watch(directory, fetchesPullRequests: fetchesPullRequests)
                }
                for directory in directories.intersection(watched) {
                    let before = old[directory] ?? nil
                    let after = states[directory] ?? nil
                    guard before != after else { continue }
                    if before != nil {
                        StackStore.shared.gitStateDidChange(for: directory)
                    } else if after != nil {
                        StackStore.shared.gitStateAppeared(for: directory)
                    }
                }
                watched = directories
            }
            .onChange(of: fetchesPullRequests) { _, fetches in
                for directory in watched { StackStore.shared.setFetchesPullRequests(fetches, for: directory) }
            }
            .onDisappear {
                for directory in watched { StackStore.shared.release(directory) }
                watched = []
            }
    }
}
