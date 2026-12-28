import Foundation
import Sparkle
import Testing

@testable import Plume

@MainActor
struct UpdateFeedTests {
    @Test func aStableInstallAllowsOnlyTheDefaultChannel() {
        #expect(UpdateChannel.stable.sparkleChannels.isEmpty)
    }

    /// Must match the `<sparkle:channel>` that `package-release.sh --beta`
    /// writes into the appcast.
    @Test func aBetaInstallAllowsTheBetaChannel() {
        #expect(UpdateChannel.beta.sparkleChannels == ["beta"])
    }

    @Test func theChannelPersistsAsARawString() {
        #expect(UpdateChannel(rawValue: "beta") == .beta)
        #expect(UpdateChannel(rawValue: "stable") == .stable)
        #expect(UpdateChannel(rawValue: "nonsense") == nil)
    }

    private nonisolated static let bundledFeed = "https://bundled.example/appcast.xml"
    private nonisolated static let overrideFeed = "http://localhost:8765/appcast.xml"

    @Test(arguments: [(true, overrideFeed), (false, bundledFeed)])
    func onlyADebugBuildHonorsTheFeedOverride(isDebugBuild: Bool, expected: String) throws {
        try withDefaults { defaults in
            defaults.set("https://stored.example/appcast.xml", forKey: "SUFeedURL")
            defaults.set(Self.overrideFeed, forKey: "PlumeUpdateFeedURLOverride")

            #expect(resolvedFeed(defaults, isDebugBuild: isDebugBuild) == expected)
        }
    }

    @Test(arguments: [true, false])
    func aStoredSparkleFeedNeverReplacesTheBundledOne(isDebugBuild: Bool) throws {
        try withDefaults { defaults in
            defaults.set("https://stored.example/appcast.xml", forKey: "SUFeedURL")

            #expect(resolvedFeed(defaults, isDebugBuild: isDebugBuild) == Self.bundledFeed)
        }
    }

    @Test(
        .enabled(
            if: UserDefaults.standard.string(forKey: "PlumeUpdateFeedURLOverride")?.isEmpty ?? true,
            "this Mac has a feed override set"
        )
    )
    func theUpdaterDelegateAnswersWithTheBundledFeed() throws {
        let bundled = try #require(Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String)
        let unstarted = SPUStandardUpdaterController(
            startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil)

        #expect(UpdateController.shared.feedURLString(for: unstarted.updater) == bundled)
    }

    private func resolvedFeed(_ defaults: UserDefaults, isDebugBuild: Bool) -> String? {
        UpdateController.feedURL(in: defaults, bundled: Self.bundledFeed, isDebugBuild: isDebugBuild)
    }

    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let suite = "UpdateFeedTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }
}
