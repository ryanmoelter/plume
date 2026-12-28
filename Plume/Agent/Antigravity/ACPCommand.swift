import Foundation

/// Builds the argv, environment, and prompt rule for an Antigravity ACP subprocess.
///
/// `AgentProcess` wraps these arguments in a login shell so `agy` is resolved
/// from the user's shell `PATH` even when Plume is launched from Finder.
nonisolated enum ACPCommand {
    static let autoCompactOverrideEnvironmentKey = "AGY_CLI_AUTO_COMPACT_OVERRIDE"
    private static let maxAutoCompactTokensString = String(UInt32.max)

    /// Argv passed to `AgentProcess.start(...)`.
    ///
    /// When `autoCompactOverride` is valid, prefixes `env AGY_CLI_AUTO_COMPACT_OVERRIDE=...`
    /// so Plume's Settings value takes precedence even if the user's login shell rc
    /// exports a different value when `AgentProcess` runs `$SHELL -lic`.
    static func arguments(
        autoCompactOverride: String? = nil,
        additionalDirectories: [String] = []
    ) -> [String] {
        var argv = [AgentProviderKind.antigravity.cliCommand, "acp"]
        for directory in additionalDirectories where !directory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            argv.append("--add-dir")
            argv.append(directory)
        }
        if let autoCompactOverride,
           let validated = validatedAutoCompactOverride(autoCompactOverride) {
            argv = ["env", "\(autoCompactOverrideEnvironmentKey)=\(validated)"] + argv
        }
        return argv
    }

    /// Environment for a tab-scoped `agy acp` process, inheriting Plume's
    /// marker, CLI helper path, socket path, bundle ID, task ID, and tab ID.
    ///
    /// When `autoCompactOverride` is `nil`, reads
    /// `AppSettings.shared.antigravityAutoCompactOverride`.
    @MainActor
    static func environment(
        taskID: UUID?,
        tabID: UUID,
        isSubagent: Bool = false,
        autoCompactOverride: String? = nil
    ) -> [String: String] {
        environment(
            taskID: taskID,
            tabID: tabID,
            isSubagent: isSubagent,
            socketPath: CLIServer.shared.socketPath,
            bundleID: Bundle.main.bundleIdentifier,
            autoCompactOverride: autoCompactOverride ?? AppSettings.shared.antigravityAutoCompactOverride
        )
    }

    /// Pure variant for tests and callers supplying an explicit socket and bundle ID.
    static func environment(
        taskID: UUID?,
        tabID: UUID,
        isSubagent: Bool = false,
        socketPath: String?,
        bundleID: String?,
        autoCompactOverride: String? = nil
    ) -> [String: String] {
        var environment = LoginShellCommand.plumeEnvironment(
            taskID: taskID,
            tabID: tabID,
            socketPath: socketPath,
            bundleID: bundleID,
            isSubagent: isSubagent
        )
        if let autoCompactOverride,
           let validated = validatedAutoCompactOverride(autoCompactOverride) {
            environment[autoCompactOverrideEnvironmentKey] = validated
        }
        return environment
    }

    /// Validates an `AGY_CLI_AUTO_COMPACT_OVERRIDE` value using `agy`'s exact grammar
    /// (`store.AutoCompactOverrideSpec` / `parseOverrideTokens`):
    /// - Percentage (`<unsigned-decimal>%`): `0 < pct <= 100`.
    /// - Shorthand (`<unsigned-decimal>K`/`k` or `M`/`m`, decimal multipliers
    ///   `1_000` / `1_000_000`): floored value in `1...UInt32.max`.
    /// - Raw unsigned base-10 integer: value in `1...UInt32.max`.
    ///
    /// Returns the trimmed input string when valid, or `nil` when empty or invalid.
    static func validatedAutoCompactOverride(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let last = trimmed.last else { return nil }

        switch last {
        case "%":
            guard let (intPart, fracPart) = parseUnsignedDecimal(trimmed.dropLast()) else {
                return nil
            }
            let isPositive = !intPart.isEmpty || !fracPart.isEmpty
            let isAtMost100 = intPart.count < 3 || (intPart == "100" && fracPart.isEmpty)
            return isPositive && isAtMost100 ? trimmed : nil

        case "K", "k":
            guard isValidScaledTokenCount(trimmed.dropLast(), decimalScale: 3) else { return nil }
            return trimmed

        case "M", "m":
            guard isValidScaledTokenCount(trimmed.dropLast(), decimalScale: 6) else { return nil }
            return trimmed

        default:
            guard isAllASCIIDigits(trimmed[...]) else { return nil }
            let normalized = strippingLeadingZeros(trimmed[...])
            return isInTokenRange(normalized) ? trimmed : nil
        }
    }

    private static func isValidScaledTokenCount(_ body: Substring, decimalScale: Int) -> Bool {
        guard let (intPart, fracPart) = parseUnsignedDecimal(body) else { return false }
        let shiftedFraction: String
        if fracPart.count >= decimalScale {
            shiftedFraction = String(fracPart.prefix(decimalScale))
        } else {
            shiftedFraction = fracPart + String(repeating: "0", count: decimalScale - fracPart.count)
        }
        let floored = strippingLeadingZeros((intPart + shiftedFraction)[...])
        return isInTokenRange(floored)
    }

    /// Parses an unsigned ASCII decimal string into normalized `(intPart, fracPart)`
    /// with leading integer zeros and trailing fractional zeros stripped.
    private static func parseUnsignedDecimal(_ body: Substring) -> (intPart: String, fracPart: String)? {
        guard !body.isEmpty else { return nil }
        let parts = body.split(separator: ".", omittingEmptySubsequences: false)
        let rawInt: Substring
        let rawFrac: Substring
        switch parts.count {
        case 1:
            rawInt = parts[0]
            rawFrac = ""
        case 2:
            rawInt = parts[0]
            rawFrac = parts[1]
            guard !rawInt.isEmpty, !rawFrac.isEmpty else { return nil }
        default:
            return nil
        }
        guard !rawInt.isEmpty,
              isAllASCIIDigits(rawInt),
              isAllASCIIDigits(rawFrac)
        else { return nil }

        let intPart = strippingLeadingZeros(rawInt)
        let fracPart = strippingTrailingZeros(rawFrac)
        return (intPart, fracPart)
    }

    private static func isAllASCIIDigits(_ s: Substring) -> Bool {
        s.allSatisfy { ch in
            guard let ascii = ch.asciiValue else { return false }
            return ascii >= 48 && ascii <= 57
        }
    }

    private static func strippingLeadingZeros(_ s: Substring) -> String {
        String(s.drop(while: { $0 == "0" }))
    }

    private static func strippingTrailingZeros(_ s: Substring) -> String {
        var end = s.endIndex
        while end > s.startIndex, s[s.index(before: end)] == "0" {
            end = s.index(before: end)
        }
        return String(s[..<end])
    }

    private static func isInTokenRange(_ normalizedDigits: String) -> Bool {
        guard !normalizedDigits.isEmpty else { return false }
        if normalizedDigits.count != maxAutoCompactTokensString.count {
            return normalizedDigits.count < maxAutoCompactTokensString.count
        }
        return normalizedDigits <= maxAutoCompactTokensString
    }

    /// Loads Plume's bundled formatting rule text for `session/new`'s
    /// `_meta.antigravity.systemPrompt.append`, returning nil when absent or empty.
    static func systemPromptAppend(path: String? = AgentPromptRule.formattingPath) -> String? {
        guard let path,
              let contents = try? String(contentsOfFile: path, encoding: .utf8)
        else { return nil }
        let trimmed = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
