import CoreGraphics
import EmulatorControl
import Foundation
import Observation
import ScrcpyControl

/// Receives frames on the main actor. Frames bypass observation entirely, so a
/// streaming device never invalidates a SwiftUI view.
@MainActor
protocol DeviceFrameSink: AnyObject {
    var requestedPixelSize: CGSize { get }
    func present(_ frame: DeviceFrame)
    /// Input sent before the connection finished was dropped, so a sink re-sends any state it syncs.
    func deviceDidConnect()
}

extension DeviceFrameSink {
    func deviceDidConnect() {}
}

enum DeviceSessionState: Equatable {
    case needsDevice
    case locating
    case notRunning
    case booting
    /// A simulator on its way down, which takes Boot only once it is down.
    case shuttingDown
    case connecting
    case connected
    /// A physical device that is ready but unconnected because no sink watches it. The next sink connects.
    case suspended
    /// The user turned streaming off to save bandwidth. Only `resumeStreaming()` reconnects.
    case streamingPaused
    case disconnected(String)
    case failed(String)
    /// Waiting for Device Streaming to reserve a remote device and activate it.
    case reserving
    /// The remote device's reservation ended, by expiry, inactivity or the user.
    case reservationEnded
    /// A Device Streaming command failed, before or after the reservation existed.
    case reservationFailed(String)
    /// The user ended the reservation, and Device Streaming hasn't confirmed it yet.
    case endingReservation
    /// The reservation couldn't be ended, so it may still be billed.
    case releaseFailed(String)
}

extension ScrcpyVideoLimits {
    /// A remote device streams over the internet, so it sends less than a USB one.
    nonisolated static let remoteDevice = ScrcpyVideoLimits(maxSize: 1280, videoBitRate: 4_000_000, maxFps: 30)
}

/// One tab's link to one device. It streams frames only while a sink is
/// attached, and closing it never stops an emulator.
@MainActor
@Observable
final class DeviceSession {
    /// How long a physical device stays connected after its last sink leaves. Reconnecting costs
    /// about a second, which a quick tab switch shouldn't pay; a phone encoding for a hidden tab
    /// costs battery and heat.
    static let physicalIdleStopDelay: Duration = .seconds(5)
    /// How often a remote tab asks whether its reservation is still active, which catches an end
    /// from inactivity.
    static let reservationPollInterval: TimeInterval = 60
    /// Past the local expiry the service may not have ended the reservation yet, so the monitor keeps asking, no faster than this.
    static let reservationMinimumPoll: TimeInterval = 15
    static let extendMinutes = 15
    static let turnFailureDuration: Duration = .seconds(6)
    /// Longer than a fold that works takes.
    static let slowFoldDelay: Duration = .seconds(1.5)

    let tabID: UUID
    private(set) var target: DeviceTarget?
    private(set) var displayName: String?
    private(set) var state: DeviceSessionState {
        didSet {
            guard state != oldValue else { return }
            endedReservationName = nil
            EmulatorLog.info("\(logPrefix) state \(oldValue) -> \(state)")
        }
    }
    /// Natural-orientation device pixels, the space touches are sent in.
    private(set) var deviceSize: CGSize? {
        didSet {
            let aspect = DeviceToolbarPlacement.aspect(of: deviceSize, keeping: toolbarAspect)
            if aspect != toolbarAspect { toolbarAspect = aspect }
        }
    }
    private(set) var toolbarAspect: CGFloat?
    private(set) var rotation: DeviceRotation = .portrait
    @ObservationIgnored private(set) var pendingTurn: PendingTurn?
    /// The mounting that `rotation` includes.
    @ObservationIgnored private var frameMounting = DeviceRotation.portrait
    private(set) var turnFailure: TurnFailure?
    /// Kept until the user dismisses it or the device reaches that posture, since it says how to recover.
    private(set) var foldFailure: FoldFailure?
    /// Reservations this tab left behind that couldn't be ended. Each stays until a retry ends
    /// it, it expires, or the user dismisses it.
    private(set) var releaseFailures: [ReleaseFailure] = []
    /// The device whose reservation a retry just ended, until the tab leaves the picker.
    private(set) var endedReservationName: String?
    /// What VoiceOver should say about a release once the tab is on screen.
    var releaseAnnouncement: ReleaseAnnouncement?
    /// Finishes once the session has acted on the latest release's outcome.
    @ObservationIgnored private(set) var releaseFollowUp: Task<Void, Never>?
    /// The posture a slow fold is still moving to.
    private(set) var slowFold: DevicePosture?
    private(set) var isStreaming = false
    /// The remote device's reservation, kept after it ends so the view can still read it.
    private(set) var reservation: RemoteReservation?
    /// Nil while unknown.
    private(set) var autoRotate: Bool?
    /// Empty for a device without a hinge.
    private(set) var postures: [DevicePosture] = []
    private(set) var posture: DevicePosture?
    /// The latest `setPosture` until the device answers it. Frames still show the old posture meanwhile.
    @ObservationIgnored private var pendingPosture: UUID?
    /// Counts `setPosture` calls, so an answer to an older question is recognized.
    @ObservationIgnored private var postureChanges = 0
    @ObservationIgnored private var framePosture: DevicePosture?
    private(set) var remoteDetails: RemoteDeviceDetails?
    private(set) var isExtending = false
    var extendError: String?
    /// Empty until a scrcpy stream connects.
    private(set) var videoQualityLevels: [String] = []
    private(set) var videoQualityLevel = 0
    private(set) var videoQualityChoice: VideoQualityChoice = .automatic
    /// Known once a simulator's listing is read.
    private(set) var simulatorForm: SimulatorForm?

    /// Called when the user picks a device, so the tab can persist it.
    @ObservationIgnored var onDeviceChange: ((_ target: DeviceTarget?, _ displayName: String?) -> Void)?
    @ObservationIgnored var onRemoteDetailsChange: ((RemoteDeviceDetails?) -> Void)?
    /// What device leases follow: a reservation reaching adb, failing to start, or ending.
    @ObservationIgnored var onReservationEvent: ((ReservationEvent) -> Void)?

    enum ReservationEvent: Equatable {
        /// Also sent on every reconnect, whose adb port is new.
        case attached(reservationID: String, serial: String)
        case failed(String)
        /// The id is nil when the reservation ended before `create` named it.
        case ended(reservationID: String?)
    }

    @ObservationIgnored private let discovery: EmulatorDiscovery
    @ObservationIgnored private let physicalDiscovery: PhysicalDeviceDiscovery
    @ObservationIgnored private let makeConnection: (ResolvedDevice) -> DeviceConnecting
    @ObservationIgnored private let simulatorCatalog: () async -> SimulatorCatalog.Listing
    @ObservationIgnored private let simulatorBootSleep: (Duration) async -> Void
    @ObservationIgnored private let simulatorCapsLock: SimulatorGuestCapsLock
    @ObservationIgnored private let idleSleep: (Duration) async -> Void
    @ObservationIgnored private let turnFailureSleep: (Duration) async -> Void
    @ObservationIgnored private let slowFoldSleep: (Duration) async -> Void
    @ObservationIgnored private var turnFailureExpiry: Task<Void, Never>?
    @ObservationIgnored private let mdnsAvailable: @Sendable (_ adb: URL) async -> Bool
    @ObservationIgnored private var connection: DeviceConnecting?
    /// What `connection` was made for, so a suspended session can reconnect without a fresh lookup.
    @ObservationIgnored private var connectedDevice: ResolvedDevice?
    @ObservationIgnored private var sinks: [ObjectIdentifier: WeakSink] = [:]
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var streamPixelSize: CGSize = .zero
    @ObservationIgnored private var idleStopTask: Task<Void, Never>?
    @ObservationIgnored private var lastFrame: DeviceFrame?
    @ObservationIgnored private var workTask: Task<Void, Never>?
    @ObservationIgnored private var adjustments: [Adjustment: Task<Void, Never>] = [:]
    @ObservationIgnored private var started = false
    @ObservationIgnored private var isClosed = false
    @ObservationIgnored private let remoteCLI: AndroidCLIRunning
    @ObservationIgnored private let ledger: RemoteReservationLedger
    @ObservationIgnored private let reservationSleep: (Duration) async -> Void
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let recordReservation: @MainActor (_ modelID: String) -> Void
    @ObservationIgnored private var reservationMonitor: Task<Void, Never>?
    /// Ignored by observation because it absorbs every frame.
    @ObservationIgnored private var videoQuality: VideoQualityGovernor?

    init(
        tabID: UUID,
        target: DeviceTarget?,
        displayName: String? = nil,
        remoteDetails: RemoteDeviceDetails? = nil,
        discovery: EmulatorDiscovery = .shared,
        physicalDiscovery: PhysicalDeviceDiscovery = .shared,
        makeConnection: @escaping (ResolvedDevice) -> DeviceConnecting = DeviceSession.liveConnection,
        idleSleep: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        turnFailureSleep: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        slowFoldSleep: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        mdnsAvailable: @escaping @Sendable (_ adb: URL) async -> Bool = { await ADBWireless.mdnsAvailable(adb: $0) },
        remoteCLI: AndroidCLIRunning = AndroidCLI.shared,
        ledger: RemoteReservationLedger = .shared,
        reservationSleep: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        now: @escaping () -> Date = Date.init,
        recordReservation: @escaping @MainActor (_ modelID: String) -> Void = DeviceSession.recordLiveReservation,
        simulatorCatalog: @escaping () async -> SimulatorCatalog.Listing = { await SimulatorCatalog.list() },
        simulatorBootSleep: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        simulatorCapsLock: SimulatorGuestCapsLock = .shared
    ) {
        self.tabID = tabID
        self.target = target
        self.displayName = displayName
        self.discovery = discovery
        self.physicalDiscovery = physicalDiscovery
        self.makeConnection = makeConnection
        self.idleSleep = idleSleep
        self.turnFailureSleep = turnFailureSleep
        self.slowFoldSleep = slowFoldSleep
        self.mdnsAvailable = mdnsAvailable
        self.remoteCLI = remoteCLI
        self.ledger = ledger
        self.reservationSleep = reservationSleep
        self.now = now
        self.recordReservation = recordReservation
        self.simulatorCatalog = simulatorCatalog
        self.simulatorBootSleep = simulatorBootSleep
        self.simulatorCapsLock = simulatorCapsLock
        state = target == nil ? .needsDevice : .locating
        // A quit ends every reservation, so a remote tab from an earlier run only offers Reserve Again.
        if case .remote = target {
            self.remoteDetails = remoteDetails
            state = .reservationEnded
        }
    }

    nonisolated static func liveConnection(for device: ResolvedDevice) -> DeviceConnecting {
        switch device {
        case .emulator(let emulator): EmulatorDeviceConnection(emulator: emulator)
        case .physical(let serial, let adbURL, let videoLimits):
            PhysicalDeviceConnection(serial: serial, adbURL: adbURL, videoLimits: videoLimits)
        case .simulator(let udid, let developerDirectory, let form):
            SimulatorDeviceConnection(udid: udid, developerDirectory: developerDirectory, form: form)
        }
    }

    private static func recordLiveReservation(_ modelID: String) {
        #if DEBUG
        guard FakeDeviceStreaming.active == nil else { return }
        #endif
        AppSettings.shared.recordRemoteDeviceReservation(modelID)
    }

    var isConnected: Bool { state == .connected }
    var isWifi: Bool {
        guard case .physical(let identifier) = target else { return false }
        return PhysicalDeviceIdentity.isWifi(identifier) || ADBWireless.isNetworkSerial(identifier)
    }
    /// False once a Wi-Fi tab found its phone missing and adb's mDNS unavailable, since adb then
    /// can't reconnect a paired phone by itself.
    private(set) var wifiReconnectsByItself = true
    /// False once a physical tab found its phone missing because no adb was found at all.
    private(set) var adbFound = true
    var isPhysical: Bool { target?.isPhysical == true || isRemote }
    var isSimulator: Bool { target?.isSimulator == true }
    /// A phone follows its own sensor, a remote device only toggles, and `SimulatorForm.rotates` says which simulators turn.
    var rotatesBothWays: Bool { target?.isEmulator == true || (isSimulator && simulatorForm?.rotates == true) }
    var isRemote: Bool {
        if case .remote = target { return true }
        return state == .reserving || remoteDetails != nil
    }
    var canPauseStreaming: Bool { isPhysical && (isConnected || state == .suspended || state == .connecting) }
    var canShutDownEmulator: Bool { isConnected && target?.isEmulator == true }
    /// Whether the reservation is still billed and can be extended or ended.
    var hasLiveReservation: Bool {
        state != .reservationEnded && reservation.map { !$0.isReleased && $0.reservationID != nil } ?? false
    }
    /// Also true while `create` runs, which ending cancels.
    var canEndReservation: Bool { hasLiveReservation || state == .reserving }
    var isEndingReservation: Bool { state == .endingReservation }
    /// The adb serial a live reservation attached, which the picker leaves out of its device list.
    var remoteSerial: String? { reservation?.serial }

    private var logPrefix: String { "tab \(tabID.uuidString.prefix(8)) [\(target?.identifier ?? "no device")]" }

    /// Reattaches to the tab's device if it is already running. Never boots one.
    func start() {
        guard !started else { return }
        started = true
        locate()
    }

    func locate() {
        locate(waitingForSink: true)
    }

    /// Shows `target` in a session with no device yet, or looks again for one it already names
    /// that isn't running. A session on another device keeps it. A phone counts as the same
    /// device over USB and Wi-Fi.
    func point(at target: DeviceTarget, displayName: String?) {
        if let current = self.target {
            guard physicalDiscovery.namesSameDevice(current, target) else { return }
        } else {
            choose(target, displayName: displayName)
        }
        started = true
        switch state {
        case .needsDevice, .notRunning, .disconnected, .failed: locate()
        default: break
        }
    }

    /// `waitingForSink` false is for the picker, whose own view is no sink but is about to be replaced by one.
    private func locate(waitingForSink: Bool) {
        guard let target else {
            state = .needsDevice
            return
        }
        if case .remote = target, reservation == nil || reservation?.isReleased == true {
            state = .reservationEnded
            return
        }
        state = .locating
        runWork { [weak self] in
            guard let self else { return }
            switch target {
            case .emulator(let avdID):
                await discovery.refresh()
                guard !Task.isCancelled else { return }
                if let running = discovery.running.first(where: { $0.avdID == avdID && $0.grpcToken != nil }) {
                    connect(to: .emulator(running))
                } else {
                    state = .notRunning
                }
            case .physical(let identifier):
                await physicalDiscovery.refreshListing()
                guard !Task.isCancelled else { return }
                // A USB phone listed under the saved serial needs no Wi-Fi serial number read first.
                if !physicalDiscovery.devices.contains(where: { $0.serial == identifier && $0.isReady && !$0.isNetwork }) {
                    await physicalDiscovery.resolveListedSerialNumbers(retryingFailedReads: true)
                    guard !Task.isCancelled else { return }
                }
                if let adbURL = physicalDiscovery.adbURL, let serial = physicalDiscovery.readySerial(for: identifier) {
                    upgradeSavedAddress(identifier)
                    let device = ResolvedDevice.physical(serial: serial, adbURL: adbURL)
                    if hasSinks || !waitingForSink {
                        connect(to: device)
                    } else {
                        // A hidden tab would start the phone's encoder only to stop it after the grace period.
                        connectedDevice = device
                        state = .suspended
                    }
                } else {
                    let adbFound = physicalDiscovery.adbURL != nil
                    if adbFound != self.adbFound { self.adbFound = adbFound }
                    if isWifi {
                        let reconnects = if let adbURL = physicalDiscovery.adbURL { await mdnsAvailable(adbURL) } else { false }
                        guard !Task.isCancelled else { return }
                        if reconnects != wifiReconnectsByItself { wifiReconnectsByItself = reconnects }
                    }
                    state = .notRunning
                }
            case .remote:
                guard let reservation, !reservation.isReleased else { return }
                let status = await reservation.status()
                guard self.reservation === reservation, !Task.isCancelled, !reservation.isReleased else { return }
                switch status {
                case .ended:
                    reservationDidEnd(reservation)
                case .unknown(let message):
                    state = .reservationFailed(message)
                    startReservationMonitor(reservation)
                case .active:
                    await attachReservation(reservation, waitingForSink: waitingForSink)
                }
            case .simulator(let udid):
                await locateSimulator(udid)
            }
        }
    }

    // MARK: Simulators

    /// How long a tab waits on a simulator someone else is booting, polling once a second.
    static let simulatorBootPolls = 180
    /// How long a tab waits on a simulator shutting down before it gives up, polling once a second.
    static let simulatorShutdownPolls = 60
    /// How many lists that name other simulators but not this one a tab reads before failing.
    static let simulatorMissingReads = 3
    /// How many failed `simctl list` runs in a row a tab retries before showing the last error.
    static let simulatorFailedReads = 3

    /// A shut-down simulator shows Boot rather than an error, since booting it is one click, unless
    /// `bootsIfDown` and the first read finds it down. One that is booting, by hand or for another
    /// claim, is waited on, and so is one shutting down, which simctl can't boot until it is down.
    /// A cold CoreSimulatorService lists nothing at all, so an empty list is read again rather than
    /// taken to mean the simulator is gone, and a failed listing is retried, since simctl can fail
    /// while CoreSimulatorService restarts.
    private func locateSimulator(_ udid: String, bootsIfDown: Bool = false) async {
        var (bootPolls, shutdownPolls, missingReads, failedReads) = (0, 0, 0, 0)
        var isFirstRead = true
        while !Task.isCancelled {
            let listing = await simulatorCatalog()
            guard !Task.isCancelled, target == .simulator(udid: udid) else { return }
            switch listing {
            case .unavailable:
                state = .failed("No Xcode is selected. Install Xcode, then select it with `xcode-select -s`.")
                return
            case .failed(let message):
                failedReads += 1
                guard failedReads < Self.simulatorFailedReads else {
                    state = .failed(message)
                    return
                }
            case .listed(let developerDirectory, let simulators):
                failedReads = 0
                guard let simulator = simulators.first(where: { $0.udid == udid }) else {
                    if simulators.isEmpty { bootPolls += 1 } else { missingReads += 1 }
                    guard bootPolls <= Self.simulatorBootPolls, missingReads < Self.simulatorMissingReads else {
                        state = .failed("No available simulator has the UDID \(udid). It may have been deleted, or its runtime removed.")
                        return
                    }
                    break
                }
                defer { isFirstRead = false }
                if simulator.form != simulatorForm { simulatorForm = simulator.form }
                if simulator.isBooted {
                    connect(to: .simulator(udid: udid, developerDirectory: developerDirectory, form: simulator.form))
                    return
                }
                // Whatever brings it up next boots the guest fresh.
                simulatorCapsLock.reset(udid: udid)
                if simulator.isShuttingDown {
                    guard shutdownPolls < Self.simulatorShutdownPolls else {
                        state = .failed("The simulator did not finish shutting down within a minute.")
                        return
                    }
                    shutdownPolls += 1
                    if state != .shuttingDown { state = .shuttingDown }
                } else if simulator.isUp {
                    guard bootPolls < Self.simulatorBootPolls else {
                        state = .failed("The simulator did not finish booting within three minutes.")
                        return
                    }
                    bootPolls += 1
                    if state != .booting { state = .booting }
                } else if bootsIfDown && isFirstRead {
                    bootSimulator(udid)
                    return
                } else {
                    state = .notRunning
                    return
                }
            }
            await simulatorBootSleep(.seconds(1))
        }
    }

    /// Shows a simulator the picker listed, booting it first when it is down. The picker's list may
    /// be stale, so the simulator's state is read again before choosing, and one found booted is
    /// shown rather than booted.
    func show(_ simulator: Simulator) {
        choose(.simulator(udid: simulator.udid), displayName: simulator.name)
        simulatorForm = simulator.form
        bootOrShowSimulator(simulator.udid)
    }

    private func bootOrShowSimulator(_ udid: String) {
        state = .locating
        runWork { [weak self] in await self?.locateSimulator(udid, bootsIfDown: true) }
    }

    private func bootSimulator(_ udid: String) {
        state = .booting
        runWork { [weak self] in
            guard let self else { return }
            do {
                try await DeviceLeaseCoordinator.shared.bootSimulator(udid, tabID: tabID)
            } catch {
                guard !Task.isCancelled else { return }
                EmulatorLog.error("\(logPrefix) simulator boot failed: \(DeviceLeaseCoordinator.describe(error))")
                state = .failed(DeviceLeaseCoordinator.describe(error))
                return
            }
            guard !Task.isCancelled, target == .simulator(udid: udid) else { return }
            locate()
        }
    }

    /// A tab saved under a Wi-Fi address, because the serial number couldn't be read when it was
    /// picked, switches to `wifi:<serialno>` once it can be, whichever transport found the phone.
    private func upgradeSavedAddress(_ identifier: String) {
        guard !PhysicalDeviceIdentity.isWifi(identifier), ADBWireless.isNetworkSerial(identifier),
              target == .physical(serial: identifier),
              let hardware = physicalDiscovery.hardwareSerial(ofIdentifier: identifier)
        else { return }
        choose(.physical(serial: PhysicalDeviceIdentity.wifi(hardwareSerial: hardware)), displayName: displayName)
    }

    // MARK: Remote devices

    func reserve(_ model: RemoteDeviceModel, projectID: String) {
        reserve(details: RemoteDeviceDetails(projectID: projectID, model: model.id), displayName: model.name)
    }

    /// For `plume devices`, which names the model by its `codename/api` id.
    func reserve(modelID: String, displayName: String, projectID: String) {
        reserve(details: RemoteDeviceDetails(projectID: projectID, model: modelID), displayName: displayName)
    }

    /// Reserves the same model again after a reservation ended or failed.
    func reserveAgain() {
        guard let remoteDetails, remoteDetails.model != nil else { return }
        reserve(details: RemoteDeviceDetails(projectID: remoteDetails.projectID, model: remoteDetails.model), displayName: displayName)
    }

    private func reserve(details: RemoteDeviceDetails, displayName: String?) {
        cancelWork()
        stopReservationMonitor()
        disconnect()
        releaseReservation()
        let reservation = RemoteReservation(
            projectID: details.projectID, model: details.model, cli: remoteCLI, ledger: ledger, now: now,
            listADB: physicalDiscovery.list
        )
        self.reservation = reservation
        remoteDetails = details
        self.displayName = displayName
        state = .reserving
        EmulatorLog.info("\(logPrefix) reserving \(details.model ?? "?") in \(details.projectID)")
        runWork { [weak self] in
            do {
                try await reservation.create()
            } catch {
                guard let self, self.reservation === reservation, !reservation.isReleased, !(error is CancellationError) else { return }
                EmulatorLog.error("\(logPrefix) reserving failed: \(error.localizedDescription)")
                // A create that printed an id before failing still holds a billed reservation.
                release(reservation)
                state = .reservationFailed(error.localizedDescription)
                reservation.hasReportedEnd = true
                onReservationEvent?(.failed(error.localizedDescription))
                return
            }
            guard let self, self.reservation === reservation, !Task.isCancelled, !reservation.isReleased,
                  let id = reservation.reservationID
            else { return }
            if let model = details.model { recordReservation(model) }
            choose(.remote(reservationID: id), displayName: displayName)
            // Cleared so the tab persists the details even when they match what was requested.
            remoteDetails = nil
            updateRemoteDetails(from: reservation)
            await attachReservation(reservation, waitingForSink: false)
        }
    }

    /// Connects an active reservation to adb, then streams it like a USB device.
    private func attachReservation(_ reservation: RemoteReservation, waitingForSink: Bool) async {
        updateRemoteDetails(from: reservation)
        startReservationMonitor(reservation)
        let serial: String
        do {
            serial = try await reservation.connect()
        } catch {
            guard self.reservation === reservation, !Task.isCancelled else { return }
            state = .reservationFailed(error.localizedDescription)
            onReservationEvent?(.failed(error.localizedDescription))
            return
        }
        if let id = reservation.reservationID { onReservationEvent?(.attached(reservationID: id, serial: serial)) }
        await physicalDiscovery.refreshListing()
        guard self.reservation === reservation, !Task.isCancelled else { return }
        guard let adbURL = physicalDiscovery.adbURL else {
            state = .reservationFailed("adb wasn't found.")
            return
        }
        let device = ResolvedDevice.physical(serial: serial, adbURL: adbURL, videoLimits: .remoteDevice)
        if hasSinks || !waitingForSink {
            connect(to: device)
        } else {
            connectedDevice = device
            state = .suspended
        }
    }

    func extendReservation(minutes: Int = DeviceSession.extendMinutes) {
        guard let reservation, hasLiveReservation, !isExtending else { return }
        isExtending = true
        Task { [weak self] in
            do {
                try await self?.extend(reservation, minutes: minutes)
            } catch {
                EmulatorLog.error("extending the reservation failed: \(error.localizedDescription)")
                self?.extendError = error.localizedDescription
            }
            self?.isExtending = false
        }
    }

    /// Extends the reservation so it lasts until at least `date`, for a lease renewed past it.
    func extendReservation(until date: Date) async throws {
        guard let reservation, hasLiveReservation else { throw CLIFailure("the device tab holds no live reservation") }
        if reservation.expiresAt == nil, await reservation.status() == .ended {
            throw CLIFailure("the reservation has ended")
        }
        guard let expiresAt = reservation.expiresAt else {
            throw CLIFailure("Device Streaming didn't say when the reservation expires, so it wasn't extended; try again")
        }
        let short = date.timeIntervalSince(expiresAt)
        guard short > 0 else { return }
        try await extend(reservation, minutes: Int((short / 60).rounded(.up)))
    }

    private func extend(_ reservation: RemoteReservation, minutes: Int) async throws {
        try await reservation.extend(minutes: minutes)
        guard self.reservation === reservation else { return }
        updateRemoteDetails(from: reservation)
        startReservationMonitor(reservation)
    }

    /// Ends a reservation whose claimant can't use it, keeping the failure on screen.
    func abandonReservation(reason: String) {
        guard let reservation, !reservation.isReleased else { return }
        EmulatorLog.info("\(logPrefix) abandoning the reservation: \(reason)")
        cancelWork()
        stopReservationMonitor()
        disconnect()
        releaseReservation()
        state = .reservationFailed(reason)
    }

    /// Ends the reservation and returns to the picker once Device Streaming confirms it.
    func endReservation() {
        guard reservation != nil, state != .endingReservation else { return }
        EmulatorLog.info("\(logPrefix) ending the reservation")
        guard canEndReservation else {
            changeDevice()
            return
        }
        cancelWork()
        stopReservationMonitor()
        disconnect()
        state = .endingReservation
        releaseReservation()
    }

    private func reservationDidEnd(_ ended: RemoteReservation) {
        guard reservation === ended else { return }
        stopReservationMonitor()
        disconnect()
        state = .reservationEnded
        releaseAnnouncement = nil
        releaseReservation()
    }

    private func updateRemoteDetails(from reservation: RemoteReservation) {
        let details = RemoteDeviceDetails(projectID: reservation.projectID, model: reservation.model, expiresAt: reservation.expiresAt)
        guard details != remoteDetails else { return }
        remoteDetails = details
        onRemoteDetailsChange?(details)
    }

    /// Wakes at the expiry, or every poll interval if that's sooner, and asks the service.
    private func startReservationMonitor(_ reservation: RemoteReservation) {
        reservationMonitor?.cancel()
        reservationMonitor = Task { [weak self, reservationSleep, now] in
            while !Task.isCancelled {
                let untilExpiry = reservation.expiresAt.map { $0.timeIntervalSince(now()) } ?? Self.reservationPollInterval
                await reservationSleep(.seconds(min(Self.reservationPollInterval, max(Self.reservationMinimumPoll, untilExpiry))))
                guard !Task.isCancelled, !reservation.isReleased else { return }
                let status = await reservation.status()
                guard !Task.isCancelled, let self, self.reservation === reservation else { return }
                if status == .ended {
                    EmulatorLog.info("\(logPrefix) the reservation ended")
                    reservationDidEnd(reservation)
                    return
                }
                // A failure can be a passing network or auth error while the reservation still bills.
                if status == .active, case .reservationFailed = state {
                    EmulatorLog.info("\(logPrefix) the reservation is active, reconnecting")
                    state = .locating
                    runWork { [weak self] in await self?.attachReservation(reservation, waitingForSink: true) }
                    return
                }
                updateRemoteDetails(from: reservation)
            }
        }
    }

    private func stopReservationMonitor() {
        reservationMonitor?.cancel()
        reservationMonitor = nil
    }

    func attach(_ emulator: RunningEmulator) {
        choose(.emulator(avdID: emulator.avdID), displayName: emulator.avdName)
        connect(to: .emulator(emulator))
    }

    /// Connects without listing adb again, since the picker just did. A Wi-Fi device's serial
    /// number is read first if discovery hasn't yet, so the tab never persists its passing address.
    func attach(_ device: PhysicalDevice) {
        disconnect()
        state = .locating
        let targetBeforePick = target
        runWork { [weak self] in
            guard let self else { return }
            let identifier = await physicalDiscovery.resolvedIdentifier(forSerial: device.serial)
            guard !Task.isCancelled else {
                // Whatever cancelled the pick and set no state of its own leaves the tab as it was.
                if workTask == nil, state == .locating { state = target == nil ? .needsDevice : .notRunning }
                return
            }
            // Something else chose a device meanwhile, as `devices.show` can; it wins over the pick.
            guard target == targetBeforePick, state == .locating else {
                if state == .locating { locate() }
                return
            }
            choose(.physical(serial: identifier), displayName: device.displayName)
            guard let adbURL = physicalDiscovery.adbURL else {
                locate(waitingForSink: false)
                return
            }
            connect(to: .physical(serial: device.serial, adbURL: adbURL))
        }
    }

    func boot(_ avd: AVD) {
        choose(.emulator(avdID: avd.id), displayName: avd.displayName)
        bootChosenDevice()
    }

    func bootChosenDevice() {
        if case .simulator(let udid) = target { return bootOrShowSimulator(udid) }
        guard case .emulator(let avdID) = target else { return }
        state = .booting
        runWork { [weak self] in
            guard let self else { return }
            guard let sdk = await AndroidSDKLocator.locate().sdk else {
                state = .failed("No Android SDK was found.")
                return
            }
            let launch: EmulatorLaunch
            var claimID: UUID?
            do {
                claimID = try await DeviceLeaseCoordinator.shared.admitEmulatorBoot(avd: avdID, tabID: tabID)
                try Task.checkCancellation()
                launch = try EmulatorLauncher.boot(
                    avdID: avdID,
                    sdk: sdk,
                    logDirectory: AppPaths.applicationSupport.appending(path: "Emulators"),
                    onExit: { pid in EmulatorLog.info("emulator launcher pid \(pid) for \(avdID) exited") }
                )
                EmulatorLog.info("\(logPrefix) booting, launcher pid \(launch.pid), log \(launch.logURL.path)")
            } catch {
                await DeviceLeaseCoordinator.shared.finishEmulatorBoot(avd: avdID, claimID: claimID, instance: nil)
                guard !Task.isCancelled else { return }
                EmulatorLog.error("\(logPrefix) boot failed: \(error.localizedDescription)")
                state = .failed(error.localizedDescription)
                return
            }
            let tabWork = workTask
            let tracking = DeviceLeaseCoordinator.shared.trackEmulatorBoot(avd: avdID, claimID: claimID) { [self] in
                await waitForBoot(avdID: avdID, launch: launch, tabIsActive: { tabWork?.isCancelled == false })
            }
            await tracking.value
        }
    }

    /// Polls rather than retaining the discovery watcher: a boot is the only
    /// thing waiting, and it gives up on its own.
    private func waitForBoot(
        avdID: String, launch: EmulatorLaunch, tabIsActive: () -> Bool
    ) async -> (serial: String, id: String)? {
        let deadline = ContinuousClock.now + .seconds(180)
        while ContinuousClock.now < deadline, !Task.isCancelled {
            await discovery.refresh()
            if let running = discovery.running.first(where: { isBoot(of: launch, avdID: avdID, $0) }),
               let serial = running.adbSerial, let id = EmulatorScanner.instanceID(of: running) {
                if tabIsActive() { connect(to: .emulator(running)) }
                return (serial, id)
            }
            if launch.hasExited {
                let tail = launch.logTail(lines: 6)
                if tabIsActive() { state = .failed(tail.isEmpty ? "The emulator exited during boot." : tail) }
                return nil
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
        if !Task.isCancelled, tabIsActive() {
            state = .failed("The emulator did not start within three minutes. Its log is at \(launch.logURL.path).")
        }
        return nil
    }

    private func isBoot(of launch: EmulatorLaunch, avdID: String, _ emulator: RunningEmulator) -> Bool {
        emulator.grpcToken != nil
            && EmulatorBootWaiter.isInstance(
                emulator, avdID: avdID, launchedAt: launch.launchedAt, written: EmulatorScanner.modificationDate(of: emulator)
            )
    }

    /// Forgets the device so the tab shows the picker again.
    func changeDevice() {
        cancelWork()
        stopReservationMonitor()
        disconnect()
        releaseReservation()
        if isSimulator { DeviceLeaseCoordinator.shared.abandonSimulatorBoot(tabID: tabID) }
        reservation = nil
        simulatorForm = nil
        autoRotate = nil
        postures = []
        posture = nil
        remoteDetails = nil
        choose(nil, displayName: nil)
        state = .needsDevice
    }

    func shutDownEmulator() {
        guard target?.isEmulator == true, let connection else { return }
        EmulatorLog.info("\(logPrefix) shutting down the emulator")
        cancelWork()
        forgetFold()
        dismissTurnFailure()
        dismissFoldFailure()
        stopStreaming()
        self.connection = nil
        state = .notRunning
        Task {
            try? await connection.shutDown()
            await connection.close()
        }
    }

    func close() {
        EmulatorLog.info("\(logPrefix) closing the session")
        isClosed = true
        cancelWork()
        sinks.removeAll()
        stopReservationMonitor()
        disconnect()
        releaseReservation()
        for failure in releaseFailures { failure.reservation.release() }
    }

    /// Termination skips this: the lease registry drops every remote lease at quit.
    private func releaseReservation() {
        guard let reservation, !reservation.isReleased else { return }
        release(reservation)
        guard !reservation.hasReportedEnd else { return }
        reservation.hasReportedEnd = true
        onReservationEvent?(.ended(reservationID: reservation.reservationID ?? reservation.knownReservationID))
    }

    private func release(_ reservation: RemoteReservation) {
        release(reservation, name: displayName ?? "a remote device")
    }

    private func release(_ reservation: RemoteReservation, name: String) {
        // Device Streaming already said it ended, so a failure costs nothing.
        let hadEnded = self.reservation === reservation && state == .reservationEnded
        let isRetry = reservation.releaseFailure != nil
        let task = reservation.release()
        releaseFollowUp = Task { [weak self] in
            await task.value
            guard let self, !isClosed, !hadEnded else { return }
            if reservation.releaseFailure == nil {
                releaseDidSucceed(reservation, name: name, isRetry: isRetry)
            } else {
                releaseDidFail(reservation, name: name)
            }
        }
    }

    private func isEnding(_ reservation: RemoteReservation) -> Bool {
        self.reservation === reservation && state == .endingReservation
    }

    private func releaseDidSucceed(_ reservation: RemoteReservation, name: String, isRetry: Bool) {
        releaseFailures.removeAll { $0.reservation === reservation }
        if isEnding(reservation) { changeDevice() }
        guard isRetry else { return }
        if state == .needsDevice { endedReservationName = name }
        releaseAnnouncement = ReleaseAnnouncement(text: ReleaseCopy.ended(name))
    }

    /// Only a user still waiting on the release gets the tab's failure card. Anyone else has
    /// moved on, so the failure joins the notices and the tab stays as it is.
    private func releaseDidFail(_ reservation: RemoteReservation, name: String) {
        let failure = ReleaseFailure(reservation: reservation, name: name)
        if isEnding(reservation) {
            state = .releaseFailed(reservation.releaseFailure ?? "")
            startReservationMonitor(reservation)
        } else {
            if self.reservation === reservation { self.reservation = nil }
            guard !failure.hasExpired(at: now()) else {
                releaseFailures.removeAll { $0.id == failure.id }
                return
            }
            if !releaseFailures.contains(where: { $0.id == failure.id }) {
                releaseFailures.append(failure)
                expire(failure)
            }
        }
        releaseAnnouncement = ReleaseAnnouncement(text: failure.message)
    }

    private func expire(_ failure: ReleaseFailure) {
        guard failure.reservation.expiresAt != nil else { return }
        Task { [weak self, reservationSleep, now] in
            // An extension still running when the release failed can move the expiry.
            while let left = failure.reservation.expiresAt?.timeIntervalSince(now()), left > 0 {
                await reservationSleep(.seconds(left))
            }
            guard let self, releaseFailures.contains(where: { $0.id == failure.id }) else { return }
            releaseFailures.removeAll { $0.id == failure.id }
            releaseAnnouncement = nil
        }
    }

    func retryRelease(_ failure: ReleaseFailure) {
        guard !failure.isEnding else { return }
        release(failure.reservation, name: failure.name)
    }

    func dismissReleaseFailure(_ failure: ReleaseFailure) {
        releaseFailures.removeAll { $0.id == failure.id }
    }

    /// Like `close()`, but never waits on the connection, for app termination.
    func terminate() {
        isClosed = true
        cancelWork()
        sinks.removeAll()
        stopReservationMonitor()
        stopStreaming()
        connection?.terminate()
        connection = nil
        reservation?.release(concurrently: true)
    }

    // MARK: Sinks

    func addSink(_ sink: DeviceFrameSink) {
        sinks[ObjectIdentifier(sink)] = WeakSink(sink)
        if streamTask != nil, let lastFrame { sink.present(lastFrame) }
        updateStreaming()
    }

    func removeSink(_ sink: DeviceFrameSink) {
        sinks[ObjectIdentifier(sink)] = nil
        updateStreaming()
    }

    /// A sink's size changed; restart the stream if the largest request moved.
    func sinkSizeChanged() {
        updateStreaming()
    }

    // MARK: Input

    func send(_ input: DeviceInput) {
        guard isConnected else { return }
        connection?.send(input)
    }

    func paste(text: String) {
        guard isConnected, !text.isEmpty else { return }
        connection?.paste(text: text)
    }

    func press(_ button: DeviceButton) {
        guard isConnected, let connection else { return }
        connection.press(button, phase: .down)
        connection.press(button, phase: .up)
    }

    func rotate(clockwise: Bool) {
        guard isConnected, let connection else { return }
        let held = pendingTurn?.held ?? rotation.turned(by: frameMounting.inverse)
        let turn = PendingTurn(held: held.rotated(clockwise: clockwise), framePosture: framePosture)
        let isFolding = pendingPosture != nil
        let postureChanges = postureChanges
        pendingTurn = turn
        dismissTurnFailure()
        adjust(.rotation) { [weak self] in
            // A later click replaces this turn, and then answers for the rotation itself.
            defer { if self?.pendingTurn?.id == turn.id { self?.pendingTurn = nil } }
            do {
                try await connection.rotate(to: turn.held)
            } catch {
                guard let self, self.connection === connection, self.pendingTurn?.id == turn.id, !Task.isCancelled else { return }
                EmulatorLog.error("rotating the device failed: \(error.localizedDescription)")
                showTurnFailure(error.localizedDescription)
                return
            }
            guard let self, self.connection === connection else { return }
            // Frames carry it too, but may arrive later, or not at all without a surface.
            let screenStayed = !isFolding && postureChanges == self.postureChanges && turn.framePosture == self.framePosture
            if self.rotatesBothWays, self.pendingTurn?.id == turn.id, screenStayed {
                self.rotation = turn.held.turned(by: self.frameMounting)
            }
            if self.isRemote { await self.refreshAutoRotate(from: connection) }
        }
    }

    /// The session times it, not the view, since a hidden tab unmounts.
    private func showTurnFailure(_ message: String) {
        dismissTurnFailure()
        let failure = TurnFailure(message: message)
        turnFailure = failure
        turnFailureExpiry = Task { [weak self, turnFailureSleep] in
            await turnFailureSleep(Self.turnFailureDuration)
            guard let self, turnFailure?.id == failure.id else { return }
            dismissTurnFailure()
        }
    }

    func dismissTurnFailure() {
        turnFailureExpiry?.cancel()
        turnFailureExpiry = nil
        if turnFailure != nil { turnFailure = nil }
    }

    func setAutoRotate(_ enabled: Bool) {
        guard isConnected, let connection else { return }
        adjust(.autoRotate) { [weak self] in
            _ = await connection.setAutoRotate(enabled)
            guard let self, self.connection === connection else { return }
            await self.refreshAutoRotate(from: connection)
        }
    }

    /// Shows the new posture at once: the emulator applies it later, so reading it straight back can see the old one.
    func setPosture(_ posture: DevicePosture) {
        guard isConnected, let connection, postures.contains(posture) else { return }
        self.posture = posture
        let change = UUID()
        pendingPosture = change
        postureChanges += 1
        slowFold = nil
        let progress = Task { [weak self, slowFoldSleep] in
            await slowFoldSleep(Self.slowFoldDelay)
            guard !Task.isCancelled, let self, pendingPosture == change else { return }
            slowFold = posture
        }
        adjust(.posture) { [weak self] in
            defer {
                progress.cancel()
                self?.endFold(change)
            }
            do {
                try await connection.setPosture(posture)
                guard let self, self.connection === connection, self.pendingPosture == change else { return }
                self.dismissFoldFailure()
            } catch {
                EmulatorLog.error("setting the posture failed: \(error)")
                guard let self, self.connection === connection, self.pendingPosture == change, !Task.isCancelled else { return }
                self.foldFailure = FoldFailure(posture: posture, message: self.foldFailureMessage(error, posture: posture))
                await self.refreshPosture(from: connection)
            }
        }
    }

    private func endFold(_ change: UUID) {
        if pendingPosture == change { forgetFold() }
    }

    private func forgetFold() {
        pendingPosture = nil
        if slowFold != nil { slowFold = nil }
    }

    /// An error that isn't written for the user, such as a gRPC status, is only logged.
    private func foldFailureMessage(_ error: any Error, posture: DevicePosture) -> String {
        (error as? any LocalizedError)?.errorDescription
            ?? "Couldn't \(posture == .open ? "unfold" : "fold") \(displayName ?? target?.fallbackName ?? "the device")"
    }

    func dismissFoldFailure() {
        if foldFailure != nil { foldFailure = nil }
    }

    private func refreshPosture(from connection: DeviceConnecting) async {
        let changes = postureChanges
        let value = await connection.posture()
        guard self.connection === connection, changes == postureChanges else { return }
        posture = value ?? framePosture
    }

    private func refreshAutoRotate(from connection: DeviceConnecting) async {
        let value = await connection.autoRotate()
        guard self.connection === connection else { return }
        autoRotate = value
    }

    // MARK: Private

    private func choose(_ target: DeviceTarget?, displayName: String?) {
        guard target != self.target || displayName != self.displayName else { return }
        if target != self.target {
            resetVideoQuality(ceiling: nil)
            toolbarAspect = nil
            dismissTurnFailure()
            dismissFoldFailure()
        }
        self.target = target
        self.displayName = displayName
        onDeviceChange?(target, displayName)
    }

    private func connect(to device: ResolvedDevice) {
        disconnect()
        state = .connecting
        let connection = makeConnection(applyingVideoQuality(to: device))
        self.connection = connection
        connectedDevice = device
        switch device {
        case .emulator(let emulator):
            EmulatorLog.info("\(logPrefix) connecting to qemu pid \(emulator.pid) on port \(emulator.grpcPort)")
        case .physical(let serial, _, _):
            EmulatorLog.info("\(logPrefix) connecting to \(serial) through scrcpy-server")
        case .simulator(let udid, _, _):
            EmulatorLog.info("\(logPrefix) connecting to simulator \(udid)")
        }
        runWork { [weak self] in
            do {
                switch device {
                case .emulator(let emulator):
                    await DeviceLeaseCoordinator.shared.showEmulator(emulator.avdID)
                    try Task.checkCancellation()
                case .simulator(let udid, _, _):
                    await DeviceLeaseCoordinator.shared.showSimulator(udid)
                    try Task.checkCancellation()
                case .physical:
                    break
                }
                let info = try await connection.connect()
                guard let self, self.connection === connection else { return }
                deviceSize = info.deviceSize
                postures = info.postures
                pendingTurn = nil
                framePosture = nil
                frameMounting = .portrait
                // Physical frames arrive already rotated; an emulator's rotation is real and outlives a reconnect.
                switch device {
                case .physical: rotation = .portrait
                case .simulator: rotation = info.rotation ?? .portrait
                case .emulator: break
                }
                EmulatorLog.info("\(logPrefix) connected, display \(String(describing: info.deviceSize))")
                state = .connected
                updateStreaming()
                for entry in sinks.values { entry.sink?.deviceDidConnect() }
                if self.isRemote { await self.refreshAutoRotate(from: connection) }
                if !self.postures.isEmpty { await self.refreshPosture(from: connection) }
            } catch {
                guard let self, self.connection === connection else { return }
                lose(connection, reason: error.localizedDescription)
            }
        }
    }

    private func disconnect() {
        forgetFold()
        dismissTurnFailure()
        dismissFoldFailure()
        stopStreaming()
        guard let connection else { return }
        self.connection = nil
        // Starting the release here, not in the task, means a quit straight after still waits for it.
        connection.terminate()
        Task { await connection.close() }
    }

    private func lose(_ lost: DeviceConnecting, reason: String) {
        guard connection === lost else { return }
        EmulatorLog.error("\(logPrefix) lost the connection: \(reason)")
        disconnect()
        state = .disconnected(reason)
        // A remote device drops off adb when its reservation ends.
        if let reservation, !reservation.isReleased {
            runWork { [weak self] in
                guard await reservation.status() == .ended else { return }
                self?.reservationDidEnd(reservation)
            }
        }
    }

    private var hasSinks: Bool {
        sinks.values.contains { $0.sink != nil }
    }

    private func updateStreaming() {
        sinks = sinks.filter { $0.value.sink != nil }
        let sinks = sinks.values.compactMap(\.sink)
        if state == .suspended, !sinks.isEmpty, let connectedDevice {
            EmulatorLog.info("\(logPrefix) a sink returned, reconnecting")
            reconnect(to: connectedDevice)
            return
        }
        guard isConnected, let connection else {
            stopStreaming()
            return
        }
        guard !sinks.isEmpty else {
            if isPhysical { scheduleIdleStop() } else { stopStreaming() }
            return
        }
        cancelIdleStop()
        let size = sinks.map(\.requestedPixelSize).reduce(CGSize.zero) {
            CGSize(width: max($0.width, $1.width), height: max($0.height, $1.height))
        }
        guard size.width >= 1, size.height >= 1 else {
            stopStreaming()
            return
        }
        // A physical device or simulator streams at its native size and the layer scales it.
        if streamTask != nil, size == streamPixelSize || isPhysical || isSimulator { return }
        stopStreaming()
        streamPixelSize = size
        isStreaming = true
        EmulatorLog.info("\(logPrefix) streaming at \(Int(size.width))x\(Int(size.height)) to \(sinks.count) sink(s)")
        let frames = connection.frames(maxPixelSize: size)
        streamTask = Task { [weak self] in
            var isFirstFrame = true
            do {
                for try await frame in frames {
                    guard let self else { return }
                    if isFirstFrame {
                        isFirstFrame = false
                        EmulatorLog.info("\(logPrefix) first frame \(Int(frame.pixelSize.width))x\(Int(frame.pixelSize.height))")
                    }
                    present(frame)
                }
                guard !Task.isCancelled else { return }
                self?.lose(connection, reason: "The device stopped sending frames.")
            } catch {
                guard !Task.isCancelled else { return }
                self?.lose(connection, reason: error.localizedDescription)
            }
        }
    }

    private func present(_ frame: DeviceFrame) {
        if frame.rotation != rotation { rotation = frame.rotation }
        frameMounting = frame.mounting
        if let size = frame.deviceSize, size != deviceSize { deviceSize = size }
        if let shown = frame.posture {
            framePosture = shown
            if shown != posture, pendingPosture == nil { posture = shown }
            if shown == foldFailure?.posture { dismissFoldFailure() }
        }
        lastFrame = frame
        for entry in sinks.values { entry.sink?.present(frame) }
        if let timing = frame.timing, videoQuality?.record(timing) != nil { videoQualityLevelChanged() }
    }

    // MARK: Video quality

    func setVideoQuality(_ choice: VideoQualityChoice) {
        guard videoQuality != nil else { return }
        let changed = videoQuality?.choose(choice) == true
        videoQualityChoice = choice
        if changed { videoQualityLevelChanged() }
    }

    /// The device's own limits are the ladder's ceiling; the connection gets the current level's.
    private func applyingVideoQuality(to device: ResolvedDevice) -> ResolvedDevice {
        guard case .physical(let serial, let adbURL, let ceiling) = device else { return device }
        if videoQuality?.ladder.ceiling != ceiling { resetVideoQuality(ceiling: ceiling) }
        videoQuality?.connectionStarted()
        return .physical(serial: serial, adbURL: adbURL, videoLimits: videoQuality?.limits ?? ceiling)
    }

    private func resetVideoQuality(ceiling: ScrcpyVideoLimits?) {
        videoQuality = ceiling.map(VideoQualityGovernor.init(ceiling:))
        let levels = videoQuality.map { quality in quality.ladder.levels.indices.map(quality.ladder.name(of:)) } ?? []
        if levels != videoQualityLevels { videoQualityLevels = levels }
        if videoQualityLevel != 0 { videoQualityLevel = 0 }
        if videoQualityChoice != .automatic { videoQualityChoice = .automatic }
    }

    /// scrcpy-server takes its limits only at launch, so a new level means a reconnect.
    private func videoQualityLevelChanged() {
        guard let videoQuality else { return }
        videoQualityLevel = videoQuality.level
        EmulatorLog.info("\(logPrefix) video quality \(videoQuality.ladder.name(of: videoQuality.level))")
        guard isConnected, let connectedDevice else { return }
        reconnect(to: connectedDevice)
    }

    private func scheduleIdleStop() {
        guard idleStopTask == nil else { return }
        EmulatorLog.info("\(logPrefix) no sinks, closing the connection in \(Self.physicalIdleStopDelay)")
        idleStopTask = Task { [weak self, idleSleep] in
            await idleSleep(Self.physicalIdleStopDelay)
            guard !Task.isCancelled, let self else { return }
            idleStopTask = nil
            suspend()
        }
    }

    private func suspend() {
        guard isConnected else { return }
        EmulatorLog.info("\(logPrefix) suspending until a sink returns")
        disconnect()
        state = .suspended
    }

    func pauseStreaming() {
        guard canPauseStreaming else { return }
        EmulatorLog.info("\(logPrefix) streaming turned off")
        cancelWork()
        disconnect()
        state = .streamingPaused
    }

    func resumeStreaming() {
        guard state == .streamingPaused, let connectedDevice else { return }
        EmulatorLog.info("\(logPrefix) streaming turned on")
        if hasSinks {
            reconnect(to: connectedDevice)
        } else {
            state = .suspended
        }
    }

    /// A Wi-Fi phone's serial changes with each connection, so it is looked up again rather than
    /// reached at the one it had.
    private func reconnect(to device: ResolvedDevice) {
        if isWifi { locate() } else { connect(to: device) }
    }

    private func cancelIdleStop() {
        idleStopTask?.cancel()
        idleStopTask = nil
    }

    private func stopStreaming() {
        cancelIdleStop()
        if streamTask != nil { EmulatorLog.info("\(logPrefix) stopped streaming") }
        streamTask?.cancel()
        streamTask = nil
        streamPixelSize = .zero
        lastFrame = nil
        if isStreaming { isStreaming = false }
    }

    /// For finding, booting and connecting, which end everything under way.
    private func runWork(_ operation: @escaping @MainActor () async -> Void) {
        cancelWork()
        workTask = Task { await operation() }
    }

    private func cancelWork() {
        workTask?.cancel()
        workTask = nil
        adjustments.values.forEach { $0.cancel() }
        adjustments = [:]
    }

    /// A change to the connected device, which replaces only an earlier one of its own kind.
    private func adjust(_ kind: Adjustment, _ operation: @escaping @MainActor () async -> Void) {
        adjustments[kind]?.cancel()
        adjustments[kind] = Task { await operation() }
    }

    private enum Adjustment {
        case rotation
        case autoRotate
        case posture
    }
}

/// A turn the device hasn't confirmed, which the next click turns on from.
struct PendingTurn {
    let id = UUID()
    /// The way the device will be held, whichever way the screen it shows is mounted.
    let held: DeviceRotation
    /// The posture of the screen shown when it was asked for.
    var framePosture: DevicePosture?
}

struct FoldFailure {
    let id = UUID()
    let posture: DevicePosture
    let message: String
}

/// A reservation that couldn't be ended after the tab moved on from it.
@MainActor
struct ReleaseFailure: Identifiable {
    let reservation: RemoteReservation
    let name: String

    nonisolated var id: ObjectIdentifier { ObjectIdentifier(reservation) }
    var isEnding: Bool { reservation.isReleased }
    var message: String { ReleaseCopy.failed(name) + ". " + ReleaseCopy.charges(untilTime: reservation.expiresAt) }

    func hasExpired(at now: Date) -> Bool {
        reservation.expiresAt.map { $0 <= now } ?? false
    }
}

struct ReleaseAnnouncement: Equatable {
    let id = UUID()
    let text: String
}

enum ReleaseCopy {
    static func ending(_ name: String) -> String { "Ending the reservation for \(name)…" }
    static func ended(_ name: String) -> String { "Reservation for \(name) ended." }
    static func failed(_ name: String) -> String { "Couldn't end the reservation for \(name)" }

    static func charges(untilTime expiresAt: Date?) -> String {
        charges(expiresAt.map { "ends by itself at \($0.formatted(date: .omitted, time: .shortened))" })
    }

    static func charges(minutesLeft: Int?) -> String {
        charges(minutesLeft.flatMap { $0 > 0 ? "ends by itself in \($0) min" : nil })
    }

    private static func charges(_ end: String?) -> String {
        "You may still be charged until it \(end ?? "expires")."
    }
}

/// Why the latest turn didn't happen, until it fades or the user dismisses it.
struct TurnFailure {
    let id = UUID()
    let message: String
}

private struct WeakSink {
    weak var sink: DeviceFrameSink?
    init(_ sink: DeviceFrameSink) { self.sink = sink }
}

extension DeviceRotation {
    nonisolated init(_ rotation: EmulatorRotation) {
        switch rotation {
        case .portrait: self = .portrait
        case .landscape: self = .landscape
        case .reversePortrait: self = .reversePortrait
        case .reverseLandscape: self = .reverseLandscape
        }
    }

    nonisolated var emulatorRotation: EmulatorRotation {
        switch self {
        case .portrait: .portrait
        case .landscape: .landscape
        case .reversePortrait: .reversePortrait
        case .reverseLandscape: .reverseLandscape
        }
    }

    /// Landscape is the portrait device turned counter-clockwise.
    nonisolated func rotated(clockwise: Bool) -> DeviceRotation {
        let counterClockwise: [DeviceRotation] = [.portrait, .landscape, .reversePortrait, .reverseLandscape]
        let index = counterClockwise.firstIndex(of: self) ?? 0
        let step = clockwise ? counterClockwise.count - 1 : 1
        return counterClockwise[(index + step) % counterClockwise.count]
    }
}
