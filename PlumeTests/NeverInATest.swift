extension Duration {
    /// A delay that must not elapse while a test runs. In a full run a test
    /// can wait minutes for its turn on the main actor, so 60 seconds elapses.
    static let neverInATest: Self = .seconds(86_400)
}
