#if DEBUG
import AppKit
import QuartzCore

/// Times each step of a `resize`, three ways.
///
/// `forced` is the synchronous work one drag step costs: the size change,
/// then the layout, display and commit AppKit would run before the next
/// drag event. `cpu` is the main thread's CPU time over the same span, which
/// other processes competing for the cores inflate far less. `busy` is the main thread's time not waiting in the run loop
/// from one step's start to the next, so it also counts work a step defers
/// to a later pass, and any unrelated main-thread work in that window.
@MainActor
final class ResizeStepTimer {
    private var forcedMs: [Double] = []
    private var busyMs: [Double] = []
    private var cpuMs: [Double] = []
    private var waitedSeconds: Double = 0
    private var waitStart: Double?
    private var stepStart: Double?
    private var stepWaitedAtStart: Double = 0
    private var observer: CFRunLoopObserver?

    init() {
        let observer = CFRunLoopObserverCreateWithHandler(
            nil, CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.afterWaiting.rawValue, true, 0
        ) { [weak self] _, activity in
            MainActor.assumeIsolated { self?.record(activity) }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
    }

    func step(_ window: NSWindow, _ resize: () -> Void) {
        closeStep()
        let start = CACurrentMediaTime()
        let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        stepStart = start
        stepWaitedAtStart = waitedSeconds
        resize()
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
        forcedMs.append((CACurrentMediaTime() - start) * 1000)
        cpuMs.append(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStart) / 1_000_000)
    }

    func finish() -> ResizeTiming {
        closeStep()
        if let observer { CFRunLoopObserverInvalidate(observer) }
        observer = nil
        return ResizeTiming(forcedMs: forcedMs, busyMs: busyMs, cpuMs: cpuMs)
    }

    private func closeStep() {
        guard let stepStart else { return }
        let elapsed = CACurrentMediaTime() - stepStart
        busyMs.append(max(0, elapsed - (waitedSeconds - stepWaitedAtStart)) * 1000)
        self.stepStart = nil
    }

    private func record(_ activity: CFRunLoopActivity) {
        let now = CACurrentMediaTime()
        if activity == .beforeWaiting {
            waitStart = now
        } else if let waitStart {
            waitedSeconds += now - waitStart
            self.waitStart = nil
        }
    }
}
#endif
