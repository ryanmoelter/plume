import Foundation
import Testing

@testable import Plume

/// A tab's Remote Control intent is on, off, or never chosen. The user's
/// choice, an automatic enable's success, and an unrecoverable failure
/// (`policy_disabled`, an error reply) set it. A transient `failed` bridge and
/// a process exit leave it alone, and a closed session never writes it. A
/// session stopped for a restart still records the user's choice. A
/// `remote_control` reply counts only when it answers the latest request, and
/// a refusal records off only when that request was the user's own. The new-session setting decides only for
/// a tab with no intent, and never for a resume or a child; following Claude
/// Code waits on the `initialize` reply's `remote_control_auto_enable`. A bulk toggle
/// counts an exited headless tab with an `on` intent as on, turning it off
/// writes `off`, and a bulk off cancels an enable waiting on `initialize`.
@MainActor
struct RemoteControlIntentTests {
    @Test(arguments: [false, true])
    func anOnOrOffIntentAlwaysWins(isNewSession: Bool) {
        for setting in NewSessionRemoteControl.allCases {
            #expect(atLaunch(.on, isNewSession: isNewSession, setting: setting) == .enableNow)
            #expect(atLaunch(.off, isNewSession: isNewSession, setting: setting) == .leaveOff)
        }
    }

    @Test func withNoIntentAForkOrChildIsANewSessionAndTakesTheSetting() {
        #expect(atLaunch(nil, isNewSession: true, setting: .on) == .enableNow)
        #expect(atLaunch(nil, isNewSession: true, setting: .off) == .leaveOff)
        #expect(atLaunch(nil, isNewSession: true, setting: .followClaudeCode) == .enableIfClaudeDefaultsOn)
    }

    @Test(arguments: NewSessionRemoteControl.allCases)
    func withNoIntentAResumeLeavesItOff(setting: NewSessionRemoteControl) {
        #expect(atLaunch(nil, isNewSession: false, setting: setting) == .leaveOff)
    }

    @Test func claudeDefaultingOnEnablesAPendingSession() throws {
        let (session, lines) = makeSession()
        var intents: [Intent] = []
        session.onRemoteControlIntentChanged = { intents.append(Intent(intent: $0, name: $1)) }
        session.enableRemoteControlIfClaudeDefaultsOn()

        try replyToInitialize(session, lines, autoEnable: "true")

        #expect(lines.all.contains { $0.contains(#""remote_control""#) })
        #expect(intents.isEmpty)
        #expect(session.remoteControl == .connecting)
    }

    @Test(arguments: [#""remote_control_auto_enable":false,"#, ""])
    func claudeDefaultingOffOrSayingNothingSendsNothing(field: String) throws {
        let (session, lines) = makeSession()
        var intents: [Intent] = []
        session.onRemoteControlIntentChanged = { intents.append(Intent(intent: $0, name: $1)) }
        session.enableRemoteControlIfClaudeDefaultsOn()

        try replyToInitialize(session, lines, field: field)

        #expect(!lines.all.contains { $0.contains(#""remote_control""#) })
        #expect(intents.isEmpty)
    }

    @Test func theUserChoosingBeforeTheReplyCancelsThePendingEnable() throws {
        let (session, lines) = makeSession()
        session.enableRemoteControlIfClaudeDefaultsOn()
        session.setRemoteControl(enabled: false)
        var intents: [Intent] = []
        session.onRemoteControlIntentChanged = { intents.append(Intent(intent: $0, name: $1)) }

        try replyToInitialize(session, lines, autoEnable: "true")

        #expect(lines.all.filter { $0.contains(#""remote_control""#) }.count == 1)
        #expect(intents.isEmpty)
        #expect(session.remoteControl == .disconnected)
    }

    @Test func anUnmarkedSessionOnlyRecordsClaudesDefault() throws {
        let cache = ClaudeRemoteControlDefault(defaults: nil)
        let (session, lines) = makeSession(cache: cache)

        try replyToInitialize(session, lines, autoEnable: "true")

        #expect(!lines.all.contains { $0.contains(#""remote_control""#) })
        #expect(cache.autoEnable == true)
    }

    @Test func theInitializeReplyParserReadsTheField() {
        #expect(ClaudeRemoteControlDefault.autoEnable(inInitializeReply: ["remote_control_auto_enable": .bool(true)]) == true)
        #expect(ClaudeRemoteControlDefault.autoEnable(inInitializeReply: ["remote_control_auto_enable": .bool(false)]) == false)
        #expect(ClaudeRemoteControlDefault.autoEnable(inInitializeReply: ["remote_control_available": .bool(true)]) == nil)
    }

    @Test func theUsagePollerReadsClaudesDefaultFromItsInitializeReply() {
        let reply = #"{"type":"control_response","response":{"subtype":"success","request_id":"initialize","response":{"remote_control_auto_enable":true}}}"#
        let usage = #"{"type":"control_response","response":{"subtype":"success","request_id":"usage","response":{"remote_control_auto_enable":true}}}"#
        #expect(ClaudeUsageRequest.remoteControlAutoEnable(forLine: reply) == true)
        #expect(ClaudeUsageRequest.remoteControlAutoEnable(forLine: usage) == nil)
        #expect(ClaudeUsageRequest.remoteControlAutoEnable(forLine: #"{"type":"control_response"}"#) == nil)
    }

    @Test func claudesDefaultPersists() {
        let defaults = ScratchDefaults.make(suiteName: "RemoteControlIntentTests-\(UUID().uuidString)")!
        #expect(ClaudeRemoteControlDefault(defaults: defaults).autoEnable == nil)
        ClaudeRemoteControlDefault(defaults: defaults).record(false)
        #expect(ClaudeRemoteControlDefault(defaults: defaults).autoEnable == false)
    }

    @Test func turningRemoteControlOnOrOffReportsTheIntent() {
        let (session, _) = makeSession()
        var intents: [Intent] = []
        session.onRemoteControlIntentChanged = { intents.append(Intent(intent: $0, name: $1)) }

        session.setRemoteControl(enabled: true, name: "laptop")
        session.setRemoteControl(enabled: false)

        #expect(intents == [Intent(intent: .on, name: "laptop"), Intent(intent: .off, name: nil)])
    }

    @Test func aProcessExitRecordsNoIntent() {
        let (session, _) = makeSession()
        session.setRemoteControl(enabled: true)
        var intents: [Intent] = []
        session.onRemoteControlIntentChanged = { intents.append(Intent(intent: $0, name: $1)) }

        session.debugExit(status: 1, errorLine: nil)

        #expect(session.remoteControl == .disconnected)
        #expect(intents.isEmpty)
    }

    @Test func aFailedBridgeThenAnExitRecordsNothing() throws {
        let (session, _) = makeSession()
        session.setRemoteControl(enabled: true, name: "laptop")
        var intents: [Intent] = []
        session.onRemoteControlIntentChanged = { intents.append(Intent(intent: $0, name: $1)) }

        session.handle(try bridgeState("failed"))
        session.debugExit(status: 1, errorLine: nil)

        #expect(intents.isEmpty)
    }

    @Test func aPolicyDisabledBridgeRecordsOff() throws {
        let (session, _) = makeSession()
        session.setRemoteControl(enabled: true, name: "laptop")
        var intents: [Intent] = []
        session.onRemoteControlIntentChanged = { intents.append(Intent(intent: $0, name: $1)) }

        session.handle(try bridgeState("policy_disabled"))

        #expect(intents == [Intent(intent: .off, name: nil)])
    }

    @Test func onlyPolicyDisabledImpliesAnIntent() throws {
        for state in ["failed", "connected", "ready", "reconnected", "attach", "other"] {
            let bridge = try #require(bridge(state))
            #expect(RemoteControlState.impliedIntent(for: bridge) == nil)
        }
        #expect(RemoteControlState.impliedIntent(for: try #require(bridge("policy_disabled"))) == .off)
    }

    @Test func aRetiredSessionNoLongerRecordsIntent() throws {
        let (session, _) = makeSession()
        session.setRemoteControl(enabled: true)
        var intents: [Intent] = []
        session.onRemoteControlIntentChanged = { intents.append(Intent(intent: $0, name: $1)) }

        session.stop()
        session.handle(try bridgeState("policy_disabled"))
        session.setRemoteControl(enabled: false)

        #expect(intents.isEmpty)
    }

    @Test func anErrorReplyToTheUsersEnableRecordsOff() throws {
        let (session, lines) = makeSession()
        session.setRemoteControl(enabled: true)
        var intents: [Intent] = []
        session.onRemoteControlIntentChanged = { intents.append(Intent(intent: $0, name: $1)) }

        try refuse(remoteControlRequests(lines).last?.id, in: session)

        #expect(intents == [Intent(intent: .off, name: nil)])
    }

    @Test func anErrorReplyToAnAutomaticEnableRecordsNothing() throws {
        let (session, lines) = makeSession()
        session.setRemoteControl(enabled: true, userChosen: false)
        var intents: [Intent] = []
        session.onRemoteControlIntentChanged = { intents.append(Intent(intent: $0, name: $1)) }

        try refuse(remoteControlRequests(lines).last?.id, in: session)

        #expect(intents.isEmpty)
    }

    @Test func anErrorReplyToTheFollowClaudeCodeEnableRecordsNothing() throws {
        let (session, lines) = makeSession()
        session.enableRemoteControlIfClaudeDefaultsOn()
        try replyToInitialize(session, lines, autoEnable: "true")
        var intents: [Intent] = []
        session.onRemoteControlIntentChanged = { intents.append(Intent(intent: $0, name: $1)) }

        try refuse(remoteControlRequests(lines).last?.id, in: session)

        #expect(intents.isEmpty)
    }

    @Test func anAutomaticEnableRecordsOnOnlyWhenItSucceeds() throws {
        let (session, lines) = makeSession()
        var intents: [Intent] = []
        session.onRemoteControlIntentChanged = { intents.append(Intent(intent: $0, name: $1)) }

        session.setRemoteControl(enabled: true, name: "laptop", userChosen: false)
        #expect(intents.isEmpty)
        try accept(remoteControlRequests(lines).last?.id, in: session)

        #expect(intents == [Intent(intent: .on, name: "laptop")])
    }

    @Test func aRefusedAutomaticEnableLeavesTheTabWithNoIntent() throws {
        let (session, lines) = makeSession()
        let tab = TaskTab(kind: .agent, orderIndex: 0)
        session.onRemoteControlIntentChanged = { intent, _ in tab.remoteControlIntent = intent }

        session.setRemoteControl(enabled: true, userChosen: false)
        try refuse(remoteControlRequests(lines).last?.id, in: session)

        #expect(tab.remoteControlIntent == nil)
    }

    @Test func theUsersOffWinsOverAnAutomaticEnableAnsweredAfterIt() throws {
        let (session, lines) = makeSession()
        var intents: [Intent] = []
        session.onRemoteControlIntentChanged = { intents.append(Intent(intent: $0, name: $1)) }

        session.setRemoteControl(enabled: true, userChosen: false)
        let automatic = remoteControlRequests(lines).last?.id
        session.setRemoteControl(enabled: false)
        try accept(automatic, in: session)

        #expect(intents == [Intent(intent: .off, name: nil)])
    }

    @Test func aSessionStoppedForARestartStillRecordsTheUsersChoice() {
        let (session, _) = makeSession()
        session.setRemoteControl(enabled: true)
        var intents: [Intent] = []
        session.onRemoteControlIntentChanged = { intents.append(Intent(intent: $0, name: $1)) }

        _ = session.stopForRestart()
        session.setRemoteControl(enabled: false)

        #expect(intents == [Intent(intent: .off, name: nil)])
    }

    @Test func aRefusalFromAProcessStoppedForARestartRecordsNothing() throws {
        let (session, lines) = makeSession()
        session.setRemoteControl(enabled: true)
        var intents: [Intent] = []
        session.onRemoteControlIntentChanged = { intents.append(Intent(intent: $0, name: $1)) }

        _ = session.stopForRestart()
        try refuse(remoteControlRequests(lines).last?.id, in: session)

        #expect(intents.isEmpty)
    }

    @Test func aStaleErrorReplyRecordsNothing() throws {
        let (session, lines) = makeSession()
        session.setRemoteControl(enabled: true)
        let older = remoteControlRequests(lines).last?.id
        session.setRemoteControl(enabled: true, name: "laptop")
        var intents: [Intent] = []
        session.onRemoteControlIntentChanged = { intents.append(Intent(intent: $0, name: $1)) }

        try refuse(older, in: session)

        #expect(intents.isEmpty)
    }

    @Test func aConnectingBridgeCountsAsOnForAToggle() {
        #expect(RemoteControlState.connecting.isOnOrConnecting)
        #expect(RemoteControlState.connected(RemoteControlLink()).isOnOrConnecting)
        #expect(!RemoteControlState.disconnected.isOnOrConnecting)
        #expect(!RemoteControlState.failed("x").isOnOrConnecting)
    }

    @Test func theIntentPersistsAsItsRawValue() {
        let tab = TaskTab(kind: .agent, orderIndex: 0)
        #expect(tab.remoteControlIntent == nil)
        tab.remoteControlIntent = .off
        #expect(tab.remoteControlIntentRaw == "off")
        tab.remoteControlIntent = nil
        #expect(tab.remoteControlIntentRaw == nil)
    }

    /// The launch re-enables from the tab's intent, so inheriting as well would
    /// send the request twice.
    @Test func aRelaunchedSessionDoesNotInheritRemoteControl() {
        let (previous, _) = makeSession()
        previous.setRemoteControl(enabled: true)
        let (resumed, lines) = makeSession()

        resumed.inherit(from: previous)

        #expect(!lines.all.contains { $0.contains(#""remote_control""#) })
        #expect(resumed.remoteControl == .disconnected)
    }

    @Test func aBulkToggleRecordsTheIntentOfALiveSession() {
        let (session, _) = makeSession()
        let tab = TaskTab(kind: .agent, orderIndex: 0)
        session.onRemoteControlIntentChanged = { intent, _ in tab.remoteControlIntent = intent }
        let endpoint = RemoteControlEndpoint(tab: tab, session: session)

        endpoint?.setEnabledIfNeeded(true)
        #expect(tab.remoteControlIntent == .on)
        endpoint?.setEnabledIfNeeded(false)
        #expect(tab.remoteControlIntent == .off)
    }

    @Test func aBulkToggleTurnsOffATabThatReconnectsOnResume() throws {
        let (session, _) = makeSession()
        session.debugExit(status: 0, errorLine: nil)
        for exited in [session, nil] as [HeadlessSession?] {
            let tab = TaskTab(kind: .agent, orderIndex: 0)
            tab.remoteControlIntent = .on
            tab.remoteControlName = "laptop"
            let endpoint = try #require(RemoteControlEndpoint(tab: tab, session: exited))
            #expect(endpoint.isOn)

            endpoint.setEnabledIfNeeded(true)
            #expect(tab.remoteControlIntent == .on)
            endpoint.setEnabledIfNeeded(false)
            #expect(tab.remoteControlIntent == .off)
            #expect(tab.remoteControlName == nil)
        }
    }

    @Test func aBulkOffBeforeTheInitializeReplyCancelsThePendingEnable() throws {
        let (session, lines) = makeSession()
        session.enableRemoteControlIfClaudeDefaultsOn()
        let tab = TaskTab(kind: .agent, orderIndex: 0)
        session.onRemoteControlIntentChanged = { intent, _ in tab.remoteControlIntent = intent }
        let endpoint = try #require(RemoteControlEndpoint(tab: tab, session: session))
        #expect(!endpoint.isOn)

        endpoint.setEnabledIfNeeded(false)
        try replyToInitialize(session, lines, autoEnable: "true")

        #expect(!remoteControlRequests(lines).contains { $0.enabled })
        #expect(tab.remoteControlIntent == .off)
        #expect(session.remoteControl == .disconnected)
    }

    @Test func aTerminalTabIsNeverABulkEndpoint() {
        let tab = TaskTab(kind: .agent, orderIndex: 0)
        tab.transport = .terminal
        tab.remoteControlIntent = .on
        #expect(RemoteControlEndpoint(tab: tab, session: nil) == nil)
        #expect(!tab.reconnectsRemoteControlOnResume(session: nil))
    }

    /// The decision `/rc` makes before it toggles a live session.
    @Test func onlyAnExitedOrAbsentHeadlessSessionReconnectsOnResume() {
        let (live, _) = makeSession()
        let (exited, _) = makeSession()
        exited.debugExit(status: 0, errorLine: nil)
        let tab = TaskTab(kind: .agent, orderIndex: 0)
        tab.remoteControlIntent = .on
        tab.remoteControlName = "laptop"

        #expect(tab.reconnectsRemoteControlOnResume(session: nil))
        #expect(tab.reconnectsRemoteControlOnResume(session: exited))
        #expect(!tab.reconnectsRemoteControlOnResume(session: live))

        tab.cancelRemoteControlOnResume()
        #expect(tab.remoteControlIntent == .off)
        #expect(tab.remoteControlName == nil)
        #expect(!tab.reconnectsRemoteControlOnResume(session: exited))
    }

    /// Start Fresh leaves a live session with nothing recording its intent.
    @Test func persistingALiveBridgeWritesOnWhenTheTabHasNoIntent() {
        let (session, _) = makeSession()
        session.setRemoteControl(enabled: true, name: "laptop")
        let tab = TaskTab(kind: .agent, orderIndex: 0)

        AgentLauncher.persistLiveSettings(of: session, to: tab)

        #expect(tab.remoteControlIntent == .on)
        #expect(tab.remoteControlName == "laptop")
    }

    @Test func persistingNeverOverridesAnIntent() {
        let (session, _) = makeSession()
        session.setRemoteControl(enabled: true)
        let tab = TaskTab(kind: .agent, orderIndex: 0)
        tab.remoteControlIntent = .off

        AgentLauncher.persistLiveSettings(of: session, to: tab)

        #expect(tab.remoteControlIntent == .off)
    }

    @Test func aBulkToggleSkipsAnExitedTabWithoutAnOnIntent() {
        let (session, _) = makeSession()
        session.debugExit(status: 0, errorLine: nil)
        for intent in [nil, .off] as [RemoteControlIntent?] {
            let tab = TaskTab(kind: .agent, orderIndex: 0)
            tab.remoteControlIntent = intent
            #expect(RemoteControlEndpoint(tab: tab, session: session) == nil)
            #expect(RemoteControlEndpoint(tab: tab, session: nil) == nil)
        }
    }

    @Test func theNewSessionSettingFollowsClaudeCodeByDefaultAndPersists() {
        let defaults = ScratchDefaults.make(suiteName: "RemoteControlIntentTests-\(UUID().uuidString)")!
        #expect(AppSettings(defaults: defaults).newSessionRemoteControl == .followClaudeCode)
        AppSettings(defaults: defaults).newSessionRemoteControl = .off
        #expect(AppSettings(defaults: defaults).newSessionRemoteControl == .off)
    }

    private func atLaunch(
        _ intent: RemoteControlIntent?,
        isNewSession: Bool,
        setting: NewSessionRemoteControl
    ) -> AgentLauncher.RemoteControlAtLaunch {
        AgentLauncher.remoteControlAtLaunch(
            intent: intent,
            isNewSession: isNewSession,
            setting: setting
        )
    }

    private func replyToInitialize(_ session: HeadlessSession, _ lines: Lines, autoEnable: String) throws {
        try replyToInitialize(session, lines, field: #""remote_control_auto_enable":"# + autoEnable + ",")
    }

    /// `field` is spliced into the reply ahead of a field every reply carries.
    private func replyToInitialize(_ session: HeadlessSession, _ lines: Lines, field: String) throws {
        session.debugSendInitialize()
        let sent = try #require(lines.all.last { $0.contains(#""initialize""#) })
        let object = try #require(try JSONSerialization.jsonObject(with: Data(sent.utf8)) as? [String: Any])
        let requestID = try #require(object["request_id"] as? String)
        let reply = #"{"type":"control_response","response":{"subtype":"success","request_id":""# + requestID
            + #"","response":{"# + field + #""remote_control_available":true}}}"#
        session.handle(try #require(StreamJSONDecoder.decode(line: reply)))
    }

    private func remoteControlRequests(_ lines: Lines) -> [(id: String, enabled: Bool)] {
        lines.all.compactMap { line in
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let request = object["request"] as? [String: Any],
                  request["subtype"] as? String == "remote_control",
                  let id = object["request_id"] as? String,
                  let enabled = request["enabled"] as? Bool
            else { return nil }
            return (id, enabled)
        }
    }

    private func accept(_ requestID: String?, in session: HeadlessSession) throws {
        let requestID = try #require(requestID)
        let reply = #"{"type":"control_response","response":{"subtype":"success","request_id":""# + requestID + #"","response":{}}}"#
        session.handle(try #require(StreamJSONDecoder.decode(line: reply)))
    }

    private func refuse(_ requestID: String?, in session: HeadlessSession) throws {
        let requestID = try #require(requestID)
        let reply = #"{"type":"control_response","response":{"subtype":"error","request_id":""# + requestID + #"","error":"not allowed"}}"#
        session.handle(try #require(StreamJSONDecoder.decode(line: reply)))
    }

    private func bridgeState(_ state: String) throws -> StreamJSONMessage {
        let line = #"{"type":"system","subtype":"bridge_state","state":""# + state + #"","uuid":"u"}"#
        return try #require(StreamJSONDecoder.decode(line: line))
    }

    private func bridge(_ state: String) -> BridgeState? {
        guard case .bridgeState(let bridge) = try? bridgeState(state) else { return nil }
        return bridge
    }

    private struct Intent: Equatable {
        let intent: RemoteControlIntent
        let name: String?
    }

    private final class Lines {
        var all: [String] = []
    }

    private func makeSession(
        cache: ClaudeRemoteControlDefault = ClaudeRemoteControlDefault(defaults: nil)
    ) -> (HeadlessSession, Lines) {
        let engine = StatusEngine(backgroundTasks: BackgroundTaskTracker())
        let session = HeadlessSession(
            tabID: UUID(),
            taskID: UUID(),
            statusEngine: engine,
            claudeRemoteControlDefault: cache
        )
        engine.register(tabID: session.tabID, taskID: session.taskID)
        let lines = Lines()
        session.debugLineSink = { lines.all.append($0) }
        return (session, lines)
    }
}
