import Foundation
import Testing

@testable import Plume

/// The tab's Remote Control flag follows only what the user asks for, so a
/// resume turns the bridge back on after an exit or a failure, and the
/// new-session setting never republishes a resumed conversation.
@MainActor
struct RemoteControlIntentTests {
    @Test func aResumedSessionFollowsTheTabsFlag() {
        #expect(AgentLauncher.shouldTurnOnRemoteControl(tabIsOn: true, isNewSession: false, settingOn: false))
        #expect(!AgentLauncher.shouldTurnOnRemoteControl(tabIsOn: false, isNewSession: false, settingOn: true))
    }

    @Test func aNewSessionFollowsTheSettingOrTheTab() {
        #expect(AgentLauncher.shouldTurnOnRemoteControl(tabIsOn: false, isNewSession: true, settingOn: true))
        #expect(AgentLauncher.shouldTurnOnRemoteControl(tabIsOn: true, isNewSession: true, settingOn: false))
        #expect(!AgentLauncher.shouldTurnOnRemoteControl(tabIsOn: false, isNewSession: true, settingOn: false))
    }

    @Test func turningRemoteControlOnOrOffReportsTheIntent() {
        let (session, _) = makeSession()
        var intents: [Intent] = []
        session.onRemoteControlIntentChanged = { intents.append(Intent(enabled: $0, name: $1)) }

        session.setRemoteControl(enabled: true, name: "laptop")
        session.setRemoteControl(enabled: false)

        #expect(intents == [Intent(enabled: true, name: "laptop"), Intent(enabled: false, name: nil)])
    }

    @Test func anExitOrAFailedBridgeLeavesTheIntentAlone() throws {
        let (session, _) = makeSession()
        session.setRemoteControl(enabled: true)
        var intents: [Intent] = []
        session.onRemoteControlIntentChanged = { intents.append(Intent(enabled: $0, name: $1)) }

        let failed = #"{"type":"system","subtype":"bridge_state","state":"failed","detail":"x","uuid":"u"}"#
        session.handle(try #require(StreamJSONDecoder.decode(line: failed)))
        session.debugExit(status: 1, errorLine: nil)

        #expect(session.remoteControl == .disconnected)
        #expect(intents.isEmpty)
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
