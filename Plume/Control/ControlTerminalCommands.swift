#if DEBUG
import Foundation
import GhosttyTerminal
import SwiftData

/// Names a terminal tab by `tabID`, or by a substring of its title. `text`
/// is what `terminal.paste` sends; `enter` presses Return after it.
nonisolated struct TerminalParams: Decodable, Equatable {
    var tabID: UUID?
    var label: String?
    var text: String?
    var enter: Bool?
}

nonisolated struct TerminalResult: Encodable, Equatable {
    let tabID: UUID
    /// The whole screen, scrollback included, as plain text.
    var text: String?
    let title: String
    let hasExited: Bool
    let bellCount: Int
    let foregroundPid: Int32?
}

/// `terminal.read` and `terminal.paste`: a terminal's grid is drawn by Metal,
/// so neither `readText` nor `setValue` can reach it.
@MainActor
enum ControlTerminalCommands {
    static func read(_ params: TerminalParams, in context: ModelContext) throws -> TerminalResult {
        let session = try session(params, in: context)
        guard let text = session.screenText() else {
            throw ControlError.notFound("a sized surface for tab \(session.id)")
        }
        return result(for: session, text: text)
    }

    static func paste(_ params: TerminalParams, in context: ModelContext) throws -> TerminalResult {
        guard let text = params.text else { throw ControlError.badParams("terminal.paste needs text") }
        let session = try session(params, in: context)
        if !text.isEmpty, !session.state.paste(text: text) {
            throw ControlError.notFound("a surface for tab \(session.id)")
        }
        if params.enter == true, !session.state.sendKey(.enter) {
            throw ControlError.notFound("a surface for tab \(session.id)")
        }
        return result(for: session, text: nil)
    }

    private static func session(_ params: TerminalParams, in context: ModelContext) throws -> TerminalSession {
        let tasks = try ControlTabCommands.liveTasks(in: context)
        let tab = try ControlTabCommands.tab(id: params.tabID, label: params.label, among: tasks)
        guard let session = SurfaceManager.shared.existingSession(for: tab.id) else {
            throw ControlError.notFound("a terminal session for tab \(tab.id)")
        }
        return session
    }

    private static func result(for session: TerminalSession, text: String?) -> TerminalResult {
        TerminalResult(
            tabID: session.id,
            text: text,
            title: session.title,
            hasExited: session.hasExited,
            bellCount: session.bellCount,
            foregroundPid: session.foregroundPid
        )
    }
}
#endif
