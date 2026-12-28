import Foundation
import Synchronization
import Testing
@testable import Plume

/// Stopping a VM waits for the guest, then kills the VM's service process. The VM counts as
/// stopped only once that process has exited.
struct VMStopWaitTests {
    final class FakeVM: StoppableVM {
        struct Script {
            /// The state each poll reads; the last one repeats.
            var states: [VMStopState]
            var stopsWhenServiceEnds: Bool
            var serviceExitsAtPoll: Int
            var polls = 0
            var endedServiceAtPoll: [Int] = []
        }

        let clone = "fake"
        let script: Mutex<Script>

        init(_ states: [VMStopState], stopsWhenServiceEnds: Bool = true, serviceExitsAtPoll: Int = 0) {
            script = Mutex(Script(states: states, stopsWhenServiceEnds: stopsWhenServiceEnds, serviceExitsAtPoll: serviceExitsAtPoll))
        }

        var endedServiceAtPoll: [Int] { script.withLock { $0.endedServiceAtPoll } }
        var polls: Int { script.withLock { $0.polls } }

        func stopState() async -> VMStopState {
            script.withLock {
                $0.polls += 1
                return $0.states.count > 1 ? $0.states.removeFirst() : $0.states[0]
            }
        }

        func serviceIsRunning() async -> Bool {
            script.withLock { $0.polls < $0.serviceExitsAtPoll }
        }

        func endService() async -> VMHost.ServiceEnd {
            script.withLock {
                $0.endedServiceAtPoll.append($0.polls)
                if $0.stopsWhenServiceEnds {
                    $0.states = [.stopped]
                    $0.serviceExitsAtPoll = 0
                }
                return .killed
            }
        }
    }

    /// Long enough that a loaded Mac never reaches it.
    private static let unreachable = Duration.seconds(3600)
    let wait = VMStopWait(deadline: unreachable, pollInterval: .milliseconds(1))

    @Test func aGuestThatStopsWithinItsGraceIsNeverForced() async {
        let vm = FakeVM([.stoppable, .stoppable, .stopped])
        #expect(await wait.run(vm) { .distantFuture })
        #expect(vm.endedServiceAtPoll.isEmpty)
        #expect(vm.polls == 3)
    }

    @Test func aStuckGuestIsForcedOnceItsGraceEnds() async {
        let vm = FakeVM([.stoppable])
        #expect(await wait.run(vm) { vm.polls < 3 ? .distantFuture : .distantPast })
        #expect(vm.endedServiceAtPoll == [3])
        #expect(vm.polls == 4)
    }

    @Test func aStartingVMIsForcedOnlyOnceItCanStop() async {
        let vm = FakeVM([.notStoppable, .notStoppable, .stoppable])
        #expect(await wait.run(vm) { .distantPast })
        #expect(vm.endedServiceAtPoll == [3])
    }

    @Test func aGuestStillPoweringOffIsWaitedForWhenItsServiceHasLetGo() async {
        let vm = FakeVM([.stoppable, .stoppable, .stoppable, .stopped], stopsWhenServiceEnds: false)
        #expect(await wait.run(vm) { .distantPast })
        #expect(vm.polls == 4)
    }

    @Test func aVMThatNeverStopsEndsTheWaitAtItsDeadline() async {
        let vm = FakeVM([.stoppable], stopsWhenServiceEnds: false)
        let wait = VMStopWait(deadline: .milliseconds(50), pollInterval: .milliseconds(1))
        #expect(await !wait.run(vm) { .distantPast })
        #expect(!vm.endedServiceAtPoll.isEmpty)
    }

    @Test func aStoppedVMCountsOnlyOnceItsServiceHasExited() async {
        let vm = FakeVM([.stopped], serviceExitsAtPoll: 3)
        #expect(await wait.run(vm) { .distantFuture })
        #expect(vm.polls == 3)
        #expect(vm.endedServiceAtPoll.isEmpty)
    }

    @Test func aServiceThatOutlivesItsVMIsKilledOnceTheGraceEnds() async {
        let vm = FakeVM([.stopped], serviceExitsAtPoll: .max)
        #expect(await wait.run(vm) { vm.polls < 3 ? .distantFuture : .distantPast })
        #expect(vm.endedServiceAtPoll == [3])
    }

    @Test func aStoppedVMWhoseServiceNeverExitsHasNotStopped() async {
        let vm = FakeVM([.stopped], stopsWhenServiceEnds: false, serviceExitsAtPoll: .max)
        let wait = VMStopWait(deadline: .milliseconds(50), pollInterval: .milliseconds(1))
        #expect(await !wait.run(vm) { .distantPast })
        #expect(!vm.endedServiceAtPoll.isEmpty)
    }

    // MARK: Finding and killing the service, with `sleep` standing in for it

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: "vm-clone-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// A `sleep` with `file` open. The descriptor is close-on-exec, so a process another test
    /// spawns meanwhile never inherits it.
    private func sleepHolding(_ file: URL) throws -> Process {
        let descriptor = open(file.path, O_RDONLY | O_CREAT | O_CLOEXEC, 0o600)
        try #require(descriptor >= 0)
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["600"]
        process.standardInput = handle
        try process.run()
        return process
    }

    @Test func theServiceIsFoundByEitherOfItsClonesFiles() throws {
        let clone = try makeDirectory(), otherClone = try makeDirectory()
        let link = clone.appendingPathExtension("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: clone)
        defer { for url in [link, clone, otherClone] { try? FileManager.default.removeItem(at: url) } }
        let disk = try sleepHolding(clone.appending(path: "disk.img"))
        defer { disk.terminate() }
        let nvram = try sleepHolding(clone.appending(path: "nvram.bin"))
        defer { nvram.terminate() }
        let other = try sleepHolding(otherClone.appending(path: "disk.img"))
        defer { other.terminate() }

        let expected = Set([disk.processIdentifier, nvram.processIdentifier])
        #expect(Set(VMHost.service(cloneDirectory: clone, named: "sleep").map(\.pid)) == expected)
        #expect(Set(VMHost.service(cloneDirectory: link, named: "sleep").map(\.pid)) == expected)
        #expect(VMHost.service(cloneDirectory: otherClone, named: "sleep").map(\.pid) == [other.processIdentifier])
        #expect(VMHost.service(cloneDirectory: clone).isEmpty)
    }

    @Test func aReusedPIDIsNeverKilled() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let process = try sleepHolding(directory.appending(path: "disk.img"))
        defer { process.terminate() }
        let service = try #require(VMCloneLock.Holder.running(pid: process.processIdentifier))
        var exited = service
        exited.startSeconds -= 1

        #expect(VMHost.endService(exited) == .notFound)
        #expect(service.isRunning)
        #expect(VMHost.endService(service) == .killed)
        process.waitUntilExit()
        #expect(process.terminationReason == .uncaughtSignal)
        #expect(process.terminationStatus == SIGKILL)
        #expect(!service.isRunning)
        #expect(VMHost.endService(service) == .notFound)
    }

    // MARK: The live runtime, with no VM

    private func makeRuntime(_ directory: URL) throws -> VMRuntime {
        let runtime = VMRuntime(slot: 99, clone: "test-clone", cloneDirectory: directory, serviceExecutable: "sleep")
        let lock: VMCloneLock = try #require(VMCloneLock.acquire(path: directory.appending(path: "clone.lock").path))
        runtime.lock = lock
        return runtime
    }

    @Test func theCloneStaysLockedUntilTheRecordedServiceExits() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let process = try sleepHolding(directory.appending(path: "disk.img"))
        defer { process.terminate() }
        let runtime = try makeRuntime(directory)
        await runtime.recordService()
        #expect(runtime.service?.pid == process.processIdentifier)

        let shortWait = VMStopWait(deadline: .milliseconds(50), pollInterval: .milliseconds(1))
        #expect(await !runtime.stop(wait: shortWait) { .distantFuture })
        #expect(runtime.lock != nil)
        #expect(runtime.service?.isRunning == true)

        #expect(await runtime.stop(wait: wait) { .distantPast })
        #expect(!process.isRunning)
        #expect(runtime.lock == nil)
        #expect(runtime.service == nil)
    }

    @Test func aCloneAnotherAppIsRunningIsNeitherStartedNorKilled() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let process = try sleepHolding(directory.appending(path: "disk.img"))
        defer { process.terminate() }
        let runtime = try makeRuntime(directory)

        await #expect(throws: VMHost.Failure(message: "another app is running test-clone")) {
            _ = try await runtime.start(generation: 1, worktree: nil, serviceWait: .zero)
        }
        #expect(runtime.machine == nil)
        #expect(await runtime.stop(wait: wait) { .distantPast })
        #expect(runtime.lock == nil)
        #expect(process.isRunning)
    }

    /// With no lock, a start that gets past the check fails before it makes a VM.
    @Test func aStartWaitsForALeftoverServiceToExit() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let process = try sleepHolding(directory.appending(path: "disk.img"))
        defer { process.terminate() }
        let runtime = VMRuntime(slot: 99, clone: "test-clone", cloneDirectory: directory, serviceExecutable: "sleep")

        async let exit: Void = {
            try await Task.sleep(for: .milliseconds(300))
            process.terminate()
        }()
        await #expect(throws: VMHost.Failure(message: "test-clone isn't locked")) {
            _ = try await runtime.start(generation: 1, worktree: nil, serviceWait: Self.unreachable)
        }
        try await exit
    }

    @Test func aServiceThatCantBeToldFromAnotherAppsIsNotRecorded() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let processes = try [sleepHolding(directory.appending(path: "disk.img")), sleepHolding(directory.appending(path: "disk.img"))]
        defer { processes.forEach { $0.terminate() } }
        let runtime = try makeRuntime(directory)

        await runtime.recordService(wait: .zero)
        #expect(runtime.service == nil)
        #expect(await runtime.stop(wait: wait) { .distantPast })
        #expect(processes.map(\.isRunning) == [true, true])
    }
}
