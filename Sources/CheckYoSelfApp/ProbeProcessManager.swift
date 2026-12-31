import Darwin
import Foundation
import CheckYoSelfCore
import CheckYoSelfRuntime

@MainActor
private final class ProcessHandleAdapter: WorkerSubprocessHandle {
    let process: Process

    init(_ process: Process) {
        self.process = process
    }

    var identifier: Int32 {
        process.processIdentifier
    }

    var isRunning: Bool {
        process.isRunning
    }

    func terminateGracefully() {
        if process.isRunning {
            process.terminate()
        }
    }

    func forceKill() {
        if process.isRunning {
            Darwin.kill(process.processIdentifier, SIGKILL)
        }
    }
}

/// Launches and manages the ephemeral same-binary camera+Vision worker (`check-yo-self --probe` / `--stream`).
/// Enforces:
/// - Strict serialized launches (at most 1 worker PID alive at any instant)
/// - Scrubbed environment allowlist (`WorkerCLIValidator.scrubbedEnvironment()`)
/// - Parent-auth 256-bit CSPRNG handshake over private stdin FIFO pipe
/// - Bounded 64 KiB NDJSON `LineAccumulator` and single-consumer FIFO `OrderedWireEventChannel`
/// - Bounded 4 KiB `stderr` ring buffer logged via `os.Logger` on abnormal exit
/// - Harmonized `1.5s` `SIGKILL` & exit deadlines (> worker `1.0s` hard `_exit`)
@MainActor
final class ProbeProcessManager {
    private let coordinator = SerializedWorkerCoordinator()
    private let stderrRing = StderrRingBuffer(capacity: 4096)

    private var activeAdapter: ProcessHandleAdapter?
    private var activeStdinPipe: Pipe?
    private var activeStdoutPipe: Pipe?
    private var activeStderrPipe: Pipe?
    private var activeConsumerTask: Task<Void, Never>?
    private var watchdogWorkItem: DispatchWorkItem?
    private var generation: UInt64 = 0
    private var completedProbeGeneration: UInt64 = 0
    private var mode: Mode = .idle

    private enum Mode: Equatable {
        case idle
        case probe
        case stream(intervalSec: TimeInterval)
    }

    var isActive: Bool {
        coordinator.activeHandle != nil
    }

    /// True while any worker (active or still tearing down) owns the camera, plus a 450ms grace window
    /// after process termination so CoreMediaIO's delayed `DeviceIsRunningSomewhere` transition never triggers
    /// a false `.cameraInUse` pause.
    var isActiveOrRecentlyStopped: Bool {
        coordinator.isActiveOrRecentlyStopped()
    }

    var isStreaming: Bool {
        if case .stream = mode { return coordinator.activeHandle != nil }
        return false
    }

    var lastStderrTail: String {
        stderrRing.redactedString()
    }

    /// Spawns `--restore-center-stage` out-of-process on startup when a crash breadcrumb exists
    /// so the menu-bar host process stays free of AVFoundation/CMIO initialization.
    func runCenterStageRecoveryIfNeeded() {
        guard let crumb = CenterStageBreadcrumbStore.default.read(), crumb.overrideActive else {
            return
        }
        guard let execURL = Bundle.main.executableURL else { return }

        AppLogger.lifecycle.warning("Found persisted Center Stage override breadcrumb; launching recovery worker.")
        let proc = Process()
        proc.executableURL = execURL
        proc.arguments = ["--restore-center-stage"]
        proc.environment = WorkerCLIValidator.scrubbedEnvironment()
        proc.qualityOfService = .utility
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            DispatchQueue.global(qos: .utility).async {
                proc.waitUntilExit()
                AppLogger.lifecycle.info("Center Stage recovery worker exited with status \(proc.terminationStatus, privacy: .public).")
            }
        } catch {
            AppLogger.lifecycle.error("Failed to launch Center Stage recovery worker: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Runs a single one-shot `--probe` subprocess, delivers the single typed result (never conflating
    /// crash/timeout with `.noFace`), and guarantees strictly serialized execution with zero overlap.
    func runSingleProbe(
        timeoutSec: TimeInterval = WorkerBudgets.probeHostWatchdogSec,
        completion: @escaping @MainActor (ProbeWireEvent) -> Void
    ) {
        generation &+= 1
        let gen = generation
        watchdogWorkItem?.cancel()
        watchdogWorkItem = nil
        activeConsumerTask?.cancel()
        activeConsumerTask = nil
        mode = .probe

        coordinator.enqueueSerializedLaunch { [weak self] in
            guard let self, self.generation == gen else { return }
            self.spawnSingleProbeNow(generation: gen, timeoutSec: timeoutSec, completion: completion)
        }
    }

    /// Launches `--stream` for active tracking (calibration, confirmation, alerting, Live Meter, or Continuous).
    /// Serialized behind any reaping worker so at most 1 worker PID exists at any instant.
    func startStreaming(
        intervalSec: TimeInterval,
        onEvent: @escaping @MainActor (ProbeWireEvent) -> Void
    ) {
        let clamped = min(WorkerBudgets.maxStreamIntervalSec, max(WorkerBudgets.minStreamIntervalSec, intervalSec))
        if case .stream(let currentInterval) = mode,
           coordinator.activeHandle != nil,
           abs(currentInterval - clamped) < 0.08 {
            return
        }

        generation &+= 1
        let gen = generation
        watchdogWorkItem?.cancel()
        watchdogWorkItem = nil
        activeConsumerTask?.cancel()
        activeConsumerTask = nil
        mode = .stream(intervalSec: clamped)

        coordinator.enqueueSerializedLaunch { [weak self] in
            guard let self, self.generation == gen else { return }
            self.spawnStreamNow(generation: gen, intervalSec: clamped, onEvent: onEvent)
        }
    }

    /// Cleanly signals the active worker to restore Center Stage and exit, cancelling any pending spawn,
    /// with a `1.5s` `SIGKILL` escalation (> worker `1.0s` hard `_exit`).
    func stop() {
        generation &+= 1
        watchdogWorkItem?.cancel()
        watchdogWorkItem = nil
        activeConsumerTask?.cancel()
        activeConsumerTask = nil

        if let adapter = activeAdapter {
            detachAdapter(adapter, terminate: true)
        }
        coordinator.cancelPendingAndStop()
        mode = .idle
    }

    /// Synchronous teardown on app quit / `SIGTERM` so ALL active and reaping workers exit and
    /// restore Center Stage within `WorkerBudgets.hostExitDeadlineSec` (`1.5s`).
    func stopImmediatelyOnExit() {
        generation &+= 1
        watchdogWorkItem?.cancel()
        watchdogWorkItem = nil
        activeConsumerTask?.cancel()
        activeConsumerTask = nil

        try? activeStdinPipe?.fileHandleForWriting.close()
        activeAdapter = nil
        activeStdinPipe = nil
        activeStdoutPipe = nil
        activeStderrPipe = nil

        let allHandles = coordinator.signalAllForExit()
        let deadline = Date().addingTimeInterval(WorkerBudgets.hostExitDeadlineSec)
        for handle in allHandles {
            while handle.isRunning && Date() < deadline {
                usleep(10_000)
            }
            if handle.isRunning {
                handle.forceKill()
            }
            coordinator.markTerminated(handle)
        }
        mode = .idle
    }

    // MARK: - Spawn Implementations

    private func spawnSingleProbeNow(
        generation gen: UInt64,
        timeoutSec: TimeInterval,
        completion: @escaping @MainActor (ProbeWireEvent) -> Void
    ) {
        guard let execURL = Bundle.main.executableURL else {
            mode = .idle
            completion(.error(.cameraStartFailed))
            return
        }

        let proc = Process()
        proc.executableURL = execURL
        proc.arguments = ["--probe", "--parent-auth"]
        proc.environment = WorkerCLIValidator.scrubbedEnvironment()
        proc.qualityOfService = .utility

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        let adapter = ProcessHandleAdapter(proc)
        activeAdapter = adapter
        activeStdinPipe = stdinPipe
        activeStdoutPipe = stdoutPipe
        activeStderrPipe = stderrPipe
        coordinator.registerActive(adapter)

        let deliverOnce: @MainActor (ProbeWireEvent, Bool) -> Void = { [weak self] event, forceTerminate in
            guard let self, self.generation == gen, self.completedProbeGeneration != gen else { return }
            self.completedProbeGeneration = gen
            self.detachAdapter(adapter, terminate: forceTerminate)
            self.mode = .idle
            completion(event)
        }

        proc.terminationHandler = { [weak self] terminatedProc in
            let status = terminatedProc.terminationStatus
            let reason = terminatedProc.terminationReason
            Task { @MainActor [weak self] in
                self?.handleProcessTerminated(adapter, status: status, reason: reason)
            }
        }

        do {
            try proc.run()
            writeParentAuthHandshake(to: stdinPipe)
        } catch {
            AppLogger.worker.error("Failed to launch --probe worker: \(error.localizedDescription, privacy: .public)")
            detachAdapter(adapter, terminate: false)
            mode = .idle
            completion(.error(.cameraStartFailed))
            return
        }

        drainStderrAsync(pipe: stderrPipe)

        let readerHandle = stdoutPipe.fileHandleForReading
        let channel = OrderedWireEventChannel()

        DispatchQueue.global(qos: .utility).async {
            defer {
                try? readerHandle.close()
                channel.finish()
            }
            let accumulator = LineAccumulator(maxLineBytes: WorkerBudgets.maxIpcLineBytes)
            let fd = readerHandle.fileDescriptor
            var buf = [UInt8](repeating: 0, count: 4096)

            while true {
                let n = Darwin.read(fd, &buf, buf.count)
                if n > 0 {
                    let events = accumulator.append(Data(buf[0..<n]))
                    if !events.isEmpty {
                        channel.yield(contentsOf: events)
                        break
                    }
                } else if n == 0 {
                    if let tail = accumulator.takeFirstOrFlush() {
                        channel.yield(tail)
                    }
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    if let tail = accumulator.takeFirstOrFlush() {
                        channel.yield(tail)
                    }
                    break
                }
            }
        }

        activeConsumerTask = Task { @MainActor [weak self] in
            var firstEvent: ProbeWireEvent?
            for await ev in channel.stream {
                if firstEvent == nil {
                    firstEvent = ev
                }
            }
            guard let self, self.generation == gen else { return }
            if let ev = firstEvent {
                let forceStop = (ev.kind == .error && ev.message == WorkerErrorCode.ipcOverflow.rawValue)
                deliverOnce(ev, forceStop)
            } else {
                // EOF without any event means worker crashed or exited abnormally — NEVER conflate with `.noFace`!
                deliverOnce(.error(.workerCrashed), false)
            }
        }

        let watchdog = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen, self.completedProbeGeneration != gen else { return }
                AppLogger.worker.warning("Probe worker timed out after \(timeoutSec, privacy: .public)s; terminating.")
                deliverOnce(.error(.workerTimeout), true)
            }
        }
        watchdogWorkItem = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSec, execute: watchdog)
    }

    private func spawnStreamNow(
        generation gen: UInt64,
        intervalSec: TimeInterval,
        onEvent: @escaping @MainActor (ProbeWireEvent) -> Void
    ) {
        guard let execURL = Bundle.main.executableURL else {
            mode = .idle
            onEvent(.error(.cameraStartFailed))
            return
        }

        let proc = Process()
        proc.executableURL = execURL
        proc.arguments = ["--stream", "--interval", String(format: "%.2f", intervalSec), "--parent-auth"]
        proc.environment = WorkerCLIValidator.scrubbedEnvironment()
        proc.qualityOfService = .utility

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        let adapter = ProcessHandleAdapter(proc)
        activeAdapter = adapter
        activeStdinPipe = stdinPipe
        activeStdoutPipe = stdoutPipe
        activeStderrPipe = stderrPipe
        coordinator.registerActive(adapter)

        proc.terminationHandler = { [weak self] terminatedProc in
            let status = terminatedProc.terminationStatus
            let reason = terminatedProc.terminationReason
            Task { @MainActor [weak self] in
                self?.handleProcessTerminated(adapter, status: status, reason: reason)
            }
        }

        do {
            try proc.run()
            writeParentAuthHandshake(to: stdinPipe)
        } catch {
            AppLogger.worker.error("Failed to launch --stream worker: \(error.localizedDescription, privacy: .public)")
            detachAdapter(adapter, terminate: false)
            mode = .idle
            onEvent(.error(.cameraStartFailed))
            return
        }

        drainStderrAsync(pipe: stderrPipe)

        let readerHandle = stdoutPipe.fileHandleForReading
        let channel = OrderedWireEventChannel()

        DispatchQueue.global(qos: .utility).async {
            defer {
                try? readerHandle.close()
                channel.finish()
            }
            let accumulator = LineAccumulator(maxLineBytes: WorkerBudgets.maxIpcLineBytes)
            let fd = readerHandle.fileDescriptor
            var buf = [UInt8](repeating: 0, count: 4096)

            while true {
                let n = Darwin.read(fd, &buf, buf.count)
                if n > 0 {
                    let events = accumulator.append(Data(buf[0..<n]))
                    if !events.isEmpty {
                        channel.yield(contentsOf: events)
                    }
                    if accumulator.didOverflow {
                        break
                    }
                } else if n == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    break
                }
            }

            let tail = accumulator.flushRemainingAll()
            if !tail.isEmpty {
                channel.yield(contentsOf: tail)
            }
        }

        // Single-consumer FIFO AsyncStream guarantees every emitted line is delivered in order BEFORE EOF!
        activeConsumerTask = Task { @MainActor [weak self] in
            var sawTerminalError = false
            for await ev in channel.stream {
                guard let self, self.generation == gen else { return }
                if ev.kind == .error {
                    sawTerminalError = true
                    if ev.message == WorkerErrorCode.ipcOverflow.rawValue {
                        self.detachAdapter(adapter, terminate: true)
                    }
                }
                onEvent(ev)
            }

            guard let self, self.generation == gen else { return }
            let wasStillActive = (self.activeAdapter === adapter)
            if wasStillActive {
                self.detachAdapter(adapter, terminate: false)
                self.mode = .idle
            }
            if !sawTerminalError && wasStillActive {
                // Stream worker exited unexpectedly without sending an explicit error event.
                onEvent(.error(.workerCrashed))
            }
        }
    }

    // MARK: - Helpers

    private func writeParentAuthHandshake(to stdinPipe: Pipe) {
        let token = WorkerParentAuth.generateToken()
        let line = WorkerParentAuth.formatHandshakeLine(token: token)
        if let data = line.data(using: .utf8) {
            // Keep write FD open after writing handshake so parent exit closes stdin FIFO (EOF signal).
            try? stdinPipe.fileHandleForWriting.write(contentsOf: data)
        }
    }

    private func drainStderrAsync(pipe: Pipe) {
        let readHandle = pipe.fileHandleForReading
        let ring = stderrRing
        DispatchQueue.global(qos: .utility).async {
            defer { try? readHandle.close() }
            let fd = readHandle.fileDescriptor
            var buf = [UInt8](repeating: 0, count: 1024)
            while true {
                let n = Darwin.read(fd, &buf, buf.count)
                if n > 0 {
                    ring.append(Data(buf[0..<n]))
                } else if n == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
    }

    private func detachAdapter(_ adapter: ProcessHandleAdapter, terminate: Bool) {
        watchdogWorkItem?.cancel()
        watchdogWorkItem = nil

        if activeAdapter === adapter {
            try? activeStdinPipe?.fileHandleForWriting.close()
            activeAdapter = nil
            activeStdinPipe = nil
            activeStdoutPipe = nil
            activeStderrPipe = nil
        }

        coordinator.detachActive(adapter, terminate: terminate)

        if adapter.isRunning && terminate {
            DispatchQueue.main.asyncAfter(deadline: .now() + WorkerBudgets.hostSigkillSec) { [weak self] in
                guard let self else { return }
                if adapter.isRunning {
                    AppLogger.worker.warning("Escalating SIGKILL for wedged worker PID \(adapter.identifier, privacy: .public).")
                    self.coordinator.escalateKillIfStillRunning(adapter)
                }
            }
        }
    }

    private func handleProcessTerminated(_ adapter: ProcessHandleAdapter, status: Int32, reason: Process.TerminationReason) {
        if reason == .uncaughtSignal || status != 0 {
            let tail = stderrRing.redactedString()
            if !tail.isEmpty {
                AppLogger.worker.error("Worker PID \(adapter.identifier, privacy: .public) exited (status=\(status, privacy: .public)): \(tail, privacy: .public)")
            } else {
                AppLogger.worker.warning("Worker PID \(adapter.identifier, privacy: .public) exited abnormally (status=\(status, privacy: .public)).")
            }
        }
        if activeAdapter === adapter {
            try? activeStdinPipe?.fileHandleForWriting.close()
            activeAdapter = nil
            activeStdinPipe = nil
            activeStdoutPipe = nil
            activeStderrPipe = nil
        }
        coordinator.markTerminated(adapter)
    }
}
