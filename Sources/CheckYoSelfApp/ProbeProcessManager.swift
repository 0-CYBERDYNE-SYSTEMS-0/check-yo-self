import Darwin
import Foundation

/// Launches and manages the ephemeral same-binary camera+Vision worker (`check-yo-self --probe` / `--stream`).
/// Keeps the menu-bar host process completely free of AVFoundation/CMIO/Vision/SceneKit memory (~12-14 MB lifetime RSS!).
@MainActor
final class ProbeProcessManager {
    private var activeProcess: Process?
    private var activeStdinPipe: Pipe?
    private var activeStdoutPipe: Pipe?
    private var reapingProcesses: [Process] = []
    private var watchdogWorkItem: DispatchWorkItem?
    private var generation: UInt64 = 0
    private var completedProbeGeneration: UInt64 = 0
    private var lastStoppedAt: Date = .distantPast
    private var mode: Mode = .idle

    private enum Mode: Equatable {
        case idle
        case probe
        case stream(intervalSec: TimeInterval)
    }

    var isActive: Bool {
        activeProcess != nil
    }

    /// True while any worker (active or still tearing down) owns the camera, plus a 450ms grace window
    /// after process termination so CoreMediaIO's delayed `DeviceIsRunningSomewhere` transition never triggers
    /// a false `.cameraInUse` pause.
    var isActiveOrRecentlyStopped: Bool {
        if activeProcess != nil || !reapingProcesses.isEmpty { return true }
        return Date().timeIntervalSince(lastStoppedAt) < 0.45
    }

    var isStreaming: Bool {
        if case .stream = mode { return activeProcess != nil }
        return false
    }

    /// Runs a single ~0.4-0.6s one-shot `--probe` subprocess, delivers the single result,
    /// and guarantees the worker exits so macOS immediately reclaims 100% of camera/Vision RAM.
    /// Uses ONE dedicated serial reader thread on stdout so readability and termination can never race.
    func runSingleProbe(
        timeoutSec: TimeInterval = 2.4,
        completion: @escaping @MainActor (ProbeWireEvent?) -> Void
    ) {
        stop()
        generation &+= 1
        let gen = generation
        mode = .probe

        guard let execURL = Bundle.main.executableURL else {
            mode = .idle
            completion(nil)
            return
        }

        let proc = Process()
        proc.executableURL = execURL
        proc.arguments = ["--probe"]
        proc.qualityOfService = .utility

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = FileHandle.nullDevice

        // Mark active BEFORE `proc.run()` so CoreMediaIO listener never flags our own probe as another app.
        activeProcess = proc
        activeStdinPipe = stdinPipe
        activeStdoutPipe = stdoutPipe

        let deliverOnce: @MainActor (ProbeWireEvent?, Bool) -> Void = { [weak self] event, forceTerminate in
            guard let self, self.generation == gen, self.completedProbeGeneration != gen else { return }
            self.completedProbeGeneration = gen
            self.detachActiveProcess(proc, terminate: forceTerminate)
            self.mode = .idle
            completion(event)
        }

        proc.terminationHandler = { [weak self] terminatedProc in
            Task { @MainActor [weak self] in
                self?.markProcessTerminated(terminatedProc)
            }
        }

        do {
            try proc.run()
        } catch {
            detachActiveProcess(proc, terminate: false)
            mode = .idle
            completion(nil)
            return
        }

        // Single serialized reader owns stdout until either the first newline-delimited JSON event arrives
        // or EOF is reached after worker exit — zero race between readabilityHandler and terminationHandler!
        let readerHandle = stdoutPipe.fileHandleForReading
        DispatchQueue.global(qos: .utility).async {
            defer { try? readerHandle.close() }
            let accumulator = LineAccumulator()
            let fd = readerHandle.fileDescriptor
            var buf = [UInt8](repeating: 0, count: 4096)
            var foundEvent: ProbeWireEvent?

            while true {
                let n = Darwin.read(fd, &buf, buf.count)
                if n > 0 {
                    let events = accumulator.append(Data(buf[0..<n]))
                    if let first = events.first {
                        foundEvent = first
                        break
                    }
                } else if n == 0 {
                    foundEvent = accumulator.takeFirstOrFlush()
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    foundEvent = accumulator.takeFirstOrFlush()
                    break
                }
            }

            let finalEvent = foundEvent
            Task { @MainActor in
                deliverOnce(finalEvent, false)
            }
        }

        // Hard watchdog so a wedged camera daemon can never leave a worker hanging.
        let watchdog = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen, self.completedProbeGeneration != gen else { return }
                deliverOnce(nil, true)
            }
        }
        watchdogWorkItem = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSec, execute: watchdog)
    }

    /// Launches `--stream` ONLY for short active bursts (2s calibration, 2s confirmation/alerting,
    /// 15s live test, or user-chosen Continuous mode). Terminated immediately when no longer needed.
    func startStreaming(
        intervalSec: TimeInterval,
        onEvent: @escaping @MainActor (ProbeWireEvent) -> Void
    ) {
        // Keep dedup active while `activeProcess != nil` (even if child just exited) until the serial reader
        // finishes draining EOF and delivers any terminal error events (`camera_in_use`, `camera_unavailable`).
        if case .stream(let currentInterval) = mode,
           activeProcess != nil,
           abs(currentInterval - intervalSec) < 0.08 {
            return
        }

        stop()
        generation &+= 1
        let gen = generation
        mode = .stream(intervalSec: intervalSec)

        guard let execURL = Bundle.main.executableURL else {
            mode = .idle
            return
        }

        let proc = Process()
        proc.executableURL = execURL
        proc.arguments = ["--stream", "--interval", String(format: "%.2f", intervalSec)]
        proc.qualityOfService = .utility

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = FileHandle.nullDevice

        activeProcess = proc
        activeStdinPipe = stdinPipe
        activeStdoutPipe = stdoutPipe

        proc.terminationHandler = { [weak self] terminatedProc in
            Task { @MainActor [weak self] in
                self?.markProcessTerminated(terminatedProc)
            }
        }

        do {
            try proc.run()
        } catch {
            detachActiveProcess(proc, terminate: false)
            mode = .idle
            return
        }

        // Single serialized reader owns stream stdout until EOF so final error events
        // (`camera_in_use`, `camera_unavailable`) emitted right before exit are NEVER dropped!
        let readerHandle = stdoutPipe.fileHandleForReading
        DispatchQueue.global(qos: .utility).async { [weak self] in
            defer { try? readerHandle.close() }
            let accumulator = LineAccumulator()
            let fd = readerHandle.fileDescriptor
            var buf = [UInt8](repeating: 0, count: 4096)

            while true {
                let n = Darwin.read(fd, &buf, buf.count)
                if n > 0 {
                    let events = accumulator.append(Data(buf[0..<n]))
                    if !events.isEmpty {
                        Task { @MainActor [weak self] in
                            guard let self, self.generation == gen else { return }
                            for ev in events {
                                onEvent(ev)
                            }
                        }
                    }
                } else if n == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    break
                }
            }

            let tailEvents = accumulator.flushRemainingAll()
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.generation == gen {
                    for ev in tailEvents {
                        onEvent(ev)
                    }
                }
                if self.activeProcess === proc {
                    self.detachActiveProcess(proc, terminate: false)
                    self.mode = .idle
                }
            }
        }
    }

    /// Cleanly signals the active worker to restore Center Stage and exit immediately,
    /// with a 500ms SIGKILL escalation if the camera daemon wedges teardown.
    func stop() {
        generation &+= 1
        watchdogWorkItem?.cancel()
        watchdogWorkItem = nil

        if let proc = activeProcess {
            detachActiveProcess(proc, terminate: true)
        }
        mode = .idle
    }

    /// Synchronous teardown on app quit so the child worker exits and releases Center Stage immediately.
    func stopImmediatelyOnExit() {
        generation &+= 1
        watchdogWorkItem?.cancel()
        watchdogWorkItem = nil

        var allToStop = reapingProcesses
        if let proc = activeProcess {
            detachActiveProcess(proc, terminate: true)
            if !allToStop.contains(where: { $0 === proc }) {
                allToStop.append(proc)
            }
        }

        let deadline = Date().addingTimeInterval(0.35)
        for proc in allToStop {
            while proc.isRunning && Date() < deadline {
                usleep(10_000)
            }
            if proc.isRunning {
                Darwin.kill(proc.processIdentifier, SIGKILL)
            }
        }
        reapingProcesses.removeAll()
        mode = .idle
    }

    // MARK: - Lifecycle & Reaping

    private func detachActiveProcess(_ proc: Process, terminate: Bool) {
        watchdogWorkItem?.cancel()
        watchdogWorkItem = nil

        if activeProcess === proc {
            // Note: stdout read FD is owned & closed exclusively by the dedicated serial reader loop
            // (eliminates any bad-FD or readability-vs-termination race).
            try? activeStdinPipe?.fileHandleForWriting.close()
            activeProcess = nil
            activeStdinPipe = nil
            activeStdoutPipe = nil
        }

        if proc.isRunning {
            if !reapingProcesses.contains(where: { $0 === proc }) {
                reapingProcesses.append(proc)
            }
            if terminate {
                proc.terminate()
                let pid = proc.processIdentifier
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
                    guard let self else { return }
                    if proc.isRunning {
                        Darwin.kill(pid, SIGKILL)
                    }
                    self.reapingProcesses.removeAll(where: { $0 === proc && !$0.isRunning })
                }
            }
        } else {
            lastStoppedAt = Date()
        }
    }

    private func markProcessTerminated(_ proc: Process) {
        reapingProcesses.removeAll(where: { $0 === proc })
        lastStoppedAt = Date()
    }
}

/// Thread-safe incremental newline-delimited JSON decoder for worker stdout chunks.
private final class LineAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var firstEvent: ProbeWireEvent?
    private let decoder = JSONDecoder()

    func append(_ data: Data) -> [ProbeWireEvent] {
        lock.lock()
        defer { lock.unlock() }
        buffer.append(data)
        let parsed = drainLinesLocked(includeIncompleteTail: false)
        if firstEvent == nil, let first = parsed.first {
            firstEvent = first
        }
        return parsed
    }

    func takeFirstOrFlush() -> ProbeWireEvent? {
        lock.lock()
        defer { lock.unlock() }
        if let firstEvent {
            return firstEvent
        }
        let tail = drainLinesLocked(includeIncompleteTail: true)
        if let first = tail.first {
            firstEvent = first
            return first
        }
        return nil
    }

    func flushRemainingAll() -> [ProbeWireEvent] {
        lock.lock()
        defer { lock.unlock() }
        return drainLinesLocked(includeIncompleteTail: true)
    }

    private func drainLinesLocked(includeIncompleteTail: Bool) -> [ProbeWireEvent] {
        var events: [ProbeWireEvent] = []
        let newline = UInt8(ascii: "\n")

        while let idx = buffer.firstIndex(of: newline) {
            let lineData = buffer.subdata(in: buffer.startIndex..<idx)
            buffer.removeSubrange(buffer.startIndex...idx)
            if !lineData.isEmpty, let ev = try? decoder.decode(ProbeWireEvent.self, from: lineData) {
                events.append(ev)
            }
        }

        if includeIncompleteTail && !buffer.isEmpty {
            let tail = buffer
            buffer.removeAll()
            if let ev = try? decoder.decode(ProbeWireEvent.self, from: tail) {
                events.append(ev)
            }
        }
        return events
    }
}
