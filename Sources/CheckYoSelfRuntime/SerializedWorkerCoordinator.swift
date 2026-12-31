import Foundation

/// Abstract handle for an active camera worker subprocess so `SerializedWorkerCoordinator`
/// can be exhaustively stress-tested headlessly without launching real camera hardware.
@MainActor
public protocol WorkerSubprocessHandle: AnyObject {
    var identifier: Int32 { get }
    var isRunning: Bool { get }
    func terminateGracefully()
    func forceKill()
}

/// Coordinates serialized worker launches so at most ONE worker subprocess is ever alive at any instant
/// across `--probe` ↔ `--stream` and `.continuous` ↔ `.smartPulse` transitions.
/// When an active worker is stopped, any pending launch is queued until all reaping workers exit.
@MainActor
public final class SerializedWorkerCoordinator {
    public private(set) var activeHandle: (any WorkerSubprocessHandle)?
    public private(set) var reapingHandles: [any WorkerSubprocessHandle] = []
    public private(set) var maxObservedConcurrentWorkers: Int = 0
    public private(set) var lastStoppedAt: Date = .distantPast

    private var pendingLaunch: (@MainActor () -> Void)?

    public init() {}

    public var totalLiveWorkers: Int {
        var count = 0
        if let active = activeHandle, active.isRunning {
            count += 1
        }
        for h in reapingHandles where h.isRunning {
            count += 1
        }
        return count
    }

    public var isActiveOrReaping: Bool {
        activeHandle != nil || !reapingHandles.isEmpty
    }

    public func isActiveOrRecentlyStopped(now: Date = Date(), graceSec: TimeInterval = WorkerBudgets.postStopCMIOGraceSec) -> Bool {
        if isActiveOrReaping { return true }
        return now.timeIntervalSince(lastStoppedAt) < graceSec
    }

    /// Requests a serialized worker spawn. If a worker is currently running or still reaping,
    /// terminates the active worker and defers `launch` until `reapingHandles` is empty.
    public func enqueueSerializedLaunch(_ launch: @escaping @MainActor () -> Void) {
        if let current = activeHandle {
            detachActive(current, terminate: true)
        }
        if reapingHandles.isEmpty {
            pendingLaunch = nil
            launch()
        } else {
            pendingLaunch = launch
        }
    }

    /// Registers a newly spawned worker handle right after launch and updates peak concurrency metrics.
    public func registerActive(_ handle: any WorkerSubprocessHandle) {
        activeHandle = handle
        let live = totalLiveWorkers
        if live > maxObservedConcurrentWorkers {
            maxObservedConcurrentWorkers = live
        }
    }

    /// Detaches the active worker (optionally sending `SIGTERM`) and moves it into `reapingHandles`
    /// if it is still running.
    public func detachActive(_ handle: any WorkerSubprocessHandle, terminate: Bool) {
        if activeHandle === handle {
            activeHandle = nil
        }
        if handle.isRunning {
            if !reapingHandles.contains(where: { $0 === handle }) {
                reapingHandles.append(handle)
            }
            if terminate {
                handle.terminateGracefully()
            }
        } else {
            lastStoppedAt = Date()
            drainPendingIfReady()
        }
    }

    /// Cancels any queued launch and terminates the active worker cleanly.
    public func cancelPendingAndStop() {
        pendingLaunch = nil
        if let current = activeHandle {
            detachActive(current, terminate: true)
        }
    }

    /// Notifies the coordinator that a subprocess exited (or was killed), draining any queued launch once clear.
    public func markTerminated(_ handle: any WorkerSubprocessHandle, at now: Date = Date()) {
        if activeHandle === handle {
            activeHandle = nil
        }
        reapingHandles.removeAll(where: { $0 === handle })
        lastStoppedAt = now
        drainPendingIfReady()
    }

    /// Escalates `SIGTERM` to `SIGKILL` for any handle that failed to exit within the shutdown budget.
    public func escalateKillIfStillRunning(_ handle: any WorkerSubprocessHandle, at now: Date = Date()) {
        if handle.isRunning {
            handle.forceKill()
        }
        markTerminated(handle, at: now)
    }

    /// Sends `SIGTERM` to EVERY active and reaping worker (including any previously detached with `terminate: false`)
    /// so app-quit teardown never waits on an un-signaled child process.
    public func signalAllForExit() -> [any WorkerSubprocessHandle] {
        pendingLaunch = nil
        var all = reapingHandles
        if let active = activeHandle {
            activeHandle = nil
            if !all.contains(where: { $0 === active }) {
                all.append(active)
            }
        }
        for handle in all where handle.isRunning {
            handle.terminateGracefully()
        }
        return all
    }

    private func drainPendingIfReady() {
        guard reapingHandles.isEmpty, activeHandle == nil, let next = pendingLaunch else { return }
        pendingLaunch = nil
        next()
    }
}

/// Ordered single-consumer FIFO event channel ensuring worker stdout chunks are delivered in exact
/// read order BEFORE any terminal EOF event is delivered.
public final class OrderedWireEventChannel: Sendable {
    public let stream: AsyncStream<ProbeWireEvent>
    private let continuation: AsyncStream<ProbeWireEvent>.Continuation

    public init() {
        var cont: AsyncStream<ProbeWireEvent>.Continuation!
        self.stream = AsyncStream<ProbeWireEvent>(bufferingPolicy: .unbounded) { c in
            cont = c
        }
        self.continuation = cont
    }

    public func yield(_ event: ProbeWireEvent) {
        continuation.yield(event)
    }

    public func yield(contentsOf events: [ProbeWireEvent]) {
        for ev in events {
            continuation.yield(ev)
        }
    }

    public func finish() {
        continuation.finish()
    }
}
