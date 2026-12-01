import Foundation
import os

/// A pull request's diff from a local clone of its repository, read without
/// a checkout: the head is fetched into `refs/plume/pr/<n>/head`, and no
/// branch or working tree changes.
///
/// Every call blocks on `git`, so run it off the main actor.
nonisolated enum PullRequestCheckout {
    struct Clone: Equatable, Sendable {
        /// The working tree's top level.
        let directory: String
        let remote: String
    }

    struct Failure: LocalizedError, Equatable {
        let message: String
        var errorDescription: String? { message }
    }

    static let fetchTimeout: Duration = .seconds(60)

    /// Keeps a credential helper or a terminal prompt from waiting on a
    /// reader who can't answer.
    static let environment = [
        "GIT_TERMINAL_PROMPT": "0",
        "GCM_INTERACTIVE": "never",
        "GIT_ASKPASS": "/usr/bin/false",
        "SSH_ASKPASS_REQUIRE": "never",
    ]

    // MARK: Matching remotes

    /// `owner/repo`, lowercased, from an https, ssh or scp-style GitHub URL.
    static func repositorySlug(fromRemoteURL url: String) -> String? {
        guard ForgeKind.sniffing(originURL: url) == .github else { return nil }
        var path = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = path.range(of: "://") {
            path = String(path[range.upperBound...])
            guard let slash = path.firstIndex(of: "/") else { return nil }
            path = String(path[path.index(after: slash)...])
        } else if let colon = path.firstIndex(of: ":") {
            path = String(path[path.index(after: colon)...])
        } else {
            return nil
        }
        while path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix(".git") { path.removeLast(4) }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count == 2 else { return nil }
        return "\(parts[0])/\(parts[1])".lowercased()
    }

    static func remote(_ url: String, matches reference: PullRequestReference) -> Bool {
        repositorySlug(fromRemoteURL: url) == "\(reference.owner)/\(reference.repo)"
    }

    /// The remote that names `reference`'s repository, `origin` first.
    static func matchingRemote(in remotes: [(name: String, url: String)], for reference: PullRequestReference) -> String? {
        let matching = remotes.filter { remote($0.url, matches: reference) }.map(\.name)
        return matching.contains("origin") ? "origin" : matching.first
    }

    // MARK: Finding a clone

    #if DEBUG
    private enum FakeClone: Sendable {
        case clone(Clone)
        case absent
    }

    private static let fakeClones = OSAllocatedUnfairLock<[PullRequestReference: FakeClone]>(initialState: [:])

    /// Answers `locateClone` for `reference` without looking at any folder.
    /// The fake GitHub backend's repository already holds every commit its
    /// pull request names, so `source` then fetches nothing.
    static func useFakeClone(_ clone: Clone?, for reference: PullRequestReference) {
        fakeClones.withLock { $0[reference] = clone.map(FakeClone.clone) ?? .absent }
    }
    #endif

    /// The first of `candidates` that is a working tree with a remote for
    /// `reference`'s repository. Folders outside git, and duplicates, are
    /// skipped.
    static func locateClone(for reference: PullRequestReference, candidates: [String]) -> Clone? {
        #if DEBUG
        switch fakeClones.withLock({ $0[reference] }) {
        case .clone(let clone)?: return clone
        case .absent?: return nil
        case nil: break
        }
        #endif
        var seen = Set<String>()
        for candidate in candidates {
            guard let root = try? GitRunner.run(["rev-parse", "--show-toplevel"], in: candidate),
                  !root.isEmpty, seen.insert(root).inserted,
                  let remote = matchingRemote(in: remotes(in: root), for: reference)
            else { continue }
            return Clone(directory: root, remote: remote)
        }
        return nil
    }

    static func remotes(in directory: String) -> [(name: String, url: String)] {
        guard let output = try? GitRunner.run(
            ["config", "--get-regexp", #"^remote\..*\.url$"#], in: directory, successStatuses: [0, 1]
        ) else { return [] }
        return output.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2 else { return nil }
            let key = parts[0].dropFirst("remote.".count).dropLast(".url".count)
            return (String(key), String(parts[1]))
        }
    }

    // MARK: Preparing the diff

    static func headRef(for number: Int) -> String { "refs/plume/pr/\(number)/head" }
    static func baseRef(for number: Int) -> String { "refs/plume/pr/\(number)/base" }

    /// A full SHA-1 or SHA-256 object name. GitHub supplies the oids passed
    /// to git, so anything else, an option among them, never reaches it.
    static func isObjectID(_ oid: String) -> Bool {
        (oid.count == 40 || oid.count == 64) && oid.allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    /// A branch name that `refs/heads/<name>` turns into one source ref.
    static func isFetchableBranch(_ name: String) -> Bool {
        !name.isEmpty && !name.contains { ":*^~?[\\ ".contains($0) || $0.isNewline }
    }

    /// The pull request's merge base to its head, fetching only what the
    /// clone lacks.
    static func source(
        number: Int,
        baseRefName: String,
        baseOid: String,
        headOid: String,
        in clone: Clone,
        timeout: Duration = fetchTimeout
    ) throws -> ReviewSource {
        let directory = clone.directory
        guard isObjectID(baseOid), isObjectID(headOid) else {
            throw Failure(message: "GitHub named a commit that isn't an object id.")
        }
        if !hasCommit(headOid, in: directory) {
            try fetch(["+refs/pull/\(number)/head:\(headRef(for: number))"], from: clone, timeout: timeout)
            guard hasCommit(headOid, in: directory) else {
                throw Failure(message: "\(clone.remote) doesn't have the pull request's head (\(headOid.prefix(8))) yet. Try again in a moment.")
            }
        }
        if !hasCommit(baseOid, in: directory) {
            // Fails once the base branch is renamed or deleted; the fetch by
            // oid still finds the commit.
            if isFetchableBranch(baseRefName) {
                try? fetch(["+refs/heads/\(baseRefName):\(baseRef(for: number))"], from: clone, timeout: timeout)
            }
            if !hasCommit(baseOid, in: directory) { try fetch([baseOid], from: clone, timeout: timeout) }
            guard hasCommit(baseOid, in: directory) else {
                throw Failure(message: "Couldn't find the base commit \(baseOid.prefix(8)) on \(clone.remote).")
            }
        }
        let mergeBase: String
        do {
            mergeBase = try GitRunner.run(["merge-base", baseOid, headOid], in: directory, environment: environment)
        } catch {
            throw Failure(message: "The head and base share no history: \(error.localizedDescription)")
        }
        return ReviewSource(directory: directory, range: .commits(base: mergeBase, head: headOid))
    }

    static func hasCommit(_ oid: String, in directory: String) -> Bool {
        guard isObjectID(oid) else { return false }
        return (try? GitRunner.run(["cat-file", "-e", "\(oid)^{commit}"], in: directory, environment: environment)) != nil
    }

    private static func fetch(_ refspecs: [String], from clone: Clone, timeout: Duration) throws {
        do {
            try GitRunner.run(
                // An empty refmap leaves the remote-tracking refs alone.
                ["fetch", "--quiet", "--no-tags", "--no-write-fetch-head", "--refmap=", "--", clone.remote] + refspecs,
                in: clone.directory,
                timeout: timeout,
                environment: environment
            )
        } catch let error as GitError where error.timedOut {
            throw Failure(message: "Fetching from \(clone.remote) timed out.")
        } catch {
            throw Failure(message: "Couldn't fetch from \(clone.remote): \(error.localizedDescription)")
        }
    }
}
