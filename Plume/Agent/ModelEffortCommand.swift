import Foundation

/// Parses a model ID into a display label, so an ID this build has never
/// hardcoded — one only the CLI reports, in a stream event or `system/init`
/// — still gets a readable name instead of falling back to the raw string
/// everywhere it's shown.
nonisolated enum ModelDisplayName {
    /// `claude-opus-5-5[1m]` → `"Opus 5.5"`, `claude-haiku-4-5-20251001` →
    /// `"Haiku 4.5"`. Returns `id` unchanged when it doesn't fit the pattern:
    /// a family word followed by digit-only version components, optionally
    /// a trailing date stamp, optionally a bracketed suffix.
    static func parse(_ id: String) -> String {
        var body = id
        if let bracketStart = body.firstIndex(of: "[") {
            body = String(body[..<bracketStart])
        }

        var parts = body.split(separator: "-").map(String.init)
        guard !parts.isEmpty else { return id }

        if parts.first == "claude" { parts.removeFirst() }
        guard let family = parts.first, family.allSatisfy(\.isLetter) else { return id }
        parts.removeFirst()

        // A trailing run of 8+ digits is a date stamp (YYYYMMDD), not a version.
        if let last = parts.last, last.count >= 8, last.allSatisfy(\.isNumber) {
            parts.removeLast()
        }

        guard parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else { return id }

        let familyLabel = family.prefix(1).uppercased() + family.dropFirst().lowercased()
        let versionLabel = parts.joined(separator: ".")
        return versionLabel.isEmpty ? familyLabel : "\(familyLabel) \(versionLabel)"
    }
}

/// A model this UI can switch a running session to.
///
/// A struct rather than an enum because the set of models is open: the CLI
/// accepts any ID its backend knows, and the menu offers an "Other…" field for
/// one this build has never heard of. `id` is what `--model` and the
/// `set_model` control request carry; `label` is what the menu shows.
nonisolated struct AgentModel: Identifiable, Hashable, Sendable {
    let id: String
    let label: String

    init(id: String, label: String) {
        self.id = id
        self.label = label
    }

    /// A model named only by its CLI ID, for one that isn't in `selectable`.
    /// The label is parsed from the ID rather than hardcoded, so an ID this
    /// build has never seen still gets a readable name.
    init(unrecognizedID id: String) {
        self.init(id: id, label: ModelDisplayName.parse(id))
    }

    /// A preset whose label is derived from its own ID, with an optional
    /// context-window suffix appended.
    private init(id: String, contextSuffix: String? = nil) {
        let parsed = ModelDisplayName.parse(id)
        self.init(id: id, label: contextSuffix.map { "\(parsed) \($0)" } ?? parsed)
    }

    /// A top-level menu entry: sends the CLI's own alias and shows the bare
    /// family name, letting the CLI resolve the current version.
    private init(alias: String, label: String) {
        self.init(id: alias, label: label)
    }

    var token: String { id }

    /// The context window this model implies before any turn has reported
    /// the real one. Haiku 4.5 is 200K, and Opus 4.6 is unless its ID carries
    /// `[1m]`; the other models measured in docs/headless-protocol.md are 1M.
    /// Nil for a model this build has never heard of.
    var nominalContextWindow: Int? {
        let reported = id.lowercased()
        let isSuffixed = reported.hasSuffix(AgentModel.contextSuffix)
        let bare = isSuffixed ? String(reported.dropLast(AgentModel.contextSuffix.count)) : reported
        if bare.hasPrefix("claude-haiku-4-5") { return 200_000 }
        if bare == "claude-opus-4-6" { return isSuffixed ? 1_000_000 : 200_000 }
        return AgentModel.oneMillionTokenIDs.contains(bare) ? 1_000_000 : nil
    }

    /// The effort levels Claude Code takes for this model, for when its
    /// catalog doesn't say.
    var presumedClaudeEfforts: [AgentEffort] {
        let all = AgentProviderKind.claudeCode.efforts
        let id = id.lowercased()
        if id.hasPrefix("claude-haiku-4-5") { return [] }
        if id.hasPrefix("claude-opus-4-6") || id.hasPrefix("claude-sonnet-4-6") { return all.filter { $0 != .xhigh } }
        return all
    }

    private static let oneMillionTokenIDs: Set<String> = [
        "opus", "fable", "sonnet", "haiku", "opusplan",
        "claude-opus-5-6", "claude-opus-5-5", "claude-opus-5", "claude-opus-4-8", "claude-opus-4-7",
        "claude-fable-5-2", "claude-fable-5-1", "claude-fable-5",
        "claude-sonnet-5-6", "claude-sonnet-5-5", "claude-sonnet-5",
        "claude-haiku-5-5",
    ]

    // MARK: - Presets

    /// The composer's top-level menu. Each sends the CLI's own alias and
    /// shows the bare family name; the CLI picks the current version, so
    /// Plume tracks no version for this path. The CLI refuses `haiku[1m]`, so
    /// Haiku sends the plain alias. See "Model aliases" in
    /// docs/headless-protocol.md.
    static let fable = AgentModel(alias: "fable", label: "Fable")
    static let opus = AgentModel(alias: "opus[1m]", label: "Opus")
    static let sonnet = AgentModel(alias: "sonnet[1m]", label: "Sonnet")
    static let haiku = AgentModel(alias: "haiku", label: "Haiku")

    /// Explicit versioned IDs the "More" submenu offers.
    static let opus5dot6 = AgentModel(id: "claude-opus-5-6")
    static let opus5dot5 = AgentModel(id: "claude-opus-5-5")
    static let opus5 = AgentModel(id: "claude-opus-5")
    static let sonnet5dot6 = AgentModel(id: "claude-sonnet-5-6")
    static let sonnet5dot5 = AgentModel(id: "claude-sonnet-5-5")
    static let sonnet5 = AgentModel(id: "claude-sonnet-5")
    static let fable5dot2 = AgentModel(id: "claude-fable-5-2")
    static let fable5dot1 = AgentModel(id: "claude-fable-5-1")
    static let fable5 = AgentModel(id: "claude-fable-5")
    static let haiku5dot5 = AgentModel(id: "claude-haiku-5-5")
    static let haiku4dot5At200K = AgentModel(id: "claude-haiku-4-5-20251001")

    /// Versioned presets for when Claude Code cannot report its catalog.
    static let more: [AgentModel] = [
        opus5dot6,
        opus5dot5,
        opus5,
        sonnet5dot6,
        sonnet5dot5,
        sonnet5,
        fable5dot2,
        fable5dot1,
        fable5,
        haiku5dot5,
        haiku4dot5At200K
    ]

    /// Everything the menu can offer, top-level items first.
    static let selectable: [AgentModel] = familyAliases + more

    private static let familyAliases: [AgentModel] = [fable, opus, sonnet, haiku]

    static let codexSelectable: [AgentModel] = [
        AgentModel(id: "gpt-6-astra", label: "Astra"),
        AgentModel(id: "gpt-5.6-sol", label: "Sol"),
        AgentModel(id: "gpt-5.6-terra", label: "Terra"),
        AgentModel(id: "gpt-5.6-luna", label: "Luna"),
        AgentModel(id: "gpt-5.5", label: "GPT-5.5"),
        AgentModel(id: "gpt-5.4-mini", label: "GPT-5.4 mini")
    ]

    static let antigravitySelectable: [AgentModel] = [
        AgentModel(id: "gemini-4-neon", label: "Gemini Neon"),
        AgentModel(id: "gemini-4-carbon", label: "Gemini Carbon"),
        AgentModel(id: "gemini-helium", label: "Gemini Helium"),
        AgentModel(id: "gemini-4-hydrogen", label: "Gemini Hydrogen")
    ]

    // MARK: - Recognition

    /// Maps a transcript- or statusline-reported model string onto a
    /// selection, so the composer can show the resolved version once a
    /// session reports it rather than the bare alias it was launched with.
    ///
    /// An exact ID match wins. Otherwise a short alias or a bare ID matches a
    /// versioned "More" entry, stripping a `[1m]` suffix first — no preset
    /// has a distinct 1M sibling, so a stored `haiku[1m]` (from an older
    /// release, or the long-context beta this subscription can't use) lands
    /// on the same entry a bare `haiku` does. An unfamiliar ID comes back as
    /// itself rather than nil, so the control can display what the session
    /// actually runs on.
    static func recognizing(_ reported: String) -> AgentModel? {
        let trimmed = reported.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        if let exact = preset(withID: trimmed) {
            return exact
        }
        let bare = trimmed.hasSuffix(contextSuffix) ? String(trimmed.dropLast(contextSuffix.count)) : trimmed
        if let base = aliases[bare.lowercased()] ?? preset(withID: bare) {
            return base
        }
        return AgentModel(unrecognizedID: trimmed)
    }

    static func recognizing(_ reported: String, provider: AgentProviderKind) -> AgentModel? {
        let trimmed = reported.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        switch provider {
        case .claudeCode:
            return recognizing(trimmed)
        case .codex:
            return codexSelectable.first { $0.id.caseInsensitiveCompare(trimmed) == .orderedSame }
                ?? AgentModel(unrecognizedID: trimmed)
        case .antigravity:
            return antigravitySelectable.first { $0.id.caseInsensitiveCompare(trimmed) == .orderedSame }
                ?? AgentModel(unrecognizedID: trimmed)
        }
    }

    /// The model to launch for a name someone asked for. Unlike `recognizing`,
    /// a bare family name stays an alias, so the CLI picks its current version.
    static func requested(_ name: String, provider: AgentProviderKind) -> AgentModel? {
        let family = name.trimmingCharacters(in: .whitespaces)
        if provider == .claudeCode,
           let alias = familyAliases.first(where: { $0.label.caseInsensitiveCompare(family) == .orderedSame }) {
            return alias
        }
        return recognizing(name, provider: provider)
    }

    /// Short names and display strings the CLI or a statusline may report in
    /// place of a full ID, each mapped to the model a bare `--model` of that
    /// name runs on.
    private static let aliases: [String: AgentModel] = [
        "fable": .fable5dot2, "fable 5.2": .fable5dot2, "fable 5.1": .fable5dot1, "fable 5": .fable5,
        "opus": .opus5dot6, "opus 5.6": .opus5dot6, "opus 5.5": .opus5dot5, "opus 5": .opus5,
        "sonnet": .sonnet5dot6, "sonnet 5.6": .sonnet5dot6, "sonnet 5.5": .sonnet5dot5, "sonnet 5": .sonnet5,
        "haiku": .haiku5dot5, "haiku 5.5": .haiku5dot5, "haiku 4.5": .haiku4dot5At200K
    ]

    private static let contextSuffix = "[1m]"

    private static func preset(withID id: String) -> AgentModel? {
        selectable.first { $0.id.caseInsensitiveCompare(id) == .orderedSame }
    }
}

/// A reasoning effort value advertised by an agent.
///
/// Claude currently uses the six values in `allCases`, while Codex's schema
/// deliberately leaves the vocabulary open and advertises values per model.
/// Keep the familiar static presets for Claude and let a live provider carry
/// a value this build has never seen without dropping it or substituting a
/// different effort.
nonisolated struct AgentEffort: RawRepresentable, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    let rawValue: String

    init(rawValue: String) {
        self.rawValue = rawValue
    }

    static let low = AgentEffort(rawValue: "low")
    static let medium = AgentEffort(rawValue: "medium")
    static let high = AgentEffort(rawValue: "high")
    static let xhigh = AgentEffort(rawValue: "xhigh")
    static let max = AgentEffort(rawValue: "max")
    static let ultra = AgentEffort(rawValue: "ultra")

    static let allCases: [AgentEffort] = [.low, .medium, .high, .xhigh, .max, .ultra]

    var id: String { rawValue }

    var token: String { rawValue }

    var label: String {
        switch rawValue {
        case "low": return "Low"
        case "medium": return "Medium"
        case "high": return "High"
        case "xhigh": return "X-High"
        case "max": return "Max"
        case "ultra": return "Ultra"
        default: return rawValue
        }
    }

    /// The highest of `levels` at or below this one, as Claude Code picks for
    /// a level the model lacks, or else the lowest. Nil when there are none.
    func closest(in levels: [AgentEffort]) -> AgentEffort? {
        guard !levels.contains(self) else { return self }
        let ranked = Self.allCases.filter(levels.contains)
        let rank = Self.allCases.firstIndex(of: self) ?? 0
        return ranked.last { (Self.allCases.firstIndex(of: $0) ?? 0) <= rank } ?? ranked.first
    }

    /// Raw-string Codable keeps persistence compatible with a raw enum.
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(String.self))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    /// Maps a transcript- or statusline-reported effort string back to an
    /// option. Codex may report a value outside Claude's known presets, so an
    /// unfamiliar non-empty value remains selectable instead of becoming nil.
    static func recognizing(_ reported: String) -> AgentEffort? {
        let value = reported.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        return AgentEffort(rawValue: value)
    }
}

/// Builds the slash-command lines `ChatComposer`/`TerminalSession.submit`
/// sends to change a running session's model or effort — both take effect
/// for that session only.
///
/// A model ID can come from the menu's free-text "Other…" field, which
/// rejects a whitespace-bearing one through `sanitizedToken(_:)` before it
/// ever becomes an `AgentModel`. `setModel` re-checks anyway, since a line
/// pasted into a terminal is the one place an injected newline would matter.
nonisolated enum ModelEffortCommand {
    enum InvalidTokenError: Error, Equatable {
        case containsWhitespaceOrNewline(String)
    }

    static func setModel(_ model: AgentModel) -> String {
        guard let token = try? sanitizedToken(model.token) else { return "/model" }
        return "/model \(token)"
    }

    static func setEffort(_ effort: AgentEffort) -> String {
        "/effort \(effort.token)"
    }

    /// The level in a message that is only `/effort <level>`. Claude Code
    /// ignores the level's case and the spaces around it.
    static func claudeEffort(in text: String) -> AgentEffort? {
        let words = text.split(whereSeparator: \.isWhitespace)
        guard words.count == 2, words[0] == "/effort" else { return nil }
        let effort = AgentEffort(rawValue: words[1].lowercased())
        return AgentProviderKind.claudeCode.efforts.contains(effort) ? effort : nil
    }

    /// Rejects a token containing whitespace or a newline, which could
    /// otherwise inject a second line into the terminal after the command.
    static func sanitizedToken(_ token: String) throws -> String {
        guard token.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            throw InvalidTokenError.containsWhitespaceOrNewline(token)
        }
        return token
    }
}
