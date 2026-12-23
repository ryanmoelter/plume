import AppKit
import Foundation
import Testing
@testable import Plume

struct PullRequestRoutingTests {
    private let allExplicit: [PullRequestDestination?] = [nil, .github, .linearDiffs, .plume]

    @Test func defaultingMatrix() {
        for labEnabled in [true, false] {
            for explicit in allExplicit {
                let configuration = ProjectsConfiguration(repositories: ["/p": ProjectSettings(pullRequestDestination: explicit)])
                let expected: PullRequestDestination = switch (explicit, labEnabled) {
                case (nil, true): .plume
                case (nil, false): .github
                case (.plume, false): .github
                case (.some(let destination), _): destination
                }
                #expect(configuration.resolvedPullRequestDestination(forRoot: "/p", labEnabled: labEnabled) == expected)
            }
        }
    }

    @Test func unsetProjectInheritsTheDefaultsRow() {
        let configuration = ProjectsConfiguration(defaults: ProjectSettings(pullRequestDestination: .linearDiffs))
        #expect(configuration.resolvedPullRequestDestination(forRoot: "/q", labEnabled: true) == .linearDiffs)
        #expect(configuration.resolvedPullRequestDestination(forRoot: nil, labEnabled: true) == .linearDiffs)
    }

    @Test func linkWithNoProjectUsesDefaults() {
        #expect(ProjectsConfiguration().resolvedPullRequestDestination(forRoot: nil, labEnabled: true) == .plume)
        #expect(ProjectsConfiguration().resolvedPullRequestDestination(forRoot: nil, labEnabled: false) == .github)
    }

    @Test func plumeOpensTheGitHubURL() {
        let url = URL(string: "https://github.com/a/b/pull/3")!
        #expect(PullRequestDestination.plume.openingURL(for: url) == url)
        let diff = URL(string: "https://linear.review/a/b/pull/3")!
        #expect(PullRequestDestination.plume.openingURL(for: diff) == url)
    }

    @Test func storedSettingsStayCompatible() throws {
        let old = #"{"baseBranch":"main"}"#.data(using: .utf8)!
        #expect(try JSONDecoder().decode(ProjectSettings.self, from: old).pullRequestDestination == nil)
        let github = #"{"pullRequestDestination":"github"}"#.data(using: .utf8)!
        #expect(try JSONDecoder().decode(ProjectSettings.self, from: github).pullRequestDestination == .github)
        let plume = #"{"pullRequestDestination":"plume"}"#.data(using: .utf8)!
        #expect(try JSONDecoder().decode(ProjectSettings.self, from: plume).pullRequestDestination == .plume)
        let unset = try JSONEncoder().encode(ProjectSettings())
        #expect(try JSONDecoder().decode(ProjectSettings.self, from: unset).pullRequestDestination == nil)
    }

    @Test(arguments: [
        "https://github.com/Owner/Repo/pull/12",
        "https://github.com/owner/repo/pull/12/files",
        "https://github.com/owner/repo/pull/12#discussion_r123456",
        "https://github.com/owner/repo/pull/12/files#diff-abc",
        "https://github.com/owner/repo/pull/12?notification_referrer_id=x",
    ])
    func parsesPullRequestURLs(_ text: String) throws {
        let url = try #require(URL(string: text))
        let reference = try #require(PullRequestRouting.reference(for: url, labEnabled: true, destination: .plume))
        #expect(reference == PullRequestReference(owner: "owner", repo: "repo", number: 12))
    }

    @Test func routingDecision() throws {
        let pull = try #require(URL(string: "https://github.com/a/b/pull/1"))
        #expect(PullRequestRouting.shouldOpenInPlume(url: pull, labEnabled: true, destination: .plume))
        #expect(!PullRequestRouting.shouldOpenInPlume(url: pull, labEnabled: false, destination: .plume))
        #expect(!PullRequestRouting.shouldOpenInPlume(url: pull, labEnabled: true, destination: .github))
        #expect(!PullRequestRouting.shouldOpenInPlume(url: pull, labEnabled: true, destination: .linearDiffs))
    }

    @Test(arguments: [
        "https://github.com/a/b/issues/1",
        "https://github.com/a/b",
        "https://gitlab.com/a/b/-/merge_requests/1",
        "https://example.com/a/b/pull/1",
        "https://linear.review/a/b/pull/1",
        "http://github.com/a/b/pull/1",
    ])
    func ignoresOtherLinks(_ text: String) throws {
        let url = try #require(URL(string: text))
        #expect(!PullRequestRouting.shouldOpenInPlume(url: url, labEnabled: true, destination: .plume))
    }
}

/// A pull request link opens in the task of the window it was clicked in:
/// the key window's, else the main window's, else the browser.
struct PullRequestOpeningWindowTests {
    private let first = UUID()
    private let second = UUID()

    @Test @MainActor func keepsWindowWhileSuspended() {
        let window = NSWindow()
        let opening = PullRequestOpening { (window.windowNumber, nil) }
        let reference = PullRequestReference(owner: "owner", repo: "repo", number: 12)
        var opened: [PullRequestReference] = []

        opening.setWindow(window, for: first)
        opening.register(owner: first) { opened.append($0) }
        #expect(opening.open(reference))

        opening.suspend(owner: first)
        #expect(!opening.open(reference))

        opening.register(owner: first) { opened.append($0) }
        #expect(opening.open(reference))
        #expect(opened == [reference, reference])
    }

    @Test func theKeyWindowsTaskOpensTheLink() {
        let windows: [UUID: Int?] = [first: 10, second: 20]
        #expect(PullRequestOpening.owner(among: windows, keyWindow: 10, mainWindow: 20) == first)
        #expect(PullRequestOpening.owner(among: windows, keyWindow: 20, mainWindow: 10) == second)
    }

    @Test func aKeyWindowWithNoTaskFallsBackToTheMainWindow() {
        let windows: [UUID: Int?] = [first: 10, second: 20]
        #expect(PullRequestOpening.owner(among: windows, keyWindow: 99, mainWindow: 20) == second)
        #expect(PullRequestOpening.owner(among: windows, keyWindow: nil, mainWindow: 10) == first)
    }

    @Test func noTaskInEitherWindowOpensTheBrowser() {
        #expect(PullRequestOpening.owner(among: [first: 10, second: nil], keyWindow: 99, mainWindow: 98) == nil)
        #expect(PullRequestOpening.owner(among: [:], keyWindow: 10, mainWindow: 10) == nil)
        #expect(PullRequestOpening.owner(among: [first: nil], keyWindow: nil, mainWindow: nil) == nil)
    }
}
