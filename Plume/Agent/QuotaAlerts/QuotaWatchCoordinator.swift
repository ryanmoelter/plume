import Foundation
import Observation
import os
import SwiftData

/// Alerts agents as the quota their tab runs on is used up, for the tabs that
/// asked with `plume quota watch` or the chat's "Alert this agent".
///
/// `QuotaWatch` decides what fires and when a watch ends. This feeds it what
/// the quota stores hear, keeps each tab's watch on `TaskTab.quotaWatchJSON`
/// and hands the alerts to `ChildSessionCoordinator`. `docs/cli.md` is the
/// reference.
@MainActor
@Observable
final class QuotaWatchCoordinator {
    static let shared = QuotaWatchCoordinator()

    private(set) var watches: [UUID: QuotaWatch] = [:]

    @ObservationIgnored private let sources: QuotaWatchSources
    @ObservationIgnored private let delivery: ChildSessionCoordinator
    @ObservationIgnored private let now: @MainActor () -> Date
    @ObservationIgnored private let scheduleCheck: ChildSessionCoordinator.ScheduleCheck
    @ObservationIgnored private var context: ModelContext?
    @ObservationIgnored private var cancelEndCheck: (@MainActor () -> Void)?
    /// The last alert's mid-turn write, which tests wait for.
    @ObservationIgnored private(set) var delivering: Task<Void, Never>?

    init(
        sources: QuotaWatchSources = QuotaWatchSources(),
        delivery: ChildSessionCoordinator = .shared,
        now: @escaping @MainActor () -> Date = Date.init,
        scheduleCheck: @escaping ChildSessionCoordinator.ScheduleCheck = ChildSessionCoordinator.sleepUntil
    ) {
        self.sources = sources
        self.delivery = delivery
        self.now = now
        self.scheduleCheck = scheduleCheck
    }

    /// Restores the watches of the open tabs and starts listening. What the
    /// stores restored themselves alerts no one.
    func start(in context: ModelContext) {
        self.context = context
        sources.listen { [weak self] provider, event in self?.quotaChanged(for: provider, event) }
        let watching = (try? context.fetch(FetchDescriptor<TaskTab>(predicate: #Predicate { $0.quotaWatchJSON != "" }))) ?? []
        for tab in watching {
            guard let watch = try? JSONDecoder().decode(QuotaWatch.self, from: Data(tab.quotaWatchJSON.utf8)),
                  Self.canWatch(tab), watch.providerID == tab.provider.rawValue
            else {
                clear(tab)
                continue
            }
            watches[tab.id] = watch
        }
        endPassedWatches()
    }

    // MARK: - Watching

    static func canWatch(_ tab: TaskTab) -> Bool {
        tab.kind == .agent && tab.transport == .headless && !tab.isPlumeSubagent && tab.isSessionOpen
    }

    func isWatching(_ tab: TaskTab) -> Bool { watches[tab.id] != nil }

    /// Starts a watch, or replaces a running one's settings.
    @discardableResult
    func watch(_ tab: TaskTab, thresholds: [Int] = QuotaWatch.defaultThresholds, isQuiet: Bool = false) -> QuotaWatch {
        let date = now()
        if context == nil { context = tab.modelContext }
        endPassedWatches()
        let readings = sources.readings(for: tab)
        var watch: QuotaWatch
        if let running = watches[tab.id] {
            watch = running
            watch.update(thresholds: thresholds, isQuiet: isQuiet, readings: readings, now: date)
        } else {
            watch = QuotaWatch(
                providerID: tab.provider.rawValue, thresholds: thresholds, isQuiet: isQuiet, readings: readings, now: date
            )
        }
        store(watch, on: tab)
        scheduleEndCheck()
        return watch
    }

    /// Also drops the alerts the agent hasn't read. False when the tab was
    /// not watching.
    @discardableResult
    func unwatch(_ tab: TaskTab) -> Bool {
        guard end(tab.id, withdrawing: nil) else { return false }
        clear(tab)
        scheduleEndCheck()
        return true
    }

    func setWatching(_ isOn: Bool, _ tab: TaskTab) {
        if isOn { watch(tab) } else { unwatch(tab) }
    }

    func creditsAreOn(for tab: TaskTab) -> Bool { sources.creditsAreOn(for: tab.provider) }

    /// The windows a watch started now would cover.
    func windows(for tab: TaskTab) -> [QuotaWatch.Window] {
        sources.readings(for: tab).map { .init(label: $0.label, length: $0.length, group: $0.group) }
    }

    func report(on watch: QuotaWatch, for tab: TaskTab) -> QuotaWatchReport {
        let date = now()
        let reportsCredits = tab.provider.reportsQuotaCredits
        return QuotaWatchReport(
            provider: tab.provider.quotaName,
            windows: sources.readings(for: tab).map { reading in
                let hasReset = reading.resetsAt.map { $0 <= date } ?? false
                return .init(
                    label: reading.label,
                    percentUsed: hasReset ? 0 : reading.percent,
                    resetsAt: hasReset ? nil : reading.resetsAt,
                    ahead: watch.ahead(in: reading.id).filter { $0 < 100 || reportsCredits }
                )
            },
            endWindow: watch.endWindow?.window.label,
            endsAt: watch.endsAt,
            groupsEndApart: watch.groups.count > 1,
            isQuiet: watch.isQuiet,
            fullUsage: watch.thresholds.contains(100) ? (reportsCredits ? .onlyWithCredits : .never) : nil
        )
    }

    // MARK: - Readings

    private func quotaChanged(for provider: AgentProviderKind, _ event: QuotaReadingEvent) {
        guard !watches.isEmpty else { return }
        endPassedWatches()
        for (tabID, watch) in watches where watch.providerID == provider.rawValue {
            guard let tab = openTab(tabID), Self.canWatch(tab), tab.provider == provider else {
                end(tabID, withdrawing: nil)
                if let tab = storedTab(tabID) { clear(tab) }
                continue
            }
            switch event {
            case .recorded(let date): record(on: tab, watch: watch, at: date)
            case .injectionEnded: rebase(watch, on: tab)
            }
        }
        scheduleEndCheck()
    }

    private func record(on tab: TaskTab, watch: QuotaWatch, at date: Date) {
        let usedUp = usedUpWindows(for: tab)
        if !usedUp.isEmpty { delivery.holdQuotaAlerts(for: tab.id, on: usedUp) }
        let readings = sources.readings(for: tab, recordedAt: date)
        guard !readings.isEmpty else { return }
        var next = watch
        let outcome = next.record(readings, creditsAreOn: sources.creditsAreOn(for: tab.provider), now: now())
        switch outcome {
        case .ended(let endedWindows):
            end(tab.id, withdrawing: endedWindows)
            clear(tab)
        case .watching(let alerts, let endedWindows):
            // Saved first, so a crash can't repeat an alert.
            if next != watch { store(next, on: tab) }
            if !endedWindows.isEmpty { delivery.withdrawQuotaAlerts(from: tab.id, on: endedWindows) }
            if !alerts.isEmpty {
                let isUsedUp = !usedUp.isDisjoint(with: alerts.map(\.windowID))
                send(alerts, to: tab, isQuiet: next.isQuiet || isUsedUp)
            }
        }
    }

    /// The windows of each group the provider would refuse a turn in.
    private func usedUpWindows(for tab: TaskTab) -> Set<String> {
        guard !sources.creditsAreOn(for: tab.provider) else { return [] }
        let readings = sources.readings(for: tab)
        let date = now()
        let groups = Set(readings.filter { $0.percent >= 100 && ($0.resetsAt.map { $0 > date } ?? true) }.map(\.group))
        return Set(readings.filter { groups.contains($0.group) }.map(\.id))
    }

    /// The faked readings say nothing about what the real ones have passed.
    private func rebase(_ watch: QuotaWatch, on tab: TaskTab) {
        store(
            QuotaWatch(
                providerID: watch.providerID, thresholds: watch.thresholds, isQuiet: watch.isQuiet,
                readings: sources.readings(for: tab), now: now()
            ),
            on: tab
        )
    }

    private func send(_ alerts: [QuotaWatch.Alert], to tab: TaskTab, isQuiet: Bool) {
        let windows = Set(alerts.map(\.windowID))
        delivery.withdrawQuotaAlerts(from: tab.id, on: windows)
        let note = ChildSessionWakePolicy.Note(
            childID: nil,
            text: ChildSessionFormats.quotaAlertNote(alerts, provider: tab.provider.quotaName, now: now()),
            kind: .fromOutside,
            quotaWindows: windows,
            waitingID: UUID()
        )
        delivering = delivery.deliverQuotaAlert(note, to: tab, isQuiet: isQuiet)
    }

    // MARK: - Ending

    /// `withdrawing` names the windows whose unread alerts no longer hold,
    /// or nil for every one.
    @discardableResult
    private func end(_ tabID: UUID, withdrawing windows: Set<String>?) -> Bool {
        guard watches.removeValue(forKey: tabID) != nil else { return false }
        delivery.withdrawQuotaAlerts(from: tabID, on: windows)
        return true
    }

    private func endPassedWatches() {
        let date = now()
        for (tabID, watch) in watches {
            var next = watch
            let endedWindows = next.endPassedGroups(at: date)
            guard !endedWindows.isEmpty else { continue }
            let tab = storedTab(tabID)
            if next.hasEnded {
                end(tabID, withdrawing: endedWindows)
                if let tab { clear(tab) }
            } else {
                delivery.withdrawQuotaAlerts(from: tabID, on: endedWindows)
                if let tab { store(next, on: tab) }
            }
        }
        scheduleEndCheck()
    }

    /// The clock turns the toggle off even when no reading follows the reset.
    private func scheduleEndCheck() {
        cancelEndCheck?()
        cancelEndCheck = nil
        guard let next = watches.values.compactMap(\.nextGroupEnd).min() else { return }
        cancelEndCheck = scheduleCheck(next) { [weak self] in
            self?.cancelEndCheck = nil
            self?.endPassedWatches()
        }
    }

    // MARK: - Persistence

    private func store(_ watch: QuotaWatch, on tab: TaskTab) {
        guard watches[tab.id] != watch else { return }
        watches[tab.id] = watch
        guard let data = try? JSONEncoder().encode(watch) else { return }
        tab.quotaWatchJSON = String(decoding: data, as: UTF8.self)
        save(tab)
    }

    private func clear(_ tab: TaskTab) {
        guard !tab.quotaWatchJSON.isEmpty else { return }
        tab.quotaWatchJSON = ""
        save(tab)
    }

    private func save(_ tab: TaskTab) {
        do {
            try tab.modelContext?.save()
        } catch {
            Log.agent.error("Could not save a tab's quota watch: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func openTab(_ id: UUID) -> TaskTab? { TaskStore.openTab(id, in: context) }

    private func storedTab(_ id: UUID) -> TaskTab? {
        try? context?.fetch(FetchDescriptor<TaskTab>(predicate: #Predicate { $0.id == id })).first
    }
}
