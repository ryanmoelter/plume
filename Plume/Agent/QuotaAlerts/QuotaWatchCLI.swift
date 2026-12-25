import Foundation

extension CLICommandHandler {
    func watchQuota(_ params: CLIRequest.WatchQuota) -> CLIResponse {
        switch quotaTab(params.tabID) {
        case .failure(let refusal):
            return .failure(refusal.message)
        case .success(let tab):
            let watch = quotaWatches.watch(
                tab, thresholds: params.thresholds ?? QuotaWatch.defaultThresholds, isQuiet: params.quiet
            )
            var response = CLIResponse.success
            response.quotaWatch = quotaWatches.report(on: watch, for: tab)
            return response
        }
    }

    func unwatchQuota(_ params: CLIRequest.UnwatchQuota) -> CLIResponse {
        switch quotaTab(params.tabID) {
        case .failure(let refusal):
            return .failure(refusal.message)
        case .success(let tab):
            var response = CLIResponse.success
            response.endedQuotaWatch = quotaWatches.unwatch(tab)
            return response
        }
    }

    private struct QuotaRefusal: Error {
        let message: String
    }

    private func quotaTab(_ id: UUID) -> Result<TaskTab, QuotaRefusal> {
        guard let context = modelContext ?? frontmostWindow?.context else {
            return .failure(.init(message: "Plume has no open window"))
        }
        guard let tab = TaskStore.openTab(id, in: context), tab.kind == .agent else {
            return .failure(.init(message: "not called from an open Plume agent tab, so there is no agent to alert"))
        }
        guard tab.transport == .headless else {
            return .failure(.init(message: "this agent runs in a terminal, where Plume can't send it quota alerts"))
        }
        return .success(tab)
    }
}
