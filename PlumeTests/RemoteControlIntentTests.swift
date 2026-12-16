import Foundation
import Testing

@testable import Plume

/// The tab's Remote Control flag follows what the user asks for and clears
/// when the bridge fails, so a resume turns the bridge back on after an exit.
/// The new-session setting never applies to a resume, a fork or a child.
@MainActor
struct RemoteControlIntentTests {
    @Test func aResumedSessionFollowsTheTabsFlag() {
        #expect(shouldTurnOn(tabIsOn: true, isNewSession: false, settingOn: false))
        #expect(!shouldTurnOn(tabIsOn: false, isNewSession: false, settingOn: true))
    }

    @Test func aNewSessionFollowsTheSettingOrTheTab() {
        #expect(shouldTurnOn(tabIsOn: false, isNewSession: true, settingOn: true))
        #expect(shouldTurnOn(tabIsOn: true, isNewSession: true, settingOn: false))
        #expect(!shouldTurnOn(tabIsOn: false, isNewSession: true, settingOn: false))
    }

    @Test func aChildSessionIgnoresTheSettingButKeepsItsOwnFlag() {
        #expect(!shouldTurnOn(tabIsOn: false, isNewSession: true, isChild: true, settingOn: true))
        #expect(shouldTurnOn(tabIsOn: true, isNewSession: false, isChild: true, settingOn: false))
    }

    @Test func turningRemoteControlOnOrOffReportsTheIntent() {
        let (session, _) = makeSession()
        var intents: [Intent] = []
        session.onRemoteControlIntentChanged = { intents.append(Intent(enabled: $0, name: $1)) }

        session.setRemoteControl(enabled: true, name: "laptop")
        session.setRemoteControl(enabled: false)

        #expect(intents == [Intent(enabled: true, name: "laptop"), Intent(enabled: false, name: nil)])
    }

    @Test func aProcessExitLeavesTheIntentAlone() {
        let (session, _) = makeSession()
        session.setRemoteControl(enabled: true)
        var intents: [Intent] = []
        session.onRemoteControlIntentChanged = { intents.append(Intent(enabled: $0, name: $1)) }

        session.debugExit(status: 1, errorLine: nil)

        #expect(session.remoteControl == .disconnected)
        #expect(intents.isEmpty)
    }

    @Test func aFailedBridgeClearsTheIntent() throws {
        let (session, _) = makeSession()
        session.setRemoteControl(enabled: true, name: "laptop")
        var intents: [Intent] = []
        session.onRemoteControlIntentChanged = { intents.append(Intent(enabled: $0, name: $1)) }

        let failed = #"{"type":"system","subtype":"bridge_state","state":"failed","detail":"x","uuid":"u"}"#
        session.handle(try #require(StreamJSONDecoder.decode(line: failed)))

        #expect(intents == [Intent(enabled: false, name: nil)])
    }

    @Test func anErrorReplyClearsTheIntent() throws {
        let (session, lines) = makeSession()
        session.setRemoteControl(enabled: true)
        let sent = try #require(lines.all.last { $0.contains(#""remote_control""#) })
        let object = try #require(try JSONSerialization.jsonObject(with: Data(sent.utf8)) as? [String: Any])
        let requestID = try #require(object["request_id"] as? String)
        var intents: [Intent] = []
        session.onRemoteControlIntentChanged = { intents.append(Intent(enabled: $0, name: $1)) }

        let reply = #"{"type":"control_response","response":{"subtype":"error","request_id":""# + requestID + #"","error":"not allowed"}}"#
        session.handle(try #require(StreamJSONDecoder.decode(line: reply)))

        #expect(intents == [Intent(enabled: false, name: nil)])
    }

    /// The launch re-enables from the tab's flag, so inheriting as well would
    /// send the request twice.
    @Test func aRelaunchedSessionDoesNotInheritRemoteControl() {
        let (previous, _) = makeSession()
        previous.setRemoteControl(enabled: true)
        let (resumed, lines) = makeSession()

        resumed.inherit(from: previous)

        #expect(!lines.all.contains { $0.contains(#""remote_control""#) })
        #expect(resumed.remoteControl == .disconnected)
    }

    @Test func theNewSessionSettingDefaultsToOffAndPersists() {
        let defaults = UserDefaults(suiteName: "RemoteControlIntentTests-\(UUID().uuidString)")!
        #expect(!AppSettings(defaults: defaults).turnsOnRemoteControlForNewSessions)
        AppSettings(defaults: defaults).turnsOnRemoteControlForNewSessions = true
        #expect(AppSettings(defaults: defaults).turnsOnRemoteControlForNewSessions)
    }

    private func shouldTurnOn(
        tabIsOn: Bool,
        isNewSession: Bool,
        isChild: Bool = false,
        settingOn: Bool
    ) -> Bool {
        AgentLauncher.shouldTurnOnRemoteControl(
            tabIsOn: tabIsOn,
            isNewSession: isNewSession,
            isChild: isChild,
            settingOn: settingOn
        )
    }

    private struct Intent: Equatable {
        let enabled: Bool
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
