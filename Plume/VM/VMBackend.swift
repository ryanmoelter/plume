import Foundation
import os
import Synchronization
import Virtualization

/// What `VMManager` asks of the host, so its lease and state logic runs against a fake in tests.
/// Every method for one slot runs in the order called; `stop` frees whatever the slot holds, and is
/// harmless when it holds nothing.
protocol VMBackend: AnyObject {
    var hostOSMajor: Int { get }
    /// Called when a guest stops on its own, not through `stop`: a guest-side shutdown or a crash.
    /// `generation` is the one passed to the `start` that booted it.
    var guestDidStop: ((_ slot: Int, _ generation: UInt64, _ reason: String?) -> Void)? { get set }

    func baseImageExists() async -> Bool
    /// The slots whose clone lock another live process holds. This process's own locks never count.
    func clonesHeldElsewhere() async -> Set<Int>
    /// Takes the clone's lock, cloning from the base if the clone is missing. Cancelling the task
    /// kills a `tart clone` in flight.
    func prepareClone(slot: Int) async throws
    /// What a `VZVirtualMachineView` shows the VM through.
    func start(slot: Int, generation: UInt64, worktree: String?) async throws -> VMDisplay?
    /// The guest's address, once ssh answers and the user's console session is unlocked.
    /// `onAddress` hears each address as it's found, once the guest there has shown this VM's MAC.
    func waitUntilReady(slot: Int, onAddress: (String) -> Void) async throws -> String
    /// False when the VM or its service process is still running after it was forced, which keeps
    /// the clone locked.
    func stop(slot: Int, ip: String?) async -> Bool
    func deleteClone(slot: Int) async throws
    /// Ends every `tart` command at once, and cuts every graceful stop, running or to come, to
    /// `gracePeriod` from now before it forces the VM.
    func beginTermination(gracePeriod: TimeInterval)
}

/// Virtualization on one serial queue per slot, which every call on that slot's
/// `VZVirtualMachine` must use. The VM, its delegate and the clone lock never leave that queue.
final class LiveVMBackend: VMBackend {
    let hostOSMajor = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
    var guestDidStop: ((_ slot: Int, _ generation: UInt64, _ reason: String?) -> Void)?

    static let gracefulStopWait: TimeInterval = 20
    static let shutdownCommandTimeout: TimeInterval = 8
    static let readinessPollInterval: Duration = .seconds(2)

    private var runtimes: [Int: VMRuntime] = [:]
    private let termination = VMTermination()

    private func runtime(_ slot: Int) -> VMRuntime {
        if let runtime = runtimes[slot] { return runtime }
        let runtime = VMRuntime(slot: slot, clone: VMPaths.cloneName(slot: slot, os: hostOSMajor))
        runtime.onGuestStop = { [weak self] slot, generation, reason in
            Task { @MainActor in self?.guestDidStop?(slot, generation, reason) }
        }
        runtimes[slot] = runtime
        return runtime
    }

    func baseImageExists() async -> Bool {
        let base = VMPaths.baseName(os: hostOSMajor)
        return await Task.detached(priority: .userInitiated) { VMHost.vmExists(base) }.value
    }

    func clonesHeldElsewhere() async -> Set<Int> {
        let os = hostOSMajor
        return await Task.detached(priority: .userInitiated) {
            Set((1...VMPaths.slotCount).filter { slot in
                VMCloneLock.isHeldElsewhere(path: VMPaths.lockFile(clone: VMPaths.cloneName(slot: slot, os: os)))
            })
        }.value
    }

    func prepareClone(slot: Int) async throws {
        let base = VMPaths.baseName(os: hostOSMajor)
        let termination = termination
        let cancelled = Mutex(false)
        let isCancelled: @Sendable () -> Bool = { termination.isTerminating || cancelled.withLock { $0 } }
        let runtime = runtime(slot)
        try await withTaskCancellationHandler {
            try await runtime.perform { runtime in
                if isCancelled() { throw CancellationError() }
                if runtime.lock == nil {
                    guard let lock = VMCloneLock.acquire(path: VMPaths.lockFile(clone: runtime.clone)) else {
                        throw VMHost.Failure(message: "another Plume is running \(runtime.clone)")
                    }
                    runtime.lock = lock
                }
                if !VMHost.vmExists(runtime.clone) {
                    try VMHost.clone(base: base, to: runtime.clone, isCancelled: isCancelled)
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    func start(slot: Int, generation: UInt64, worktree: String?) async throws -> VMDisplay? {
        try await runtime(slot).start(generation: generation, worktree: worktree)
    }

    /// The DHCP lease is read again on every poll, since the guest can be handed a new address. An
    /// address counts only once the guest there shows this VM's MAC, since a stale lease can name
    /// another clone.
    func waitUntilReady(slot: Int, onAddress: (String) -> Void) async throws -> String {
        let runtime = runtime(slot)
        guard let mac = try await runtime.perform({ $0.macAddress }) else {
            throw VMHost.Failure(message: "\(runtime.clone) isn't running")
        }
        var reported: String?
        while true {
            try Task.checkCancellation()
            let ip = await Task.detached(priority: .utility) { VMHost.ipAddress(forMAC: mac) }.value
            if let ip,
               let result = try? await VMHost.ssh(ip: ip, command: VMHost.readinessQuery, timeout: .seconds(10)),
               result.status == 0,
               VMHost.readinessShowsMAC(result.stdout, mac: mac) {
                if ip != reported {
                    reported = ip
                    onAddress(ip)
                }
                if VMHost.isReady(readinessOutput: result.stdout, mac: mac) { return ip }
            }
            try await Task.sleep(for: Self.readinessPollInterval)
        }
    }

    /// `requestStop()` doesn't shut a logged-in guest down, so the guest is asked over ssh and
    /// `VMStopWait` forces it as the fallback.
    func stop(slot: Int, ip: String?) async -> Bool {
        let runtime = runtime(slot)
        let termination = termination
        let ownGraceEnd = Date().addingTimeInterval(Self.gracefulStopWait)
        let graceEnd: @Sendable () -> Date = { min(ownGraceEnd, termination.graceEnd ?? .distantFuture) }
        let running = (try? await runtime.perform { runtime -> (mac: String?, isRunning: Bool) in
            runtime.isStopping = true
            return (runtime.macAddress, runtime.machine != nil)
        }) ?? (mac: nil, isRunning: false)
        if running.isRunning {
            let shutdownTimeout = min(Self.shutdownCommandTimeout, graceEnd().timeIntervalSinceNow)
            if let ip, let mac = running.mac, shutdownTimeout > 0 {
                _ = try? await VMHost.ssh(ip: ip, command: VMHost.shutdownCommand(mac: mac), timeout: .seconds(shutdownTimeout))
            }
        }
        return await runtime.stop(graceEnd: graceEnd)
    }

    func deleteClone(slot: Int) async throws {
        let termination = termination
        try await runtime(slot).perform { runtime in
            guard runtime.lock == nil, let lock = VMCloneLock.acquire(path: VMPaths.lockFile(clone: runtime.clone)) else {
                throw VMHost.Failure(message: "another Plume is running \(runtime.clone)")
            }
            defer { lock.release() }
            if VMHost.vmExists(runtime.clone) { try VMHost.delete(runtime.clone, isCancelled: { termination.isTerminating }) }
        }
    }

    func beginTermination(gracePeriod: TimeInterval) {
        termination.begin(graceEnd: Date().addingTimeInterval(gracePeriod))
    }
}

/// Set once, when the app quits, and read from the slots' queues.
nonisolated final class VMTermination: Sendable {
    private let state = Mutex<Date?>(nil)

    var graceEnd: Date? { state.withLock { $0 } }
    var isTerminating: Bool { graceEnd != nil }

    func begin(graceEnd: Date) {
        state.withLock { $0 = $0 ?? graceEnd }
    }
}

nonisolated enum VMStopState {
    case stopped
    /// Still starting, or between states.
    case notStoppable
    /// Also what a VM reports while its service tears down a guest that has already powered off.
    case stoppable
}

/// What `VMStopWait` asks of a VM, so its decisions run against a fake in tests.
nonisolated protocol StoppableVM: Sendable {
    var clone: String { get }
    func stopState() async -> VMStopState
    /// Whether the process running the VM is alive. It can outlive a `.stopped` state, and may
    /// hold the clone's disk until it exits.
    func serviceIsRunning() async -> Bool
    func endService() async -> VMHost.ServiceEnd
}

/// Waits for a VM to stop and its service process to exit until `graceEnd`, then forces it, for
/// about `deadline` in all. A VM that can't be stopped yet, such as one still starting, is waited
/// on until it can.
///
/// Forcing never calls `VZVirtualMachine.stop()`: when the guest powers off just before the call,
/// Virtualization traps on the reply and takes Plume down, and nothing public tells that VM from a
/// running one. `docs/vm-testing.md` has the evidence.
nonisolated struct VMStopWait {
    var deadline: Duration = .seconds(60)
    var pollInterval: Duration = .milliseconds(500)

    /// Returns whether the VM stopped and its service exited.
    func run(_ vm: some StoppableVM, graceEnd: @Sendable () -> Date) async -> Bool {
        let end = ContinuousClock.now + deadline
        var lastServiceEnd: VMHost.ServiceEnd?
        while true {
            let state = await vm.stopState()
            if state == .stopped, await !vm.serviceIsRunning() { return true }
            if ContinuousClock.now >= end { return false }
            if state != .notStoppable, Date() >= graceEnd() {
                let serviceEnd = await vm.endService()
                if serviceEnd != lastServiceEnd { log(serviceEnd, clone: vm.clone) }
                lastServiceEnd = serviceEnd
            }
            try? await Task.sleep(for: pollInterval)
        }
    }

    private func log(_ serviceEnd: VMHost.ServiceEnd, clone: String) {
        switch serviceEnd {
        case .killed:
            Log.vm.notice("Killed the service process of \(clone, privacy: .public)")
        case .notFound:
            Log.vm.error("Found no service process to kill for \(clone, privacy: .public)")
        case .failed(let errno):
            Log.vm.error("Couldn't kill the service process of \(clone, privacy: .public): \(String(cString: strerror(errno)), privacy: .public)")
        }
    }
}

/// One slot's VM. Every stored property is touched only on `queue`.
nonisolated final class VMRuntime: NSObject, VZVirtualMachineDelegate, StoppableVM, @unchecked Sendable {
    let slot: Int
    let clone: String
    let cloneDirectory: URL
    let serviceExecutable: String
    let queue: DispatchQueue
    var onGuestStop: (@Sendable (_ slot: Int, _ generation: UInt64, _ reason: String?) -> Void)?

    var lock: VMCloneLock?
    var machine: VZVirtualMachine?
    /// The process running `machine`, and the only one Plume may kill. Recorded once the VM has
    /// started: Virtualization refuses a disk another VM has open, so the process holding the
    /// clone then is this VM's. A later search could find another app's.
    var service: VMCloneLock.Holder?
    var macAddress: String?
    var generation: UInt64 = 0
    var isStopping = false

    init(slot: Int, clone: String, cloneDirectory: URL? = nil, serviceExecutable: String = VMHost.serviceExecutable) {
        self.slot = slot
        self.clone = clone
        self.cloneDirectory = cloneDirectory ?? VMHost.vmDirectory(clone)
        self.serviceExecutable = serviceExecutable
        queue = DispatchQueue(label: "com.ryanmoelter.Plume.vm\(slot)", qos: .userInitiated)
    }

    func perform<T: Sendable>(_ body: @escaping @Sendable (VMRuntime) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try body(self) }) }
        }
    }

    /// `serviceWait` covers a crashed Plume's service, which takes about 3 seconds to exit.
    func start(generation: UInt64, worktree: String?, serviceWait: Duration = .seconds(5)) async throws -> VMDisplay? {
        guard try await services(within: serviceWait, until: \.isEmpty).isEmpty else {
            throw VMHost.Failure(message: "another app is running \(clone)")
        }
        let display = try await startMachine(generation: generation, worktree: worktree)
        await recordService()
        return display
    }

    /// Another app's VM can hold the disk for a moment before Virtualization refuses it, so this
    /// waits until one process is left, and records none if several stay.
    func recordService(wait: Duration = .seconds(5)) async {
        let found = (try? await services(within: wait) { $0.count == 1 }) ?? []
        guard found.count == 1 else {
            Log.vm.error("Found \(found.count) service processes for \(self.clone, privacy: .public), so it can't be forced to stop")
            return
        }
        try? await perform { $0.service = found[0] }
    }

    /// The processes running a VM from this clone, once they satisfy `condition` or `wait` ends.
    private func services(
        within wait: Duration, until condition: ([VMCloneLock.Holder]) -> Bool
    ) async throws -> [VMCloneLock.Holder] {
        let end = ContinuousClock.now + wait
        while true {
            let found = await Task.detached(priority: .userInitiated) { [cloneDirectory, serviceExecutable] in
                VMHost.service(cloneDirectory: cloneDirectory, named: serviceExecutable)
            }.value
            if condition(found) || ContinuousClock.now >= end { return found }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    private func startMachine(generation: UInt64, worktree: String?) async throws -> VMDisplay? {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<VMDisplay?, any Error>) in
            queue.async { [self] in
                do {
                    guard #available(macOS 27.0, *) else { throw VMHost.Failure(message: VMManager.unsupportedMessage) }
                    guard lock != nil else { throw VMHost.Failure(message: "\(clone) isn't locked") }
                    guard machine == nil else {
                        throw VMHost.Failure(message: "\(clone)'s previous VM hasn't stopped; quit Plume to end it")
                    }
                    let share = URL(fileURLWithPath: VMPaths.share(slot), isDirectory: true)
                    try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)
                    let worktreeURL = worktree.map { URL(fileURLWithPath: $0, isDirectory: true) }
                    let configuration = try VMImage.configuration(cloneDirectory: cloneDirectory, worktree: worktreeURL, share: share)
                    let config = try TartVMConfig.parse(Data(contentsOf: cloneDirectory.appending(path: TartVMConfig.fileName)))
                    let machine = VZVirtualMachine(configuration: configuration, queue: queue)
                    machine.delegate = self
                    self.machine = machine
                    self.generation = generation
                    macAddress = config.macAddress
                    isStopping = false
                    let display = VMDisplay(machine: machine)
                    machine.start { result in
                        continuation.resume(with: result.map { display })
                    }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func stopState() async -> VMStopState {
        let state = try? await perform { runtime -> VMStopState in
            guard let machine = runtime.machine, machine.state != .stopped, machine.state != .error else { return .stopped }
            return machine.canStop ? .stoppable : .notStoppable
        }
        return state ?? .stopped
    }

    func serviceIsRunning() async -> Bool {
        (try? await perform { $0.service?.isRunning }) ?? false
    }

    func endService() async -> VMHost.ServiceEnd {
        (try? await perform { $0.service.map(VMHost.endService) }) ?? .notFound
    }

    /// Frees the clone once the VM has stopped. Returns whether it did.
    func stop(wait: VMStopWait = VMStopWait(), graceEnd: @Sendable () -> Date) async -> Bool {
        guard await wait.run(self, graceEnd: graceEnd) else { return false }
        return await tearDown()
    }

    private func tearDown() async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            queue.async { [self] in
                if let machine, machine.state != .stopped, machine.state != .error {
                    return continuation.resume(returning: false)
                }
                machine?.delegate = nil
                machine = nil
                service = nil
                macAddress = nil
                lock?.release()
                lock = nil
                isStopping = false
                continuation.resume(returning: true)
            }
        }
    }

    // MARK: VZVirtualMachineDelegate, called on `queue`

    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        guard !isStopping else { return }
        onGuestStop?(slot, generation, nil)
    }

    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: any Error) {
        guard !isStopping else { return }
        onGuestStop?(slot, generation, error.localizedDescription)
    }
}

/// A running VM as a view shows it. Made on the VM's queue, and attached on the main actor through
/// a `VZVirtualMachineViewAdaptor`, which hands the VM to the view across isolation.
nonisolated final class VMDisplay: @unchecked Sendable {
    private let adaptor: Any

    @available(macOS 27.0, *)
    init(machine: VZVirtualMachine) {
        adaptor = VZVirtualMachineViewAdaptor(virtualMachine: machine)
    }

    @available(macOS 27.0, *)
    @MainActor
    func attach(to view: VZVirtualMachineView) {
        view.adaptor = adaptor as? VZVirtualMachineViewAdaptor
    }

    @available(macOS 27.0, *)
    @MainActor
    static func detach(from view: VZVirtualMachineView) {
        view.adaptor = nil
        view.virtualMachine = nil
    }
}
