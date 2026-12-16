import Foundation
import Testing

@testable import Plume

/// A tab's Remote Control intent is on, off, or never chosen. The user's
/// choice and an unrecoverable failure (`policy_disabled`, an error reply) set
/// it. A transient `failed` bridge and a process exit leave it alone, and a
/// retired session never writes it. The new-session setting decides only for
/// a tab with no intent, and never for a resume or a child. A bulk toggle
/// counts an exited tab with an `on` intent as on, and turning it off writes
/// `off`.
@MainActor
struct RemoteControlIntentTests {
    @Test(arguments: [false, true], [false, true])
    func anOnOrOffIntentAlwaysWins(isNewSession: Bool, settingOn: Bool) {
        for isChild in [false, true] {
            #expect(shouldTurnOn(.on, isNewSession: isNewSession, isChild: isChild, settingOn: settingOn))
            #expect(!shouldTurnOn(.off, isNewSession: isNewSession, isChild: isChild, settingOn: settingOn))
        }
    }

    @Test func withNoIntentOnlyANewSessionTheUserStartedTakesTheSetting() {
        #expect(shouldTurnOn(nil, isNewSession: true, isChild: false, settingOn: true))
        #expect(!shouldTurnOn(nil, isNewSession: true, isChild: false, settingOn: false))
        #expect(!shouldTurnOn(nil, isNewSession: false, isChild: false, settingOn: true))
        #expect(!shouldTurnOn(nil, isNewSession: true, isChild: true, settingOn: true))
        #expect(!shouldTurnOn(nil, isNewSession: false, isChild: true, settingOn: true))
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

    @Test func anErrorReplyRecordsOff() throws {
        let (session, lines) = makeSession()
        session.setRemoteControl(enabled: true)
        let sent = try #require(lines.all.last { $0.contains(#""remote_control""#) })
        let object = try #require(try JSONSerialization.jsonObject(with: Data(sent.utf8)) as? [String: Any])
        let requestID = try #require(object["request_id"] as? String)
        var intents: [Intent] = []
        session.onRemoteControlIntentChanged = { intents.append(Intent(intent: $0, name: $1)) }

        let reply = #"{"type":"control_response","response":{"subtype":"error","request_id":""# + requestID + #"","error":"not allowed"}}"#
        session.handle(try #require(StreamJSONDecoder.decode(line: reply)))

        #expect(intents == [Intent(intent: .off, name: nil)])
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

    @Test func theNewSessionSettingDefaultsToOffAndPersists() {
        let defaults = UserDefaults(suiteName: "RemoteControlIntentTests-\(UUID().uuidString)")!
        #expect(!AppSettings(defaults: defaults).turnsOnRemoteControlForNewSessions)
        AppSettings(defaults: defaults).turnsOnRemoteControlForNewSessions = true
        #expect(AppSettings(defaults: defaults).turnsOnRemoteControlForNewSessions)
    }

    private func shouldTurnOn(
        _ intent: RemoteControlIntent?,
        isNewSession: Bool,
        isChild: Bool,
        settingOn: Bool
    ) -> Bool {
        AgentLauncher.shouldTurnOnRemoteControl(
            intent: intent,
            isNewSession: isNewSession,
            isChild: isChild,
            settingOn: settingOn
        )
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

    private func makeSession() -> (HeadlessSession, Lines) {
        let engine = StatusEngine(backgroundTasks: BackgroundTaskTracker())
        let session = HeadlessSession(tabID: UUID(), taskID: UUID(), statusEngine: engine)
        engine.register(tabID: session.tabID, taskID: session.taskID)
        let lines = Lines()
        session.debugLineSink = { lines.all.append($0) }
        return (session, lines)
    }
}
