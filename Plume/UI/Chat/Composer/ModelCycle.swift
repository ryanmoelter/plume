import Foundation

/// Which model or provider the cycling shortcuts move to. Both wrap, and
/// neither includes the menu's "Default" row: a default that resolves to the
/// first model would leave the chip unchanged on a press.
nonisolated enum ModelCycle {
    /// How many models the model menu lists before "More"; the cycle stops there too.
    static let topLevelCount = 4

    static func topLevel(_ models: [AgentModel]) -> [AgentModel] {
        Array(models.prefix(topLevelCount))
    }

    /// The model after `current` in `models`, or the first when `current` is
    /// absent from the list. Nil when there are no models.
    ///
    /// `resolvedIDs` maps a listed alias to the model it runs on. A running
    /// Claude session reports the resolved model ("claude-opus-5-5") at the
    /// start of every turn, not the alias the menu lists ("opus"), so without
    /// it each turn restarts the cycle at the first model.
    static func nextModel(
        in models: [AgentModel],
        after current: AgentModel?,
        resolvedIDs: [String: String] = [:]
    ) -> AgentModel? {
        guard !models.isEmpty else { return nil }
        guard let current, let index = index(of: current, in: models, resolvedIDs: resolvedIDs) else { return models[0] }
        return models[(index + 1) % models.count]
    }

    private static func index(of current: AgentModel, in models: [AgentModel], resolvedIDs: [String: String]) -> Int? {
        if let exact = models.firstIndex(where: { $0.id == current.id }) { return exact }
        let running = withoutContextSuffix(current.id)
        return models.firstIndex { resolvedIDs[$0.id].map(withoutContextSuffix) == running }
    }

    private static func withoutContextSuffix(_ id: String) -> String {
        (id.hasSuffix("[1m]") ? String(id.dropLast(4)) : id).lowercased()
    }

    /// The provider after `current` in `providers`. Nil when no other provider
    /// is offered.
    static func nextProvider(in providers: [AgentProviderKind], after current: AgentProviderKind) -> AgentProviderKind? {
        guard providers.contains(where: { $0 != current }) else { return nil }
        guard let index = providers.firstIndex(of: current) else { return providers[0] }
        return providers[(index + 1) % providers.count]
    }
}

/// The model cycling commands the focused chat tab's composer publishes.
/// A member is nil while its command has nothing to do.
struct ModelCycleCommands {
    let nextModel: (() -> Void)?
    let nextProvider: (() -> Void)?
}
