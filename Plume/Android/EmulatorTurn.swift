import EmulatorControl
import Foundation

/// Turns an emulator and waits for it to get there. The emulator only schedules a turn, then
/// animates it, and reports angles in between meanwhile.
nonisolated enum EmulatorTurn {
    private static let pollInterval: Duration = .milliseconds(20)
    fileprivate static let tolerance: Float = 1

    static func run(
        to rotation: EmulatorRotation,
        timeLimit: Duration = .seconds(2),
        set: (EmulatorRotation) async throws -> Void,
        zDegrees: () async throws -> Float
    ) async throws {
        try await set(rotation)
        let deadline = ContinuousClock.now + timeLimit
        while try await !rotation.isReached(at: zDegrees()) {
            guard ContinuousClock.now < deadline else {
                throw DeviceConnectionError(message: "The emulator didn't turn to \(DeviceRotation(rotation).orientationName).")
            }
            try await Task.sleep(for: pollInterval)
        }
    }

    /// Says what a failed call means, since gRPC's own error describes itself only as a number.
    static func answer<Value: Sendable>(_ call: () async throws -> Value) async throws -> Value {
        do {
            return try await call()
        } catch let error as DeviceConnectionError {
            throw error
        } catch let error as CancellationError {
            throw error
        } catch {
            throw DeviceConnectionError(message: "The emulator didn't answer: \(error)")
        }
    }
}

private nonisolated extension EmulatorRotation {
    func isReached(at degrees: Float) -> Bool {
        abs((degrees - zDegrees).remainder(dividingBy: 360)) < EmulatorTurn.tolerance
    }
}
