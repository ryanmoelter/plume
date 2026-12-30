import Foundation
import Observation
import OSLog

/// Output captured from one `agy remote-control <args...>` invocation.
nonisolated struct AntigravityRemoteControlCommandResult: Equatable, Sendable {
    let stdout: String
    let stderr: String
    let exitCode: Int32
}

/// Narrow command seam behind `AntigravityRemoteControl` so unit tests and the
/// `#if DEBUG` fake replace only the `agy remote-control` subprocess.
nonisolated protocol AntigravityRemoteControlBackend: Sendable {
    func run(arguments: [String]) async throws -> AntigravityRemoteControlCommandResult
}

/// Invokes `agy remote-control <args...>` off the main actor inside the login
/// shell so `agy` resolves on `PATH` even when Plume launches from Finder.
nonisolated struct LiveAntigravityRemoteControlBackend: AntigravityRemoteControlBackend {
    static let defaultTimeout: Duration = .seconds(15)

    enum BackendError: LocalizedError, Equatable {
        case timedOut

        var errorDescription: String? {
            switch self {
            case .timedOut:
                return "`agy remote-control` timed out."
            }
        }
    }

    let timeout: Duration

    init(timeout: Duration = LiveAntigravityRemoteControlBackend.defaultTimeout) {
        self.timeout = timeout
    }

    func run(arguments: [String]) async throws -> AntigravityRemoteControlCommandResult {
        let command = ([AgentProviderKind.antigravity.cliCommand, "remote-control"] + arguments)
            .map { shellQuoted($0) }
            .joined(separator: " ")
        return try await Self.runCapturingOutput(LoginShellCommand.wrap("exec " + command), timeout: timeout)
    }

    /// Runs `shellCommand` off the main actor via `ChildProcess.run` in its own
    /// process group (`killsGroupOnExit: false`, so a started daemon survives
    /// clean exit while timeout or cancellation tears down the whole group).
    static func runCapturingOutput(
        _ shellCommand: String,
        timeout: Duration
    ) async throws -> AntigravityRemoteControlCommandResult {
        let result = try await ChildProcess.run(
            executable: "/bin/sh",
            arguments: ["-c", shellCommand],
            environment: LoginShellCommand.childEnvironment(overrides: [:]),
            input: .null,
            output: .pipes,
            newProcessGroup: true,
            timeout: timeout
        )
        if result.timedOut {
            throw BackendError.timedOut
        }
        return AntigravityRemoteControlCommandResult(
            stdout: result.stdout,
            stderr: result.stderr,
            exitCode: result.status
        )
    }
}

/// Pure parsers for `agy remote-control` plain-text output.
nonisolated enum AntigravityRemoteControlParser {
    struct ParsedStatus: Equatable, Sendable {
        let status: AntigravityRemoteControl.Status
        let instanceName: String?
        let devices: [AntigravityRemoteControl.Device]
    }

    static func parseStatus(_ output: String) -> ParsedStatus {
        var status: AntigravityRemoteControl.Status = .disabled
        var instanceName: String?
        var devices: [AntigravityRemoteControl.Device] = []
        var seenNumbers = Set<Int>()

        for rawLine in cleanedLines(from: output) {
            let lowered = rawLine.lowercased()
            if lowered.hasPrefix("daemon status:") {
                let value = rawLine.dropFirst("daemon status:".count)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                status = parseDaemonStatusValue(value)
                continue
            }
            if lowered.hasPrefix("instance name:") {
                let value = rawLine.dropFirst("instance name:".count)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !isPlaceholderInstanceName(value) {
                    instanceName = value
                }
                continue
            }
            if let device = parseNumberedDevice(rawLine), seenNumbers.insert(device.number).inserted {
                devices.append(device)
            }
        }

        devices.sort { $0.number < $1.number }
        if status != .connected {
            devices = []
        }
        return ParsedStatus(status: status, instanceName: instanceName, devices: devices)
    }

    static func parsePairing(
        _ output: String,
        now: Date = Date()
    ) -> AntigravityRemoteControl.Pairing? {
        var url: URL?
        var code: String?
        var expiresText: String?

        let lines = cleanedLines(from: output)
        for line in lines {
            if url == nil, let extractedURL = extractURL(from: line) {
                url = extractedURL
            }
            if code == nil, let labeledCode = extractLabeledCode(from: line) {
                code = labeledCode
            }
            if expiresText == nil, isExpiryLine(line) {
                expiresText = line
            }
        }

        if code == nil {
            for line in lines {
                if let standalone = extractStandaloneCode(from: line) {
                    code = standalone
                    break
                }
            }
        }

        guard url != nil || code != nil else { return nil }
        let expiresAt = expiresText.flatMap { parseExpiryDate(from: $0, now: now) }
        return AntigravityRemoteControl.Pairing(
            url: url,
            code: code,
            expiresText: expiresText,
            expiresAt: expiresAt
        )
    }

    static func isBusinessOnlyError(_ message: String) -> Bool {
        let lower = stripANSI(message).lowercased()
        if lower.contains("business") && (
            lower.contains("only")
                || lower.contains("account")
                || lower.contains("plan")
                || lower.contains("tier")
                || lower.contains("required")
                || lower.contains("available")
                || lower.contains("enterprise")
        ) {
            return true
        }
        if lower.contains("personal account") && (
            lower.contains("not support")
                || lower.contains("not available")
                || lower.contains("unavailable")
                || lower.contains("cannot")
                || lower.contains("automatic")
        ) {
            return true
        }
        if lower.contains("pairing is only available")
            || lower.contains("pairing is not supported")
            || lower.contains("unpair is only available")
            || lower.contains("unpairing is only available")
            || lower.contains("requires a business")
        {
            return true
        }
        return false
    }

    static func extractErrorMessage(stdout: String, stderr: String, exitCode: Int32) -> String {
        let stderrText = cleanedLines(from: stderr).joined(separator: "\n")
        if !stderrText.isEmpty { return stderrText }
        let stdoutText = cleanedLines(from: stdout).joined(separator: "\n")
        if !stdoutText.isEmpty { return stdoutText }
        let stderrErrorLogs = errorLogLines(from: stderr).joined(separator: "\n")
        if !stderrErrorLogs.isEmpty { return stderrErrorLogs }
        let stdoutErrorLogs = errorLogLines(from: stdout).joined(separator: "\n")
        if !stdoutErrorLogs.isEmpty { return stdoutErrorLogs }
        return "`agy remote-control` exited with status \(exitCode)."
    }

    static func isLogLine(_ line: String) -> Bool {
        glogLevel(of: line) != nil
    }

    // MARK: - Helpers

    private static func glogLevel(of line: String) -> Character? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 6 else { return nil }
        let chars = Array(trimmed)
        // Standard glog prefix: `W1228 08:09:00.123456 12345 admin_settings.go:42] ...`
        if ["I", "W", "E", "F"].contains(chars[0]),
           chars[1].isNumber, chars[2].isNumber, chars[3].isNumber, chars[4].isNumber,
           chars[5].isWhitespace {
            return chars[0]
        }
        return nil
    }

    private static func errorLogLines(from output: String) -> [String] {
        stripANSI(output)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { line in
                guard let level = glogLevel(of: line) else { return false }
                return level == "E" || level == "F"
            }
    }

    private static func cleanedLines(from output: String) -> [String] {
        stripANSI(output)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !isLogLine($0) }
    }

    private static func stripANSI(_ text: String) -> String {
        guard text.contains("\u{001B}") else { return text }
        var result = ""
        result.reserveCapacity(text.count)
        var index = text.startIndex
        while index < text.endIndex {
            if text[index] == "\u{001B}" {
                let next = text.index(after: index)
                if next < text.endIndex, text[next] == "[" {
                    var cursor = text.index(after: next)
                    while cursor < text.endIndex {
                        let scalar = text[cursor].unicodeScalars.first?.value ?? 0
                        cursor = text.index(after: cursor)
                        if scalar >= 0x40 && scalar <= 0x7E { break }
                    }
                    index = cursor
                    continue
                }
                if next < text.endIndex, text[next] == "]" {
                    var cursor = text.index(after: next)
                    while cursor < text.endIndex {
                        if text[cursor] == "\u{0007}" {
                            cursor = text.index(after: cursor)
                            break
                        }
                        if text[cursor] == "\u{001B}" {
                            let afterEsc = text.index(after: cursor)
                            if afterEsc < text.endIndex, text[afterEsc] == "\\" {
                                cursor = text.index(after: afterEsc)
                                break
                            }
                        }
                        cursor = text.index(after: cursor)
                    }
                    index = cursor
                    continue
                }
            }
            result.append(text[index])
            index = text.index(after: index)
        }
        return result
    }

    private static func parseDaemonStatusValue(_ value: String) -> AntigravityRemoteControl.Status {
        if value.contains("not running")
            || value.contains("not connected")
            || value.contains("not active")
            || value.contains("not online")
            || value.contains("disconnected")
            || value.contains("offline")
            || value.contains("stopped")
            || value.contains("inactive")
            || value == "off"
            || value == "disabled" {
            return .disabled
        }
        if value.contains("error") || value.contains("failed") {
            return .errored
        }
        if value.contains("starting")
            || value.contains("connecting")
            || value.contains("restarting") {
            return .connecting
        }
        if value.contains("running")
            || value.contains("active")
            || value.contains("online")
            || value.contains("connected")
            || value == "on" {
            return .connected
        }
        return .disabled
    }

    private static func isPlaceholderInstanceName(_ value: String) -> Bool {
        let lower = value.lowercased()
        if lower.isEmpty || lower == "none" || lower == "n/a" || lower == "-" {
            return true
        }
        return lower.contains("not assigned") || lower.contains("unassigned")
    }

    private static func parseNumberedDevice(_ line: String) -> AntigravityRemoteControl.Device? {
        let remainder: Substring
        let number: Int

        if line.hasPrefix("[") {
            guard let closeIndex = line.firstIndex(of: "]") else { return nil }
            let digits = line[line.index(after: line.startIndex)..<closeIndex]
            guard !digits.isEmpty, digits.allSatisfy(\.isNumber), let parsed = Int(digits), parsed >= 1 else {
                return nil
            }
            let afterBracket = line[line.index(after: closeIndex)...]
            guard afterBracket.first?.isWhitespace == true else { return nil }
            number = parsed
            remainder = afterBracket
        } else {
            var digitEnd = line.startIndex
            while digitEnd < line.endIndex, line[digitEnd].isNumber {
                digitEnd = line.index(after: digitEnd)
            }
            guard digitEnd > line.startIndex, digitEnd < line.endIndex else { return nil }
            let delimiter = line[digitEnd]
            guard delimiter == "." || delimiter == ")" else { return nil }
            let afterDelimiter = line[line.index(after: digitEnd)...]
            guard afterDelimiter.first?.isWhitespace == true else { return nil }
            guard let parsed = Int(line[..<digitEnd]), parsed >= 1 else { return nil }
            number = parsed
            remainder = afterDelimiter
        }

        let content = remainder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty, !content.lowercased().hasPrefix("http://"), !content.lowercased().hasPrefix("https://") else {
            return nil
        }

        let (name, detail) = splitDeviceNameAndDetail(content)
        guard !name.isEmpty else { return nil }
        return AntigravityRemoteControl.Device(number: number, displayName: name, detail: detail)
    }

    private static func splitDeviceNameAndDetail(_ text: String) -> (String, String?) {
        if text.hasSuffix(")"), let openParen = text.lastIndex(of: "("), openParen > text.startIndex {
            let name = text[..<openParen].trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = text[text.index(after: openParen)..<text.index(before: text.endIndex)]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty, !detail.isEmpty {
                return (name, detail)
            }
        }
        for separator in [" — ", " - "] {
            if let range = text.range(of: separator) {
                let name = text[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                let detail = text[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty, !detail.isEmpty {
                    return (name, detail)
                }
            }
        }
        return (text, nil)
    }

    private static func extractURL(from line: String) -> URL? {
        for rawToken in line.split(whereSeparator: \.isWhitespace) {
            let token = String(rawToken)
            guard let schemeRange = token.range(of: "https://", options: .caseInsensitive)
                ?? token.range(of: "http://", options: .caseInsensitive) else {
                continue
            }
            var candidate = String(token[schemeRange.lowerBound...])
            while let last = candidate.last, ".,;)]>'\"".contains(last) {
                candidate.removeLast()
            }
            if let url = URL(string: candidate), url.host != nil {
                return url
            }
        }
        return nil
    }

    private static func extractLabeledCode(from line: String) -> String? {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        let label = line[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard label == "code"
            || label == "pairing code"
            || label == "one-time code"
            || label == "verification code"
            || label == "manual code" else {
            return nil
        }
        let rawValue = line[line.index(after: colon)...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "`\"'"))
        guard !rawValue.isEmpty,
              !rawValue.lowercased().hasPrefix("http://"),
              !rawValue.lowercased().hasPrefix("https://") else {
            return nil
        }
        return rawValue
    }

    private static func extractStandaloneCode(from line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: CharacterSet(charactersIn: "`\"' "))
        guard trimmed.count >= 4, trimmed.count <= 64,
              !trimmed.contains(where: \.isWhitespace),
              !trimmed.contains(":"),
              !trimmed.contains("/") else {
            return nil
        }
        let allowed = CharacterSet.uppercaseLetters
            .union(.decimalDigits)
            .union(CharacterSet(charactersIn: "-_"))
        guard trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }),
              trimmed.contains(where: { $0.isLetter || $0.isNumber }),
              trimmed.contains(where: { $0.isNumber || $0 == "-" }) else {
            return nil
        }
        return trimmed
    }

    private static func isExpiryLine(_ line: String) -> Bool {
        let lower = line.lowercased()
        return lower.contains("expire") || lower.contains("valid for")
    }

    static func parseExpiryDate(from line: String, now: Date) -> Date? {
        // Check ISO8601 timestamp tokens first (e.g. `2026-12-28T09:46:18Z`).
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        for rawToken in line.split(whereSeparator: \.isWhitespace) {
            let token = String(rawToken).trimmingCharacters(in: CharacterSet(charactersIn: ".,;()[]<>\"'"))
            guard token.contains("T"), token.contains("-"), token.contains(":") else { continue }
            if let date = fractional.date(from: token) ?? standard.date(from: token) {
                return date
            }
        }

        // Parse relative durations (e.g. `in 10 minutes`, `in 600 seconds`, `in 1 hour`, `5 min`, `30s`).
        let pattern = #"(?i)\b(\d+)\s*(hours?|hrs?|h|minutes?|mins?|m|seconds?|secs?|s)\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let nsRange = NSRange(line.startIndex..<line.endIndex, in: line)
        let matches = regex.matches(in: line, range: nsRange)
        guard !matches.isEmpty else { return nil }

        var totalSeconds: TimeInterval = 0
        for match in matches {
            guard let amountRange = Range(match.range(at: 1), in: line),
                  let unitRange = Range(match.range(at: 2), in: line),
                  let amount = Double(line[amountRange]), amount > 0 else {
                continue
            }
            let unit = line[unitRange].lowercased()
            switch unit {
            case "h", "hr", "hrs", "hour", "hours":
                totalSeconds += amount * 3_600
            case "m", "min", "mins", "minute", "minutes":
                totalSeconds += amount * 60
            case "s", "sec", "secs", "second", "seconds":
                totalSeconds += amount
            default:
                break
            }
        }
        guard totalSeconds > 0 else { return nil }
        return now.addingTimeInterval(totalSeconds)
    }
}

/// Host-wide Antigravity Remote Control controller backed by `agy remote-control`.
///
/// Unlike Claude Code's per-session bridge, `agy remote-control start --session`
/// registers a login-scoped daemon shared by every Antigravity conversation on
/// this Mac until disconnected or macOS logout.
@MainActor
@Observable
final class AntigravityRemoteControl {
    static let shared = AntigravityRemoteControl()

    nonisolated enum Status: String, Equatable, Sendable {
        case disabled, connecting, connected, errored
    }

    nonisolated enum Operation: Equatable, Sendable {
        case enabling, disabling
    }

    nonisolated struct Pairing: Equatable, Sendable {
        let url: URL?
        let code: String?
        let expiresText: String?
        let expiresAt: Date?

        init(url: URL?, code: String?, expiresText: String?, expiresAt: Date? = nil) {
            self.url = url
            self.code = code
            self.expiresText = expiresText
            self.expiresAt = expiresAt
        }

        func isExpired(at date: Date = Date()) -> Bool {
            guard let expiresAt else { return false }
            return expiresAt <= date
        }
    }

    nonisolated struct Device: Equatable, Identifiable, Sendable {
        let number: Int
        let displayName: String
        let detail: String?

        var id: Int { number }
    }

    private enum ErrorSource: Equatable {
        case status, enable, disable, pairing, unpair(Int)
    }

    private static let logger = Logger(subsystem: "com.ryanmoelter.plume", category: "AntigravityRemoteControl")
    private static let autoRefreshThrottle: TimeInterval = 5

    private(set) var status: Status = .disabled
    private(set) var operation: Operation?
    private(set) var instanceName: String?
    private(set) var operationError: String?
    private(set) var pairing: Pairing?
    private(set) var devices: [Device] = []
    private(set) var isLoadingPairing = false
    private(set) var isRefreshing = false
    private(set) var unpairingDeviceNumber: Int?
    private(set) var hasLoadedStatus = false
    private(set) var pairingUnavailable = false
    private(set) var unpairUnavailable = false

    var isUnpairing: Bool { unpairingDeviceNumber != nil }

    private var errorSource: ErrorSource?
    private var generation = 0
    private var statusRevision = 0
    private var pairingRevision = 0
    private var unpairRevision = 0
    private var refreshRevision = 0
    private var lastRefreshAt: Date?
    @ObservationIgnored private var inFlightToggle: (enabled: Bool, task: Task<Void, Never>)?
    @ObservationIgnored private let backend: any AntigravityRemoteControlBackend
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored let allowAutoRefresh: Bool

    init(
        backend: (any AntigravityRemoteControlBackend)? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        allowAutoRefresh: Bool? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.now = now
        if let backend {
            self.backend = backend
            self.allowAutoRefresh = allowAutoRefresh ?? true
        } else {
            #if DEBUG
            if let fake = FakeAntigravityRemoteControlBackend.makeIfEnabled(environment: environment) {
                self.backend = fake
                self.allowAutoRefresh = allowAutoRefresh ?? true
                return
            }
            #endif
            self.backend = LiveAntigravityRemoteControlBackend()
            self.allowAutoRefresh = allowAutoRefresh ?? (QuotaPersistence.sharedDefaults() != nil)
        }
    }

    var isAvailableForRemoteAccess: Bool {
        status == .connected || status == .connecting || operation == .enabling
    }

    /// Deduplicates and throttles startup status checks across multiple
    /// Antigravity tabs finishing their handshake around the same time.
    func refreshIfNeeded() {
        guard allowAutoRefresh, !isRefreshing, operation == nil else { return }
        let current = now()
        if let lastRefreshAt, current.timeIntervalSince(lastRefreshAt) < Self.autoRefreshThrottle {
            return
        }
        lastRefreshAt = current
        Task { [weak self] in
            await self?.refresh()
        }
    }

    func refresh() async {
        guard operation == nil else { return }
        let sentGeneration = generation
        let sentRevision = statusRevision
        refreshRevision += 1
        let myRefreshRevision = refreshRevision
        isRefreshing = true
        lastRefreshAt = now()
        defer {
            if refreshRevision == myRefreshRevision {
                isRefreshing = false
            }
        }

        do {
            let result = try await backend.run(arguments: ["status"])
            guard generation == sentGeneration,
                  statusRevision == sentRevision,
                  refreshRevision == myRefreshRevision else { return }
            guard result.exitCode == 0 else {
                let message = AntigravityRemoteControlParser.extractErrorMessage(
                    stdout: result.stdout,
                    stderr: result.stderr,
                    exitCode: result.exitCode
                )
                recordError(message, from: .status)
                return
            }
            apply(AntigravityRemoteControlParser.parseStatus(result.stdout))
            clearError(from: .status)
        } catch is CancellationError {
            return
        } catch {
            guard generation == sentGeneration,
                  statusRevision == sentRevision,
                  refreshRevision == myRefreshRevision else { return }
            recordError(error.localizedDescription, from: .status)
        }
    }

    func setEnabled(_ enabled: Bool, name: String? = nil) async {
        if let inFlight = inFlightToggle, inFlight.enabled == enabled {
            await inFlight.task.value
            return
        }
        if inFlightToggle == nil {
            if enabled && (status == .connected || status == .connecting) { return }
            if !enabled && status == .disabled && operation == nil { return }
        }

        generation += 1
        let sentGeneration = generation
        inFlightToggle?.task.cancel()
        statusRevision += 1
        refreshRevision += 1
        isRefreshing = false
        unpairRevision += 1
        unpairingDeviceNumber = nil
        operation = enabled ? .enabling : .disabling
        operationError = nil
        errorSource = nil
        if enabled {
            clearPairing()
        }

        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let toggleTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.generation == sentGeneration {
                    self.inFlightToggle = nil
                }
            }
            if enabled {
                await self.performEnable(name: trimmedName, sentGeneration: sentGeneration)
            } else {
                await self.performDisable(sentGeneration: sentGeneration)
            }
        }
        inFlightToggle = (enabled: enabled, task: toggleTask)
        await toggleTask.value
    }

    func startPairing() async {
        guard status == .connected, operation == nil, !pairingUnavailable, !isLoadingPairing else { return }
        // Keep any existing pairing code visible (dimmed) while regenerating so
        // the sheet height doesn't collapse and re-expand.
        pairingRevision += 1
        let sentGeneration = generation
        let sentPairingRevision = pairingRevision
        isLoadingPairing = true
        clearError(from: .pairing)

        do {
            let result = try await backend.run(arguments: ["pair", "--no-qr"])
            guard generation == sentGeneration, pairingRevision == sentPairingRevision else { return }
            isLoadingPairing = false
            guard result.exitCode == 0 else {
                let message = AntigravityRemoteControlParser.extractErrorMessage(
                    stdout: result.stdout,
                    stderr: result.stderr,
                    exitCode: result.exitCode
                )
                if AntigravityRemoteControlParser.isBusinessOnlyError(message) {
                    pairing = nil
                    pairingUnavailable = true
                    clearError(from: .pairing)
                } else {
                    recordError(message, from: .pairing)
                }
                return
            }
            if let parsed = AntigravityRemoteControlParser.parsePairing(result.stdout, now: now()) {
                pairing = parsed
                clearError(from: .pairing)
            } else if AntigravityRemoteControlParser.isBusinessOnlyError(result.stdout) {
                pairing = nil
                pairingUnavailable = true
                clearError(from: .pairing)
            } else {
                recordError("Antigravity returned an incomplete pairing response.", from: .pairing)
            }
        } catch is CancellationError {
            if generation == sentGeneration, pairingRevision == sentPairingRevision {
                isLoadingPairing = false
            }
        } catch {
            guard generation == sentGeneration, pairingRevision == sentPairingRevision else { return }
            isLoadingPairing = false
            recordError(error.localizedDescription, from: .pairing)
        }
    }

    func unpairDevice(number: Int) async {
        guard status == .connected, operation == nil, !unpairUnavailable, !isUnpairing else { return }
        let sentGeneration = generation
        let sentUnpairRevision = unpairRevision
        unpairingDeviceNumber = number
        defer {
            if generation == sentGeneration, unpairRevision == sentUnpairRevision, unpairingDeviceNumber == number {
                unpairingDeviceNumber = nil
            }
        }
        clearError(from: .unpair(number))

        do {
            let result = try await backend.run(arguments: ["unpair", "\(number)"])
            guard generation == sentGeneration, unpairRevision == sentUnpairRevision else { return }
            guard result.exitCode == 0 else {
                let message = AntigravityRemoteControlParser.extractErrorMessage(
                    stdout: result.stdout,
                    stderr: result.stderr,
                    exitCode: result.exitCode
                )
                if AntigravityRemoteControlParser.isBusinessOnlyError(message) {
                    unpairUnavailable = true
                    clearError(from: .unpair(number))
                } else {
                    recordError(message, from: .unpair(number))
                }
                return
            }
            statusRevision += 1
            clearError(from: .unpair(number))
            await refresh()
        } catch is CancellationError {
            return
        } catch {
            guard generation == sentGeneration, unpairRevision == sentUnpairRevision else { return }
            recordError(error.localizedDescription, from: .unpair(number))
        }
    }

    // MARK: - Private helpers

    private func performEnable(name: String?, sentGeneration: Int) async {
        var args = ["start", "--session"]
        if let name, !name.isEmpty {
            args += ["--name", name]
        }

        do {
            let startResult = try await backend.run(arguments: args)
            guard generation == sentGeneration else { return }
            guard startResult.exitCode == 0 else {
                operation = nil
                status = .errored
                let message = AntigravityRemoteControlParser.extractErrorMessage(
                    stdout: startResult.stdout,
                    stderr: startResult.stderr,
                    exitCode: startResult.exitCode
                )
                Self.logger.debug("`agy remote-control start` failed: \(message, privacy: .public)")
                recordError(message, from: .enable)
                return
            }

            let statusResult = try await backend.run(arguments: ["status"])
            guard generation == sentGeneration else { return }
            operation = nil
            if statusResult.exitCode == 0 {
                apply(AntigravityRemoteControlParser.parseStatus(statusResult.stdout))
                clearError(from: .enable)
            } else {
                statusRevision += 1
                status = .connected
                let message = AntigravityRemoteControlParser.extractErrorMessage(
                    stdout: statusResult.stdout,
                    stderr: statusResult.stderr,
                    exitCode: statusResult.exitCode
                )
                recordError(message, from: .status)
            }
        } catch is CancellationError {
            guard generation == sentGeneration else { return }
            operation = nil
        } catch {
            guard generation == sentGeneration else { return }
            operation = nil
            status = .errored
            recordError(error.localizedDescription, from: .enable)
        }
    }

    private func performDisable(sentGeneration: Int) async {
        do {
            let stopResult = try await backend.run(arguments: ["stop"])
            guard generation == sentGeneration else { return }
            guard stopResult.exitCode == 0 else {
                operation = nil
                let message = AntigravityRemoteControlParser.extractErrorMessage(
                    stdout: stopResult.stdout,
                    stderr: stopResult.stderr,
                    exitCode: stopResult.exitCode
                )
                Self.logger.debug("`agy remote-control stop` failed: \(message, privacy: .public)")
                recordError(message, from: .disable)
                return
            }

            clearPairing()
            devices = []
            pairingUnavailable = false
            unpairUnavailable = false

            let statusResult = try? await backend.run(arguments: ["status"])
            guard generation == sentGeneration else { return }
            operation = nil
            if let statusResult, statusResult.exitCode == 0 {
                apply(AntigravityRemoteControlParser.parseStatus(statusResult.stdout))
            } else {
                statusRevision += 1
                status = .disabled
                hasLoadedStatus = true
                lastRefreshAt = now()
            }
            clearError(from: .disable)
        } catch is CancellationError {
            guard generation == sentGeneration else { return }
            operation = nil
        } catch {
            guard generation == sentGeneration else { return }
            operation = nil
            recordError(error.localizedDescription, from: .disable)
        }
    }

    private func apply(_ parsed: AntigravityRemoteControlParser.ParsedStatus) {
        statusRevision += 1
        let previousInstance = instanceName
        let preserveEnableFailure = parsed.status == .disabled && status == .errored && errorSource == .enable
        status = preserveEnableFailure ? .errored : parsed.status
        instanceName = parsed.instanceName
        devices = parsed.devices
        hasLoadedStatus = true
        lastRefreshAt = now()
        if parsed.status != .connected || parsed.instanceName != previousInstance {
            clearPairing()
        }
        if parsed.status != .connected {
            unpairRevision += 1
            unpairingDeviceNumber = nil
            clearPairingAndUnpairErrors()
        }
        if parsed.status == .connected {
            clearError(from: .enable)
        }
        if parsed.status == .disabled {
            clearError(from: .disable)
            pairingUnavailable = false
            unpairUnavailable = false
        }
    }

    private func clearPairingAndUnpairErrors() {
        switch errorSource {
        case .pairing, .unpair:
            operationError = nil
            errorSource = nil
        case .status, .enable, .disable, nil:
            break
        }
    }

    private func clearPairing() {
        pairingRevision += 1
        pairing = nil
        isLoadingPairing = false
    }

    private func recordError(_ message: String, from source: ErrorSource) {
        operationError = String(message.prefix(400)) + (message.count > 400 ? "…" : "")
        errorSource = source
    }

    private func clearError(from source: ErrorSource) {
        guard errorSource == source else { return }
        operationError = nil
        errorSource = nil
    }
}
