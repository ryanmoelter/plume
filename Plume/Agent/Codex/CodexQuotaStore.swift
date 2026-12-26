import Foundation
import Observation

/// Account quota shared across Codex chats, kept separate from Claude quota.
/// Sparse updates refresh only the windows actually reported by the server.
/// The latest reading persists across launches.
@MainActor @Observable
final class CodexQuotaStore {
    static let shared = CodexQuotaStore(defaults: QuotaPersistence.sharedDefaults())
    private var readings = CodexQuotaReadings()
    var windows: [CodexQuotaWindow] { readings.limits.windows }

    @ObservationIgnored var onReading: ((QuotaReadingEvent) -> Void)?

    /// Nil keeps the store in memory only, which is what tests want.
    @ObservationIgnored private let defaults: UserDefaults?
    static let defaultsKey = "codexQuotaSnapshot"

    init(defaults: UserDefaults? = nil, now: Date = Date()) {
        self.defaults = defaults
        guard let data = defaults?.data(forKey: Self.defaultsKey),
              let stored = try? JSONDecoder().decode(CodexQuotaSnapshot.self, from: data)
        else { return }
        let restored = stored.restored(now: now)
        readings = CodexQuotaReadings(limits: CodexRateLimits(windows: restored.windows), receivedAt: restored.receivedAt)
    }

    func record(_ payload: JSONValue, at date: Date = Date()) {
#if DEBUG
        if var real = realReadings {
            guard real.receive(payload, at: date) else { return }
            realReadings = real
            persist(real)
            return
        }
#endif
        var next = readings
        guard next.receive(payload, at: date) else { return }
        readings = next
        persist(next)
        onReading?(.recorded(at: date))
    }

#if DEBUG
    /// The readings an injection stands in for, which keep taking what the
    /// server reports and are the ones on disk.
    @ObservationIgnored private var realReadings: CodexQuotaReadings?

    func inject(windows: [CodexQuotaWindow], at date: Date = Date()) {
        if realReadings == nil { realReadings = readings }
        readings = CodexQuotaReadings(
            limits: CodexRateLimits(windows: windows),
            receivedAt: Dictionary(windows.map { ($0.id, date) }, uniquingKeysWith: { first, _ in first })
        )
        onReading?(.recorded(at: date))
    }

    func endInjection() {
        guard let real = realReadings else { return }
        readings = real
        realReadings = nil
        onReading?(.injectionEnded)
    }
#endif

    private func persist(_ readings: CodexQuotaReadings) {
        guard let defaults else { return }
        let snapshot = CodexQuotaSnapshot(windows: readings.limits.windows, receivedAt: readings.receivedAt)
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }

    func isStale(_ window: CodexQuotaWindow, now: Date) -> Bool {
        guard let date = readings.receivedAt[window.id] else { return false }
        return QuotaFreshness.isStale(receivedAt: date, now: now)
    }

    func receivedAt(for window: CodexQuotaWindow) -> Date? {
        readings.receivedAt[window.id]
    }
}

/// The windows and when each was heard, by `CodexQuotaWindow.id`.
private struct CodexQuotaReadings {
    var limits = CodexRateLimits()
    var receivedAt: [String: Date] = [:]

    /// False when the payload reports no limits.
    mutating func receive(_ payload: JSONValue, at date: Date) -> Bool {
        guard let object = payload.objectValue,
              object["rateLimitsByLimitId"] != nil || object["rateLimits"]?.objectValue != nil else { return false }
        let oldWindows = limits.windows
        _ = limits.receive(payload)
        let windows = limits.windows
        let ids = Set(windows.map(\.id))
        receivedAt = receivedAt.filter { ids.contains($0.key) }
        if object["rateLimitsByLimitId"] != nil {
            for window in windows { receivedAt[window.id] = date }
        } else if let update = object["rateLimits"]?.objectValue {
            let oldBucketIDs = Set(oldWindows.map(\.bucketID))
            let bucketID = update["limitId"]?.stringValue
                ?? (oldBucketIDs.contains("codex") ? "codex" : oldBucketIDs.count == 1 ? oldWindows.first?.bucketID : nil)
            for window in windows where window.bucketID == bucketID {
                if update[window.slot.rawValue]?.objectValue != nil { receivedAt[window.id] = date }
            }
        }
        return true
    }
}

/// The persisted form of `CodexQuotaStore`, keyed by `CodexQuotaWindow.id`.
struct CodexQuotaSnapshot: Equatable, Codable {
    let windows: [CodexQuotaWindow]
    let receivedAt: [String: Date]

    /// Any window that has reset since it was saved reads 0%, with no reset
    /// time until a live reading brings one.
    func restored(now: Date) -> CodexQuotaSnapshot {
        let windows = windows.map { window in
            let refilled = QuotaFreshness.hasRefilled(
                resetsAt: window.resetsAt,
                receivedAt: receivedAt[window.id] ?? now,
                windowLength: window.durationMinutes.map { TimeInterval($0) * 60 },
                now: now
            )
            guard refilled else { return window }
            return CodexQuotaWindow(
                bucketID: window.bucketID,
                bucketName: window.bucketName,
                slot: window.slot,
                usedPercent: 0,
                durationMinutes: window.durationMinutes,
                resetsAt: nil
            )
        }
        return CodexQuotaSnapshot(windows: windows, receivedAt: receivedAt)
    }
}
