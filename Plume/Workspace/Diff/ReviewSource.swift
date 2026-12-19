import Foundation

/// What one review shows: a folder's repository, over a range.
nonisolated struct ReviewSource: Hashable, Sendable {
    enum Range: Hashable, Sendable {
        /// The working tree against the reader's chosen base, followed live.
        case workingTree
        /// Two fixed commits. Nothing on disk changes what this shows, so it
        /// never watches the folder and lists again only when asked.
        case commits(base: String, head: String)
    }

    let directory: String
    let range: Range

    init(directory: String, range: Range = .workingTree) {
        self.directory = directory
        self.range = range
    }

    static func workingTree(_ directory: String) -> ReviewSource {
        ReviewSource(directory: directory)
    }

    var isFixed: Bool {
        if case .commits = range { return true }
        return false
    }

    var diffRange: DiffRange? {
        switch range {
        case .workingTree: nil
        case .commits(let base, let head): .commits(base: base, head: head)
        }
    }
}
