import Foundation
import Testing
@testable import Plume

struct ModelEffortCommandTests {
    @Test(arguments: [
        (AgentModel.fable, "/model fable"),
        (AgentModel.opus, "/model opus[1m]"),
        (AgentModel.sonnet, "/model sonnet[1m]"),
        (AgentModel.haiku, "/model haiku"),
    ])
    func setModelBuildsExactCommand(model: AgentModel, expected: String) {
        #expect(ModelEffortCommand.setModel(model) == expected)
    }

    @Test(arguments: [
        (AgentEffort.low, "/effort low"),
        (AgentEffort.medium, "/effort medium"),
        (AgentEffort.high, "/effort high"),
        (AgentEffort.xhigh, "/effort xhigh"),
        (AgentEffort.max, "/effort max"),
    ])
    func setEffortBuildsExactCommand(effort: AgentEffort, expected: String) {
        #expect(ModelEffortCommand.setEffort(effort) == expected)
    }

    /// A bracketed 1M alias is a plain token as far as the terminal is
    /// concerned — only whitespace could inject a second line.
    @Test func setModelKeepsTheContextSuffix() {
        #expect(ModelEffortCommand.setModel(.opus) == "/model opus[1m]")
    }

    /// A model ID carrying a newline must not reach the terminal as a command
    /// with a second line after it.
    @Test func setModelRefusesAnIDThatWouldInjectALine() {
        let injected = AgentModel(unrecognizedID: "opus\n/rm -rf")
        #expect(ModelEffortCommand.setModel(injected) == "/model")
    }

    @Test
    func sanitizedTokenAcceptsAPlainToken() throws {
        #expect(try ModelEffortCommand.sanitizedToken("sonnet") == "sonnet")
    }

    @Test(arguments: [
        "sonnet extra",
        "sonnet\n",
        "sonnet\r\n/rm -rf",
        " sonnet",
        "son\tnet",
    ])
    func sanitizedTokenRejectsWhitespaceOrNewlines(token: String) {
        #expect(throws: ModelEffortCommand.InvalidTokenError.self) {
            try ModelEffortCommand.sanitizedToken(token)
        }
    }

    /// A bare alias reported back (by a statusline, say) lands on the
    /// matching versioned "More" entry, since that's the specific model the
    /// alias actually resolved to — see "Model aliases" in
    /// docs/headless-protocol.md. Fable and Haiku send their bare alias at
    /// the top level too, so an exact match wins there instead, the same as
    /// `recognizingRoundTripsATopLevelAlias` below.
    @Test(arguments: [
        ("claude-opus-5-5", "claude-opus-5-5"),
        ("opus", "claude-opus-5-6"),
        ("opus 5.6", "claude-opus-5-6"),
        ("opus 5.5", "claude-opus-5-5"),
        ("opus 5", "claude-opus-5"),
        ("sonnet", "claude-sonnet-5-6"),
        ("sonnet 5.6", "claude-sonnet-5-6"),
        ("claude-fable-5", "claude-fable-5"),
    ])
    func recognizingMapsAnAliasToItsPlainModel(reported: String, expectedID: String) {
        #expect(AgentModel.recognizing(reported)?.id == expectedID)
    }

    /// Every preset is 1M at its bare ID or has no 1M variant at all, so a
    /// suffixed ID, which a tab or setting from an older release may still
    /// hold, lands on the same bare entry.
    @Test(arguments: [
        ("claude-opus-5-5[1m]", AgentModel.opus5dot5),
        ("claude-opus-5[1m]", AgentModel.opus5),
        ("claude-sonnet-5[1m]", AgentModel.sonnet5),
        ("opus 5.5[1m]", AgentModel.opus5dot5),
        ("opus 5[1m]", AgentModel.opus5),
        ("sonnet 5[1m]", AgentModel.sonnet5),
        ("haiku 4.5[1m]", AgentModel.haiku4dot5At200K),
        ("claude-haiku-4-5-20251001[1m]", AgentModel.haiku4dot5At200K),
        ("haiku[1m]", AgentModel.haiku5dot5),
        ("claude-opus-5-6[1m]", AgentModel.opus5dot6),
        ("claude-sonnet-5-6[1m]", AgentModel.sonnet5dot6),
    ])
    func recognizingResolvesAContextSuffix(
        reported: String,
        expected: AgentModel
    ) {
        #expect(AgentModel.recognizing(reported) == expected)
    }

    @Test func fableHasNoDistinctOneMillionVariant() {
        #expect(AgentModel.recognizing("fable[1m]") == .fable5dot2)
        #expect(AgentModel.fable5dot2.id == "claude-fable-5-2")
    }

    /// The top-level entries themselves are aliases the CLI resolves, so
    /// recognizing one back verbatim is also a no-op round trip.
    @Test(arguments: [
        AgentModel.fable, AgentModel.opus, AgentModel.sonnet, AgentModel.haiku
    ])
    func recognizingRoundTripsATopLevelAlias(model: AgentModel) {
        #expect(AgentModel.recognizing(model.id) == model)
    }

    /// The CLI echoes back whatever ID it was given, including one this build
    /// has never heard of, so an unknown ID has to survive rather than vanish.
    @Test(arguments: [
        ("opus", "opus[1m]"),
        (" Sonnet ", "sonnet[1m]"),
        ("haiku", "haiku"),
        ("fable", "fable"),
        ("opus 5.5", "claude-opus-5-5"),
        ("claude-opus-5-5", "claude-opus-5-5"),
        ("claude-opus-9", "claude-opus-9")
    ])
    func aChildSessionKeepsAShortModelNameAsAnAlias(name: String, token: String) throws {
        let request = try StartSessionRequest.parse([
            "initiation": .string("user_asked"), "title": .string("T"), "prompt": .string("P"),
            "background": .string(String(repeating: "b", count: 80)), "model": .string(name)
        ]).get()
        #expect(request.model?.token == token)
    }

    @Test func requestedLeavesOtherProvidersNamesAlone() {
        #expect(AgentModel.requested("opus", provider: .codex)?.token == "opus")
    }

    @Test func recognizingRoundTripsAnUnknownID() throws {
        let model = try #require(AgentModel.recognizing("claude-newthing-9"))
        #expect(model.id == "claude-newthing-9")
        #expect(model.label == "Newthing 9")
        #expect(AgentModel.recognizing(model.id) == model)
    }

    @Test func recognizingReturnsNilOnlyForAnEmptyString() {
        #expect(AgentModel.recognizing("") == nil)
        #expect(AgentModel.recognizing("   ") == nil)
    }

    /// A captured statusline payload reports a display name rather than the
    /// transcript's model ID.
    @Test(arguments: [
        ("Opus 5", "claude-opus-5"),
        ("Sonnet 5", "claude-sonnet-5"),
        ("Fable 5", "claude-fable-5"),
    ])
    func recognizingMapsDisplayNames(reported: String, expectedID: String) {
        #expect(AgentModel.recognizing(reported)?.id == expectedID)
    }

    // MARK: - ModelDisplayName

    @Test(arguments: [
        ("opus-5-5[1m]", "Opus 5.5"),
        ("claude-opus-5-5[1m]", "Opus 5.5"),
        ("claude-haiku-4-5-20251001", "Haiku 4.5"),
        ("claude-sonnet-6-1", "Sonnet 6.1"),
        ("claude-sonnet-5", "Sonnet 5"),
        ("claude-fable-5-1", "Fable 5.1"),
        ("opus", "Opus"),
    ])
    func modelDisplayNameParsesRecognizedShapes(id: String, expected: String) {
        #expect(ModelDisplayName.parse(id) == expected)
    }

    /// An ID that doesn't fit the family/version/date/bracket pattern comes
    /// back unchanged rather than mangled into something wrong-looking.
    @Test(arguments: [
        "",
        "5-5",
        "claude-",
        "claude-opus-5x",
        "claude-opus-abc-5",
        "not-a-real-model",
    ])
    func modelDisplayNameFallsBackToTheRawID(id: String) {
        #expect(ModelDisplayName.parse(id) == id)
    }

    @Test(arguments: [
        ("low", AgentEffort.low),
        ("medium", AgentEffort.medium),
        ("high", AgentEffort.high),
        ("xhigh", AgentEffort.xhigh),
        ("max", AgentEffort.max),
    ])
    func recognizingRoundTripsAllEffortLevels(reported: String, expected: AgentEffort) {
        #expect(AgentEffort.recognizing(reported) == expected)
    }

    @Test
    func recognizingIncludesCodexUltraEffort() {
        #expect(AgentEffort.recognizing("ultra") == .ultra)
    }

    @Test func recognizingPreservesAnUnknownProviderEffort() throws {
        let effort = try #require(AgentEffort.recognizing("deliberate"))
        #expect(effort.rawValue == "deliberate")
        #expect(effort.label == "deliberate")
        #expect(effort.id == "deliberate")
        #expect(ModelEffortCommand.setEffort(effort) == "/effort deliberate")
    }

    @Test func effortCodableUsesTheRawStringShape() throws {
        let data = try JSONEncoder().encode(AgentEffort(rawValue: "deliberate"))
        #expect(String(data: data, encoding: .utf8) == #""deliberate""#)
        #expect(try JSONDecoder().decode(AgentEffort.self, from: data).rawValue == "deliberate")
    }

    /// The top-level entries show bare family names, since the CLI — not
    /// Plume — picks the version. The "More" entries are explicit versioned
    /// IDs, so their labels carry a version.
    @Test(arguments: [
        (AgentModel.fable, "Fable"),
        (AgentModel.opus, "Opus"),
        (AgentModel.sonnet, "Sonnet"),
        (AgentModel.haiku, "Haiku"),
        (AgentModel.opus5dot6, "Opus 5.6"),
        (AgentModel.opus5dot5, "Opus 5.5"),
        (AgentModel.sonnet5dot6, "Sonnet 5.6"),
        (AgentModel.opus5, "Opus 5"),
        (AgentModel.sonnet5, "Sonnet 5"),
        (AgentModel.fable5dot1, "Fable 5.1"),
        (AgentModel.haiku4dot5At200K, "Haiku 4.5"),
    ])
    func labelsFollowTheVersionNamingRule(model: AgentModel, expectedLabel: String) {
        #expect(model.label == expectedLabel)
    }

    /// The primary menu is Default/Fable/Opus/Sonnet/Haiku; More holds each
    /// specific version.
    @Test func moreHoldsExactlyTheVersionedModels() {
        #expect(AgentModel.more.map(\.id) == [
            "claude-opus-5-6",
            "claude-opus-5-5",
            "claude-opus-5",
            "claude-sonnet-5-6",
            "claude-sonnet-5-5",
            "claude-sonnet-5",
            "claude-fable-5-2",
            "claude-fable-5-1",
            "claude-fable-5",
            "claude-haiku-5-5",
            "claude-haiku-4-5-20251001",
        ])
    }

    /// 200,000 and 1,000,000 are the exact figures a real `modelUsage` entry
    /// reports for a 200K and a 1M model, per `basic.ndjson`
    /// (`StreamJSONDecoderTests.largestContextWindowPicksTheMaxAcrossModelUsage`).
    /// The per-model figures are the "Model aliases" measurements in
    /// docs/headless-protocol.md.
    @Test(arguments: [
        (AgentModel.fable, 1_000_000),
        (AgentModel.opus, 1_000_000),
        (AgentModel.sonnet, 1_000_000),
        (AgentModel.haiku, 1_000_000),
        (AgentModel(unrecognizedID: "claude-haiku-5-5"), 1_000_000),
        (AgentModel.opus5dot6, 1_000_000),
        (AgentModel.sonnet5dot6, 1_000_000),
        (AgentModel(unrecognizedID: "opus"), 1_000_000),
        (AgentModel(unrecognizedID: "claude-opus-5-6[1m]"), 1_000_000),
        (AgentModel(unrecognizedID: "claude-opus-4-6"), 200_000),
        (AgentModel(unrecognizedID: "claude-opus-4-6[1m]"), 1_000_000),
        (AgentModel.opus5dot5, 1_000_000),
        (AgentModel.opus5, 1_000_000),
        (AgentModel.sonnet5, 1_000_000),
        (AgentModel.fable5dot1, 1_000_000),
        (AgentModel.haiku4dot5At200K, 200_000),
    ])
    func nominalContextWindowMatchesTheRealFigure(model: AgentModel, expected: Int) {
        #expect(model.nominalContextWindow == expected)
        #expect(AgentModel(id: model.id, label: "CLI Label").nominalContextWindow == expected)
    }

    /// A model this build has never heard of assumes nothing, rather than
    /// guessing at a window it has no basis for.
    @Test func nominalContextWindowIsNilForAnUnrecognizedModel() {
        #expect(AgentModel(unrecognizedID: "claude-newthing-9").nominalContextWindow == nil)
    }
}
