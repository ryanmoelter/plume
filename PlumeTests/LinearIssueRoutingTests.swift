import AppKit
import Foundation
import Testing
@testable import Plume

struct LinearIssueRoutingTests {
    @Test func defaultingMatrix() {
        for explicit in [nil, LinearIssueDestination.plume, .linear] {
            let configuration = ProjectsConfiguration(repositories: ["/p": ProjectSettings(linearIssueDestination: explicit)])
            #expect(configuration.resolvedLinearIssueDestination(forRoot: "/p", labEnabled: true) == explicit ?? .plume)
            #expect(configuration.resolvedLinearIssueDestination(forRoot: "/p", labEnabled: false) == .linear)
        }
    }

    @Test func aProjectInheritsOrOverridesTheDefaultsRow() {
        let configuration = ProjectsConfiguration(
            defaults: ProjectSettings(linearIssueDestination: .linear),
            repositories: ["/unset": ProjectSettings(), "/set": ProjectSettings(linearIssueDestination: .plume)]
        )
        func resolved(_ root: String?) -> LinearIssueDestination {
            configuration.resolvedLinearIssueDestination(forRoot: root, labEnabled: true)
        }
        #expect(resolved("/unset") == .linear)
        #expect(resolved("/unlisted") == .linear)
        #expect(resolved(nil) == .linear)
        #expect(resolved("/set") == .plume)
    }

    @Test func storedSettingsStayCompatible() throws {
        let old = Data(#"{"defaults":{"pullRequestDestination":"github"},"repositories":{"/p":{"baseBranch":"main"}}}"#.utf8)
        let decoded = try JSONDecoder().decode(ProjectsConfiguration.self, from: old)
        #expect(decoded.defaults == ProjectSettings(pullRequestDestination: .github))
        #expect(decoded.repositories["/p"]?.linearIssueDestination == nil)

        let configuration = ProjectsConfiguration(
            defaults: ProjectSettings(linearIssueDestination: .linear),
            repositories: ["/p": ProjectSettings(linearIssueDestination: .plume)]
        )
        #expect(try JSONDecoder().decode(ProjectsConfiguration.self, from: JSONEncoder().encode(configuration)) == configuration)
    }

    @Test(arguments: [
        "https://linear.app/studio/issue/APP-123",
        "https://linear.app/studio/issue/app-123/",
        "https://linear.app/studio/issue/APP-123/fix-the-sidebar",
        "https://linear.app/studio/issue/APP-123/fix-the-sidebar?utm=x",
        "https://LINEAR.app/studio/issue/APP-123",
    ])
    func findsTheIssue(_ text: String) throws {
        #expect(LinearIssueRouting.identifier(in: try #require(URL(string: text))) == "APP-123")
    }

    @Test(arguments: [
        "https://linear.app/studio/project/desktop-1a2b3c",
        "https://linear.app/studio/document/notes-1a2b3c",
        "https://linear.app/studio/settings/api",
        "https://linear.app/studio/team/APP/active",
        "https://linear.app/studio/issue/APP-123/fix-the-sidebar#comment-1a2b3c",
        "https://linear.app/studio/issue/not-an-issue",
        "https://linear.app/studio/issue",
        "https://linear.review/studio/issue/APP-123",
        "https://example.com/studio/issue/APP-123",
        "http://linear.app/studio/issue/APP-123",
    ])
    func ignoresOtherLinks(_ text: String) throws {
        #expect(LinearIssueRouting.identifier(in: try #require(URL(string: text))) == nil)
    }
}

/// `openInPlume` answers false for every click that belongs in Linear.
@MainActor
struct LinearIssueOpeningTests {
    private let owner = UUID()
    private let window = NSWindow()

    private func makeStore() async -> LinearStore {
        let store = LinearStore(cacheDirectory: nil)
        store.browserFixture = LinearBrowserFixture(scenario: "standard")
        store.seedFixture(identifier: "PLUME-210", state: .issue(LinearIssue(
            identifier: "PLUME-210", title: "Edit notes while offline", url: "https://linear.app/studio/issue/PLUME-210",
            stateName: "In Progress", stateType: .started, stateColor: "#f2c94c", assigneeName: nil, teamKey: "PLUME"
        )))
        await store.settle()
        return store
    }

    private func makeOpening(_ handler: @escaping (IssueTabTarget) -> Void) -> IssueTabOpening {
        let opening = IssueTabOpening { [window] in (window.windowNumber, nil) }
        opening.setWindow(window, for: owner)
        opening.register(owner: owner, handler: handler)
        return opening
    }

    private func url(_ path: String) -> URL { URL(string: "https://linear.app/\(path)")! }

    @Test func opensACachedIssueOnlyWhenPlumeIsTheDestination() async {
        let store = await makeStore()
        var opened: [String] = []
        let opening = makeOpening { opened.append($0.identifier) }
        let issue = url("studio/issue/PLUME-210/edit-notes")

        #expect(!LinearIssueRouting.openInPlume(issue, destination: .linear, commandHeld: false, store: store, opening: opening))
        #expect(!LinearIssueRouting.openInPlume(issue, destination: .plume, commandHeld: true, store: store, opening: opening))
        #expect(opened.isEmpty)
        #expect(LinearIssueRouting.openInPlume(issue, destination: .plume, commandHeld: false, store: store, opening: opening))
        #expect(opened == ["PLUME-210"])
    }

    @Test(arguments: [
        "elsewhere/issue/PLUME-210",
        "studio/issue/PLUME-999",
        "studio/project/desktop-1a2b3c",
        "studio/issue/PLUME-210/edit-notes#comment-1a2b3c",
    ])
    func whatPlumeCannotShowIsLeftToLinear(_ path: String) async {
        let store = await makeStore()
        let opening = makeOpening { _ in Issue.record("opened \(path)") }
        #expect(!LinearIssueRouting.openInPlume(url(path), destination: .plume, commandHeld: false, store: store, opening: opening))
    }

    @Test func noTaskOnScreenIsLeftToLinear() async {
        let store = await makeStore()
        let opening = makeOpening { _ in Issue.record("opened") }
        opening.suspend(owner: owner)
        let issue = url("studio/issue/PLUME-210")
        #expect(!LinearIssueRouting.openInPlume(issue, destination: .plume, commandHeld: false, store: store, opening: opening))
    }

    /// Where a click on an issue link lands through `ChatLinkOpener.open`.
    private func click(
        issuesLab: Bool = true, reviewLab: Bool = false, commandHeld: Bool = false,
        configuration: ProjectsConfiguration = ProjectsConfiguration(), directory: URL? = nil
    ) async throws -> String? {
        let suite = "LinearIssueOpeningTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults, domainName: suite)
        settings.labsIssuesEnabled = issuesLab
        settings.labsReviewEnabled = reviewLab
        settings.projectsConfiguration = configuration

        let store = await makeStore()
        let (landings, continuation) = AsyncStream.makeStream(of: String.self)
        let routes = WebLinkRoutes(
            settings: settings,
            linearStore: store,
            issues: makeOpening { continuation.yield("tab \($0.identifier)") },
            commandHeld: { commandHeld },
            openInBrowser: { _ in continuation.yield("browser") }
        )
        ChatLinkOpener.open(.web(url("studio/issue/PLUME-210")), directory: directory, routes: routes)
        var iterator = landings.makeAsyncIterator()
        return await iterator.next()
    }

    @Test func aClickFollowsTheIssuesLabAndCommand() async throws {
        #expect(try await click(issuesLab: true, reviewLab: false) == "tab PLUME-210")
        #expect(try await click(issuesLab: false, reviewLab: true) == "browser")
        #expect(try await click(commandHeld: true) == "browser")
    }

    @Test func aClickFollowsTheProjectOfItsFolder() async throws {
        let repository = FileManager.default.temporaryDirectory.appending(path: "issue-links-\(UUID().uuidString)")
        let folder = repository.appending(path: "Sources")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repository) }
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["init", "-q", repository.path]
        try git.run()
        git.waitUntilExit()

        let root = try #require(ProjectRoot.containing(folder.path))
        let configuration = ProjectsConfiguration(
            defaults: ProjectSettings(linearIssueDestination: .linear),
            repositories: [root: ProjectSettings(linearIssueDestination: .plume)]
        )
        #expect(try await click(configuration: configuration, directory: folder) == "tab PLUME-210")
        #expect(try await click(configuration: configuration) == "browser")
    }
}
