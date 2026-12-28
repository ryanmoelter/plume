import Foundation
import Synchronization
import Testing
@testable import Plume

/// Reading `cleanupPeriodDays` across settings files, and writing it into the
/// user's file without disturbing the rest, refusing where that isn't safe.
@MainActor
struct TranscriptRetentionTests {
    private let root: URL
    private let sources: TranscriptRetention.Sources

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "retention-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        sources = TranscriptRetention.Sources(
            userSettingsPath: root.appending(path: "home/settings.json").path,
            managedDirectory: root.appending(path: "managed").path,
            serverManagedPath: root.appending(path: "home/remote-settings.json").path,
            managedPreferencePaths: [root.appending(path: "mdm.plist").path],
            shellConfigDirectory: { "" }
        )
    }

    private func put(_ text: String, at path: String) throws {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func text(at path: String) -> String? {
        FileManager.default.contents(atPath: path).map { String(decoding: $0, as: UTF8.self) }
    }

    private func write() throws {
        try TranscriptRetention.write(days: 3650, confirmed: TranscriptRetention.read(sources), sources)
    }

    private func edited(_ json: String) -> String? {
        TranscriptRetention.setting(days: 3650, in: Data(json.utf8)).map { String(decoding: $0, as: UTF8.self) }
    }

    @Test func noFileMeansTheDefault() {
        let reading = TranscriptRetention.read(sources)
        #expect(reading.effectiveDays == 30)
        #expect(reading.isUntouched)
        #expect(reading.canKeepLonger)
    }

    @Test(arguments: ["0", "-1", "1.5", "true", "\"90\"", "null"])
    func valuesClaudeCodeRejects(value: String) throws {
        try put("{\"cleanupPeriodDays\": \(value)}", at: sources.userSettingsPath)
        let reading = TranscriptRetention.read(sources)
        #expect(reading.user == .rejected)
        #expect(reading.effectiveDays == nil)
        #expect(reading.canKeepLonger)
    }

    @Test func aLongValueNeedsNoOffer() throws {
        try put(#"{"cleanupPeriodDays": 99999}"#, at: sources.userSettingsPath)
        #expect(!TranscriptRetention.read(sources).canKeepLonger)
    }

    @Test func managedSettingsOutrankTheUserAndRefuseAWrite() throws {
        try put(#"{"cleanupPeriodDays": 60}"#, at: sources.userSettingsPath)
        try put(#"{"cleanupPeriodDays": 14}"#, at: sources.managedDirectory + "/managed-settings.json")
        try put(#"{"cleanupPeriodDays": 7}"#, at: sources.managedDirectory + "/managed-settings.d/10.json")
        #expect(TranscriptRetention.read(sources).effectiveDays == 7)
        #expect(!TranscriptRetention.read(sources).canKeepLonger)
        #expect(throws: TranscriptRetention.WriteError.managed(7)) { try write() }
        #expect(text(at: sources.userSettingsPath) == #"{"cleanupPeriodDays": 60}"#)
    }

    @Test func theHighestManagedSourceWithAPolicySuppliesTheWholePolicy() throws {
        try put(#"{"cleanupPeriodDays": 14}"#, at: sources.managedDirectory + "/managed-settings.json")
        try put(#"{"model": "opus"}"#, at: sources.serverManagedPath)
        #expect(TranscriptRetention.read(sources).managedDays == nil)

        try put(#"{"managedSourcesBehavior": "first-wins"}"#, at: sources.serverManagedPath)
        #expect(TranscriptRetention.read(sources).managedDays == 14)
    }

    @Test func mergedManagedSourcesFillTheKeyFromBelow() throws {
        try put(#"{"cleanupPeriodDays": 14}"#, at: sources.managedDirectory + "/managed-settings.json")
        try put(#"{"managedSourcesBehavior": "merge", "model": "opus"}"#, at: sources.serverManagedPath)
        #expect(TranscriptRetention.read(sources).managedDays == 14)

        try put(#"{"managedSourcesBehavior": "merge", "cleanupPeriodDays": 5}"#, at: sources.serverManagedPath)
        #expect(TranscriptRetention.read(sources).managedDays == 5)
    }

    @Test func anMDMProfileOutranksManagedFiles() throws {
        try put(#"{"cleanupPeriodDays": 14}"#, at: sources.managedDirectory + "/managed-settings.json")
        let plist = try PropertyListSerialization.data(fromPropertyList: ["cleanupPeriodDays": 9], format: .binary, options: 0)
        try plist.write(to: URL(fileURLWithPath: sources.managedPreferencePaths[0]))
        #expect(TranscriptRetention.read(sources).managedDays == 9)
    }

    @Test func managedSettingsLeaveNoProjectToWarnAbout() throws {
        let project = root.appending(path: "short").path
        try put(#"{"cleanupPeriodDays": 3}"#, at: project + "/.claude/settings.json")
        try put(#"{"cleanupPeriodDays": 14}"#, at: sources.serverManagedPath)
        #expect(TranscriptRetention.read(sources, projectFolders: [project]).projectSettings.isEmpty)
    }

    @Test func theLastOfDuplicateKeysCountsAndEveryOneIsRewritten() throws {
        let original = #"{"cleanupPeriodDays": 9999, "cleanup\u0050eriodDays": 5}"#
        try put(original, at: sources.userSettingsPath)
        #expect(TranscriptRetention.read(sources).user == .days(5))
        #expect(edited(original) == #"{"cleanupPeriodDays": 3650, "cleanup\u0050eriodDays": 3650}"#)
    }

    @Test func aByteOrderMarkAndCRLFSurvive() {
        #expect(edited("\u{FEFF}{\r\n  \"a\": 1\r\n}\r\n")
            == "\u{FEFF}{\r\n  \"a\": 1,\r\n  \"cleanupPeriodDays\": 3650\r\n}\r\n")
    }

    @Test func refusesWhenTheFileNoLongerHoldsWhatWasConfirmed() throws {
        try put(#"{"cleanupPeriodDays": 30}"#, at: sources.userSettingsPath)
        let confirmed = TranscriptRetention.read(sources)
        try put(#"{"cleanupPeriodDays": 45}"#, at: sources.userSettingsPath)
        #expect(throws: TranscriptRetention.WriteError.self) {
            try TranscriptRetention.write(days: 3650, confirmed: confirmed, sources)
        }
        #expect(text(at: sources.userSettingsPath) == #"{"cleanupPeriodDays": 45}"#)
    }

    @Test func refusesWhenTheLinkNowLeadsElsewhere() throws {
        let first = root.appending(path: "first.json").path
        let second = root.appending(path: "second.json").path
        try put("{}", at: first)
        try put("{}", at: second)
        try FileManager.default.createDirectory(at: root.appending(path: "home"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: sources.userSettingsPath, withDestinationPath: first)
        let confirmed = TranscriptRetention.read(sources)
        try FileManager.default.removeItem(atPath: sources.userSettingsPath)
        try FileManager.default.createSymbolicLink(atPath: sources.userSettingsPath, withDestinationPath: second)
        #expect(throws: TranscriptRetention.WriteError.self) {
            try TranscriptRetention.write(days: 3650, confirmed: confirmed, sources)
        }
        #expect(text(at: second) == "{}")
    }

    @Test func refusesAReadOnlyFile() throws {
        try put("{}", at: sources.userSettingsPath)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: sources.userSettingsPath)
        #expect(throws: TranscriptRetention.WriteError.self) { try write() }
        #expect(text(at: sources.userSettingsPath) == "{}")
    }

    @Test func refusesALinkThatLeadsBackToItself() throws {
        try FileManager.default.createDirectory(at: root.appending(path: "home"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: sources.userSettingsPath, withDestinationPath: "settings.json"
        )
        #expect(TranscriptRetention.read(sources).user == .unreadable)
        #expect(throws: TranscriptRetention.WriteError.self) { try write() }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: sources.userSettingsPath) == "settings.json")
    }

    @Test func aFailedWriteLeavesTheFile() throws {
        try put("{}", at: sources.userSettingsPath)
        let folder = root.appending(path: "home").path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }
        #expect(throws: TranscriptRetention.WriteError.self) { try write() }
        #expect(text(at: sources.userSettingsPath) == "{}")
    }

    @Test func refusesWhenTheShellMovesClaudeCodesConfig() async {
        var moved = sources
        moved.shellConfigDirectory = { "/elsewhere" }
        #expect(await TranscriptRetention.shellRefusal(moved) == .movedConfig("/elsewhere"))

        moved.shellConfigDirectory = { nil }
        #expect(await TranscriptRetention.shellRefusal(moved) == .unknownConfig)

        let same = root.appending(path: "home").path + "/"
        moved.shellConfigDirectory = { same }
        #expect(await TranscriptRetention.shellRefusal(moved) == nil)
        #expect(await TranscriptRetention.shellRefusal(sources) == nil)
    }

    @Test func aWriteKeepsExtendedAttributes() throws {
        try put("{}", at: sources.userSettingsPath)
        #expect(setxattr(sources.userSettingsPath, "com.example.tag", "x", 1, 0, 0) == 0)
        try write()
        #expect(getxattr(sources.userSettingsPath, "com.example.tag", nil, 0, 0, 0) == 1)
    }

    @Test func aWorktreeAlsoAnswersForItsRootAndMainCheckout() throws {
        let main = root.appending(path: "main").resolvingSymlinksInPath().path
        let worktree = root.appending(path: "linked").resolvingSymlinksInPath().path
        try FileManager.default.createDirectory(atPath: main, withIntermediateDirectories: true)
        try GitRunner.run(["init", "-q"], in: main)
        try GitRunner.run(
            ["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", "commit", "-q", "--allow-empty", "-m", "a"],
            in: main
        )
        try GitRunner.run(["worktree", "add", "-q", worktree], in: main)
        try put(#"{"cleanupPeriodDays": 3}"#, at: main + "/.claude/settings.local.json")
        try put(#"{"cleanupPeriodDays": 4}"#, at: main + "/.claude/settings.json")
        try put(#"{"cleanupPeriodDays": 5}"#, at: worktree + "/.claude/settings.local.json")
        try FileManager.default.createDirectory(atPath: worktree + "/sub", withIntermediateDirectories: true)

        let reading = TranscriptRetention.read(sources, projectFolders: [worktree + "/sub"])

        // The main checkout's shared file is read only by sessions run there.
        #expect(reading.projectSettings.map(\.days) == [3])
    }

    @Test func onlyTheValueThatAppliesInAProjectIsListed() throws {
        let project = root.appending(path: "repo").resolvingSymlinksInPath().path
        let sub = project + "/sub"
        try FileManager.default.createDirectory(atPath: sub, withIntermediateDirectories: true)
        try GitRunner.run(["init", "-q"], in: project)
        try put(#"{"cleanupPeriodDays": 9999}"#, at: project + "/.claude/settings.local.json")
        try put(#"{"cleanupPeriodDays": 3}"#, at: sub + "/.claude/settings.json")

        let reading = TranscriptRetention.read(sources, projectFolders: [sub])

        #expect(reading.projectSettings.map(\.days) == [9999])
    }

    @Test func projectsWithShorterRetentionAreNamed() throws {
        let short = root.appending(path: "short").path
        let long = root.appending(path: "long").path
        try put(#"{"cleanupPeriodDays": 90}"#, at: short + "/.claude/settings.json")
        try put(#"{"cleanupPeriodDays": 3}"#, at: short + "/.claude/settings.local.json")
        try put(#"{"cleanupPeriodDays": 9999}"#, at: long + "/.claude/settings.json")
        let reading = TranscriptRetention.read(sources, projectFolders: [short, long])
        #expect(reading.projects(below: 3650) == [.init(path: short + "/.claude/settings.local.json", days: 3)])
        #expect(reading.projects(below: 3) == [])
        #expect(reading.projects(below: 10_000).count == 2)
    }

    @Test func addsTheKeyAfterTheLastMember() {
        let original = "{\n    \"model\": \"opus\",\n    \"env\": {\"cleanupPeriodDays\": \"1\"}\n}\n"
        #expect(edited(original)
            == "{\n    \"model\": \"opus\",\n    \"env\": {\"cleanupPeriodDays\": \"1\"},\n    \"cleanupPeriodDays\": 3650\n}\n")
        #expect(edited(#"{"a":1}"#) == #"{"a":1, "cleanupPeriodDays": 3650}"#)
        #expect(edited("{}") == "{\n  \"cleanupPeriodDays\": 3650\n}")
        #expect(edited("") == "{\n  \"cleanupPeriodDays\": 3650\n}\n")
    }

    @Test func replacesOnlyTheValueOfAnExistingKey() {
        let original = "{ \"b\" : [1, {\"c\": \"}\\\"\"}],\n\t\"cleanupPeriodDays\" :  30 , \"a\": null }"
        #expect(edited(original) == original.replacingOccurrences(of: "30 ,", with: "3650 ,"))
    }

    @Test(arguments: [#"{"a": 1,}"#, "{ // note\n}", "[1]", "{\"a\": 1} x", "{\"a\": tru}", "{"])
    func refusesAFileThatIsNotStrictJSON(broken: String) throws {
        try put(broken, at: sources.userSettingsPath)
        #expect(TranscriptRetention.read(sources).user == .unreadable)
        #expect(!TranscriptRetention.read(sources).canKeepLonger)
        #expect(throws: TranscriptRetention.WriteError.self) {
            try write()
        }
        #expect(text(at: sources.userSettingsPath) == broken)
    }

    @Test func writesThroughASymlinkAndKeepsPermissions() throws {
        let target = root.appending(path: "dotfiles/settings.json").path
        try put("{\n  \"model\": \"opus\"\n}\n", at: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: target)
        try FileManager.default.createDirectory(at: root.appending(path: "home"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: sources.userSettingsPath, withDestinationPath: "../dotfiles/settings.json"
        )
        #expect(TranscriptRetention.read(sources).linkTarget == target)

        try write()

        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: sources.userSettingsPath) == "../dotfiles/settings.json")
        #expect(text(at: target) == "{\n  \"model\": \"opus\",\n  \"cleanupPeriodDays\": 3650\n}\n")
        #expect(try FileManager.default.attributesOfItem(atPath: target)[.posixPermissions] as? Int == 0o640)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "dotfiles").path) == ["settings.json"])
    }

    @Test func createsAMissingFile() throws {
        try write()
        #expect(TranscriptRetention.read(sources).user == .days(3650))
    }
}

@MainActor
struct TranscriptRetentionTextTests {
    private func reading(
        _ user: TranscriptRetention.FileValue, linkTarget: String? = nil,
        overrides: [TranscriptRetention.ProjectOverride] = []
    ) -> TranscriptRetention.Reading {
        TranscriptRetention.Reading(
            userSettingsPath: "/x/settings.json", linkTarget: linkTarget, user: user,
            managedDays: nil, projectSettings: overrides
        )
    }

    @Test func confirmationNamesTheFileAndTheChange() {
        #expect(TranscriptRetentionText.confirmation(reading(.unset))
            .hasPrefix("Plume will add \"cleanupPeriodDays\": 3650 to /x/settings.json and leave the rest"))
        #expect(TranscriptRetentionText.confirmation(reading(.days(30), linkTarget: "/y/s.json"))
            .hasPrefix("Plume will change \"cleanupPeriodDays\" from 30 to 3650 in /x/settings.json (a link to /y/s.json) and"))
        let overridden = reading(.unset, overrides: [.init(path: "/p/.claude/settings.json", days: 1)])
        #expect(TranscriptRetentionText.confirmation(overridden).contains("One project keeps chats for less time."))
        #expect(TranscriptRetentionText.confirmation(reading(.unset))
            .hasSuffix("A project with its own shorter setting can still delete chats sooner."))
        #expect(TranscriptRetentionText.confirmation(overridden).hasSuffix("/p/.claude/settings.json (1 day)"))
    }

    @Test func wholeYearsReadAsYears() {
        #expect(TranscriptRetentionText.days(3650) == "10 years")
        #expect(TranscriptRetentionText.days(365) == "1 year")
        #expect(TranscriptRetentionText.days(30) == "30 days")
    }

    @Test func aShorterProjectQualifiesTheTenYears() {
        #expect(TranscriptRetentionText.status(reading(.days(3650)))
            == "Claude Code keeps chats for 10 years after you last use them. To change this, edit cleanupPeriodDays in /x/settings.json.")
        let overridden = reading(.days(3650), overrides: [.init(path: "/p", days: 7)])
        #expect(TranscriptRetentionText.status(overridden).contains("unless you use it in a project below."))
    }
}

/// The model's reads, confirmation and errors.
@MainActor
struct TranscriptRetentionModelTests {
    private let root: URL
    private let sources: TranscriptRetention.Sources

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "retention-model-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        sources = TranscriptRetention.Sources(
            userSettingsPath: root.appending(path: "settings.json").path,
            managedDirectory: root.appending(path: "managed").path,
            serverManagedPath: root.appending(path: "remote-settings.json").path,
            managedPreferencePaths: [],
            shellConfigDirectory: { "" }
        )
    }

    private func put(_ text: String) throws {
        try Data(text.utf8).write(to: URL(fileURLWithPath: sources.userSettingsPath))
    }

    private var text: String? {
        try? String(contentsOfFile: sources.userSettingsPath, encoding: .utf8)
    }

    @Test func nothingIsWrittenWithoutAConfirmation() async throws {
        try put("{}")
        let model = TranscriptRetentionModel(sources: sources)
        await model.keepLonger()
        #expect(text == "{}")
        #expect(await model.ask())
        await model.keepLonger()
        #expect(model.reading?.user == .days(3650))
    }

    @Test func aChangeSinceTheConfirmationIsRefusedUntilAskedAgain() async throws {
        try put("{}")
        let model = TranscriptRetentionModel(sources: sources)
        #expect(await model.ask())
        try put(#"{"cleanupPeriodDays": 45}"#)
        await model.keepLonger()
        #expect(model.error?.contains("changed") == true)
        #expect(model.reading?.user == .days(45))
        #expect(text == #"{"cleanupPeriodDays": 45}"#)

        #expect(await model.ask())
        #expect(model.error == nil)
    }

    @Test func aMovedConfigIsRefusedBeforeAsking() async throws {
        var moved = sources
        moved.shellConfigDirectory = { "/elsewhere" }
        let model = TranscriptRetentionModel(sources: moved)
        #expect(await model.ask() == false)
        #expect(model.error?.contains("CLAUDE_CONFIG_DIR") == true)
    }

    @Test func aNewReadingClearsTheError() async throws {
        try put("{}")
        let model = TranscriptRetentionModel(sources: sources)
        #expect(await model.ask())
        try put("{ ")
        await model.keepLonger()
        #expect(model.error != nil)
        await model.refresh()
        #expect(model.error != nil)
        try put("{}")
        await model.refresh()
        #expect(model.error == nil)
    }

    @Test(arguments: [false, true])
    func homeOffersOnlyAfterAFinishedTurnAndAnUntouchedSetting(isDismissed: Bool) async {
        let model = TranscriptRetentionModel(sources: sources, isOfferDismissed: { isDismissed })
        await model.refresh()
        #expect(!model.offersOnHome)
        model.claudeTurnFinished()
        #expect(model.offersOnHome == !isDismissed)
    }

    @Test func aMovedConfigShowsNoValue() async {
        var moved = sources
        moved.shellConfigDirectory = { "/elsewhere" }
        let model = TranscriptRetentionModel(sources: moved)
        await model.refresh()
        #expect(model.reading?.effectiveDays == nil)
        #expect(model.reading?.canKeepLonger == false)
        #expect(model.reading.map(TranscriptRetentionText.status)?.contains("/elsewhere") == true)
    }

    @Test func theShellIsAskedOnceForTheStatus() async {
        let calls = Mutex(0)
        var counted = sources
        counted.shellConfigDirectory = { calls.withLock { $0 += 1 }; return "" }
        let model = TranscriptRetentionModel(sources: counted)
        await model.refresh()
        await model.refresh()
        #expect(calls.withLock { $0 } == 1)
    }

    @Test func aWriteIsBusyUntilItIsReported() async throws {
        try put("{}")
        let (asked, didAsk) = AsyncStream.makeStream(of: Void.self)
        let (answers, answer) = AsyncStream.makeStream(of: Void.self)
        let gates = Mutex(false)
        var held = sources
        held.shellConfigDirectory = {
            if gates.withLock({ $0 }) {
                didAsk.yield()
                for await _ in answers { break }
            }
            return ""
        }
        let model = TranscriptRetentionModel(sources: held)
        #expect(await model.ask())
        #expect(!model.isBusy)

        gates.withLock { $0 = true }
        let write = Task { await model.keepLonger() }
        for await _ in asked { break }
        #expect(model.isBusy)
        answer.yield()
        await write.value

        #expect(!model.isBusy)
        #expect(model.confirmation == "Claude Code will keep chats for 10 years")
        model.clearResult()
        #expect(model.confirmation == nil)
    }

    @Test func activatingTheAppAsksAgainAfterARefusal() async {
        let directory = Mutex("/elsewhere")
        var moved = sources
        moved.shellConfigDirectory = { directory.withLock { $0 } }
        let model = TranscriptRetentionModel(sources: moved)
        await model.refresh()
        #expect(model.reading?.effectiveDays == nil)

        directory.withLock { $0 = "" }
        await model.appActivated()

        #expect(model.reading?.effectiveDays == 30)
    }

    @Test func aShellThatDoesNotAnswerKeepsTheButton() async throws {
        try put("{}")
        var silent = sources
        silent.shellConfigDirectory = { nil }
        let model = TranscriptRetentionModel(sources: silent)

        #expect(await !model.ask())

        #expect(model.error != nil)
        #expect(model.reading?.canKeepLonger == false)
        #expect(model.reading?.offersToKeepLonger == true)
    }

    @Test func aMovedConfigOffersNoButton() async {
        var moved = sources
        moved.shellConfigDirectory = { "/elsewhere" }
        let model = TranscriptRetentionModel(sources: moved)
        await model.refresh()
        #expect(model.reading?.offersToKeepLonger == false)
    }

    @Test func anOlderReadCannotLandLast() async {
        let calls = Mutex(0)
        let release = DispatchSemaphore(value: 0)
        let (started, didStart) = AsyncStream.makeStream(of: Void.self)
        let model = TranscriptRetentionModel(sources: sources) { sources, _ in
            let call = calls.withLock { $0 += 1; return $0 }
            if call == 1 {
                didStart.yield()
                release.wait()
            }
            return TranscriptRetention.Reading(
                userSettingsPath: sources.userSettingsPath, linkTarget: nil, user: .days(call),
                managedDays: nil, projectSettings: []
            )
        }
        let older = Task { await model.refresh() }
        for await _ in started { break }
        await model.refresh()
        release.signal()
        await older.value
        #expect(model.reading?.user == .days(2))
    }
}
