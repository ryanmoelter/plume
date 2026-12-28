import Testing
@testable import Plume

/// A chat that never started reports the process's own last stderr line, or a
/// bare exit status when even that is missing. A clean exit reports nothing.
struct ChatStartFailureTests {
    @Test(arguments: [
        ("Authentication required", true), ("Your sign-in has expired", true), ("Connection reset by peer", true),
        ("OAuth token expired", true), ("The access token was revoked", true), ("You are not logged in", true),
        ("Unknown session sess_1", false), ("Conversation not found", false),
        ("Can't read /Users/me/login/network/app", false), ("No conversation in ~/connection-pool", false),
        (#"Can't open "/Users/me/Login Screens/offline""#, false), ("Unexpected token at position 3", false),
        ("Reauthentication is needed", true), ("Login has expired", true), ("Please run agy login", true),
        ("Run `agy login` to continue", true), ("NetworkError", true), ("network_error", true),
        ("Network/connection error", true),
        ("credentials_missing", true), ("invalid_credentials", true), ("access_token_expired", true),
        ("timeouterror", true),
        ("Please sign into your account", true), ("You need to log into Antigravity first", true),
        ("You must login", true), ("You need to login first", true),
        ("Can't read /Users/me/must/login", false), (#"No conversation named "must login""#, false),
        (#"{"error":{"code":401,"message":"invalid authentication credentials","status":"UNAUTHENTICATED"}}"#, true),
        (#"Request failed: {"error":{"code":401}}"#, true),
        (#"{"error":{"code":404,"message":"Can't read /Users/me/login/network"}}"#, false),
        ("No conversation in `login/network`", false), ("Can't read network/connection/app.json", false),
    ])
    func tellsASignInOrConnectionProblemFromALostConversation(error: String, expected: Bool) {
        #expect(ChatStartFailure.isSignInOrConnectionProblem(error) == expected)
    }

    /// The code alone says sign-in, unless the wording names a lost conversation.
    @Test(arguments: [
        ("Conversation not found", false), ("session not found", false), (#"Session "sess_1" was not found"#, false),
        ("Conversation 1234 doesn\u{2019}t exist", false), ("Unknown session sess_1", false),
        ("Couldn't find that conversation", false),
        ("Server error", true), ("Authentication required", true), ("Not logged in: session not found", true),
        ("Session expired", true),
    ])
    func anAuthenticationCodeStillYieldsToALostConversation(error: String, expected: Bool) {
        let code = ACPRPC.ErrorCode.authenticationRequired
        #expect(ChatStartFailure.isSignInOrConnectionProblem(error, code: code) == expected)
    }

    @Test(arguments: [AgentProviderKind.claudeCode, .codex])
    func otherProvidersNeverOfferANewChatBesideReconnect(provider: AgentProviderKind) {
        let failure = ChatStartFailure.classify(error: "Unknown session", exitStatus: 1, provider: provider)
        #expect(failure?.offersNewChat == false)
    }

    @Test func cleanExitIsNotAFailure() {
        #expect(ChatStartFailure.classify(error: nil, exitStatus: 0) == nil)
    }

    @Test func cleanExitIgnoresAStaleError() {
        #expect(ChatStartFailure.classify(error: "something earlier", exitStatus: 0) == nil)
    }

    @Test func nothingReportedIsNotAFailure() {
        #expect(ChatStartFailure.classify(error: nil, exitStatus: nil) == nil)
        #expect(ChatStartFailure.classify(error: "   ", exitStatus: nil) == nil)
    }

    @Test func nonzeroExitWithoutStderrReportsTheStatus() throws {
        let failure = try #require(ChatStartFailure.classify(error: nil, exitStatus: 127))

        #expect(failure.remedy == .retry)
        #expect(failure.detail == "Exit status 127.")
    }

    @Test(arguments: [
        "zsh: command not found: claude",
        "sh: claude: command not found",
        "/bin/zsh: line 1: claude: No such file or directory"
    ])
    func aMissingCLIAsksForAnInstall(_ line: String) throws {
        let failure = try #require(ChatStartFailure.classify(error: line, exitStatus: 127))

        #expect(failure.remedy == .installCLI)
        #expect(failure.detail == line)
    }

    @Test(arguments: [
        "zsh: command not found: agy", "bash: exec: agy: not found", "sh: 1: agy: not found",
        "env: \u{2018}agy\u{2019}: No such file or directory", "zsh: no such file or directory: /opt/bin/agy",
    ])
    func aMissingAntigravityAsksForAnInstall(line: String) {
        let failure = ChatStartFailure.classify(error: line, exitStatus: 127, provider: .antigravity)
        #expect(failure?.remedy == .installCLI)
    }

    /// Antigravity's own error can name its command.
    @Test(arguments: [
        "agy: conversation 1234 not found", "Conversation not found. Run agy --list to see saved ones.",
        "agy could not open the session: no such file or directory",
    ])
    func anErrorFromAnInstalledAntigravityIsNotAMissingCLI(line: String) {
        let failure = ChatStartFailure.classify(error: line, exitStatus: nil, provider: .antigravity)
        #expect(failure?.remedy == .retry)
        #expect(failure?.title == "Antigravity couldn't start")
    }

    /// A different missing binary must not claim the CLI is the absent one.
    @Test func anUnrelatedMissingBinaryStaysARetry() throws {
        let failure = try #require(
            ChatStartFailure.classify(error: "zsh: command not found: node", exitStatus: 127)
        )

        #expect(failure.remedy == .retry)
    }

    @Test func anyOtherStderrLinePassesThroughVerbatim() throws {
        let line = "Error: credit balance is too low"
        let failure = try #require(ChatStartFailure.classify(error: line, exitStatus: 1))

        #expect(failure.remedy == .retry)
        #expect(failure.detail == line)
        #expect(failure.title == "Claude Code couldn't start")
    }

    /// A pre-flight failure records no exit status, since no process ran.
    @Test func aPreflightFailureClassifiesWithoutAnExitStatus() throws {
        let failure = try #require(
            ChatStartFailure.classify(error: "claude: command not found", exitStatus: nil)
        )

        #expect(failure.remedy == .installCLI)
    }

    @Test func anUntrustedDirectoryOffersToTrustThatDirectory() {
        let failure = ChatStartFailure.untrustedDirectory(path: "/Users/ryan/repo/.plume/worktrees/x")

        #expect(failure.remedy == .trustDirectory(path: "/Users/ryan/repo/.plume/worktrees/x"))
        #expect(failure.detail?.contains("x") == true)
    }

    @Test func aMissingTranscriptIsNamedAsSuch() {
        let failure = ChatStartFailure.classify(
            error: "No conversation found with session ID: 11111111-2222-3333-4444-555555555555", exitStatus: 1
        )
        #expect(failure == .missingChat)
        #expect(failure?.replacesConversation == true)
        #expect(failure?.replacesInheritedHistory == false)
    }

    @Test func unsentMessagesBecomeOneDraft() {
        #expect(UnsentText.joined(["hello", "hello\n", "", "and this"]) == "hello\n\nand this")
    }

    @Test func theResultNamesAMissingTranscriptInItsErrors() {
        let line = #"{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["No conversation found with session ID: 1111"]}"#
        guard case .result(let result) = StreamJSONDecoder.decode(line: line) else {
            Issue.record("Not a result")
            return
        }
        #expect(result.missingSessionError == "No conversation found with session ID: 1111")
    }
}
