import Foundation

enum CodexComposerCommand: Equatable {
    case sideQuestion(String)
    case remoteControl
    case addDirectory(String)
    case compact
    case invalid(String)

    static let commands = [
        SlashCommand(name: "btw", description: "Ask about completed turns in a side chat", argumentHint: "<question>", isPlumeProvided: true),
        SlashCommand(name: "rc", description: "Toggle Codex Remote Control", argumentHint: "", isPlumeProvided: true),
        SlashCommand(name: "add-dir", description: "Let this conversation reach another folder", argumentHint: "[path]", isPlumeProvided: true),
        SlashCommand(name: "compact", description: "Summarize the conversation to free up context", argumentHint: "", isPlumeProvided: true)
    ]

    static func completions(prefix: String, skills: [CodexSkill]?) -> [SlashCommand] {
        guard prefix == "$" else { return commands }
        guard let skills else { return [] }
        let names = Set(skills.map(\.name))
        return skills.map(\.command) + commands.filter { !names.contains($0.name) }
    }

    static func resolve(_ text: String, skills: [CodexSkill]?) -> Self? {
        let trimmed = text.drop(while: \.isWhitespace)
        let command = trimmed.hasPrefix("/") ? trimmed : text[...]
        guard let prefix = command.first, prefix == "$" || prefix == "/" else { return nil }
        let token = command.prefix { !$0.isWhitespace }
        let name = String(token.dropFirst())
        guard commands.contains(where: { $0.name == name }) else { return nil }
        if prefix == "$" {
            guard let skills else { return .invalid("Use /\(name) until Codex skills load.") }
            guard !skills.contains(where: { $0.name == name }) else { return nil }
        }
        let argument = command.dropFirst(token.count).trimmingCharacters(in: .whitespacesAndNewlines)
        switch name {
        case "btw":
            guard !argument.isEmpty else { return .invalid("Enter a question after \(token).") }
            guard argument.utf8.count <= CodexSideQuestion.questionBytes else {
                return .invalid("Shorten the side question to 4,000 bytes.")
            }
            return .sideQuestion(argument)
        case "add-dir":
            guard !argument.contains(where: \.isNewline) else { return .invalid("Enter one folder path.") }
            return .addDirectory(PlumeSlashCommand.unquoted(argument))
        case "compact", "rc":
            guard argument.isEmpty else { return .invalid("\(token) takes no arguments.") }
            return name == "compact" ? .compact : .remoteControl
        default:
            return nil
        }
    }
}
