import Foundation

enum AgentCommands {
    static func list(json: Bool) -> Int32 {
        send(.listAgents(.init(tabID: callingTab)), replacedBy: .listAgents) { response in
            guard let agents = response.agents else { return false }
            if json {
                guard let line = try? CLILineCodec.encode(agents) else { return false }
                FileHandle.standardOutput.write(line)
            } else {
                print(AgentListText.text(agents))
            }
            return true
        }
    }

    static func message(to recipient: String, text: String, quiet: Bool) -> Int32 {
        guard let tabID = callingTab else {
            printError("plume: not inside a Plume agent tab, so there is no agent to send this from")
            return CLIExitCode.failure
        }
        let request = CLIRequest.MessageAgent(
            tabID: tabID, to: recipient, text: text, quiet: quiet, secret: environment[CLISocket.tabSecretEnvironmentKey]
        )
        return send(.messageAgent(request), replacedBy: .messageAgent) { response in
            guard let receipt = response.agentReceipt else { return false }
            print(receipt.text)
            return true
        }
    }

    static func watchQuota(thresholds: [Int]?, quiet: Bool) -> Int32 {
        guard let tabID = tabForQuota() else { return CLIExitCode.failure }
        return send(.watchQuota(.init(tabID: tabID, thresholds: thresholds, quiet: quiet)), replacedBy: .watchQuota) { response in
            guard let report = response.quotaWatch else { return false }
            print(report.text())
            return true
        }
    }

    static func unwatchQuota() -> Int32 {
        guard let tabID = tabForQuota() else { return CLIExitCode.failure }
        return send(.unwatchQuota(.init(tabID: tabID)), replacedBy: .unwatchQuota) { response in
            guard let ended = response.endedQuotaWatch else { return false }
            print(QuotaWatchCommand.endedText(wasWatching: ended))
            return true
        }
    }

    private static func tabForQuota() -> UUID? {
        if let refusal = QuotaWatchCommand.refusal(environment: environment) {
            printError("plume: \(refusal)")
            return nil
        }
        if let callingTab { return callingTab }
        printError("plume: not inside a Plume agent tab, so there is no agent to alert")
        return nil
    }

    private static var callingTab: UUID? {
        environment[CLISocket.tabIDEnvironmentKey].flatMap(UUID.init(uuidString:))
    }

    /// `show` prints the answer, or returns false when the app left it out.
    /// `tool` does the same from inside Codex's sandbox.
    private static func send(_ request: CLIRequest, replacedBy tool: CodexAgentTool, show: (CLIResponse) -> Bool) -> Int32 {
        guard let path = CLISocket.resolvedPath(environment: environment) else {
            printError("plume: this tab's Plume exported no \(CLISocket.pathEnvironmentKey), so it can't be reached")
            return CLIExitCode.failure
        }
        do {
            let response = try CLISocket.send(request, to: path, replyTimeout: 30)
            guard response.ok, show(response) else {
                printError("plume: \(response.error ?? "Plume returned no answer")")
                return CLIExitCode.failure
            }
            return CLIExitCode.success
        } catch CLISocket.ClientError.unreachable {
            printError("plume: Plume isn't running")
            return CLIExitCode.failure
        } catch CLISocket.ClientError.notPermitted(let detail) {
            printError("plume: \(CLISocket.blockedMessage(detail, tool: tool, environment: environment))")
            return CLIExitCode.failure
        } catch {
            printError("plume: \(error.localizedDescription)")
            return CLIExitCode.failure
        }
    }
}
