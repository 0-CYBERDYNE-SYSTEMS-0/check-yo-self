import Darwin
import Foundation
import CheckYoSelfCore
import CheckYoSelfRuntime

/// Atomic once-only exit coordinator so completion, SIGTERM, SIGINT, SIGPIPE, and stdin EOF
/// never race each other into `stopImmediatelyOnExit()` / `fflush` / `exit`.
private final class WorkerExitCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private var didStartExit = false
    private let capture: CaptureController

    init(capture: CaptureController) {
        self.capture = capture
    }

    /// Exits cleanly once. Pass `stopCapture: false` when called from inside `CaptureController`'s
    /// completion callback (which runs on `com.checkyoself.capture` AFTER `stopSessionLocked()` already ran).
    func exitOnce(code: Int32 = 0, stopCapture: Bool) {
        lock.lock()
        if didStartExit {
            lock.unlock()
            return
        }
        didStartExit = true
        lock.unlock()

        if stopCapture {
            // Harmonized hard fallback (1.0s < host 1.5s SIGKILL) in case CoreMediaIO wedges stopRunning().
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + WorkerBudgets.workerHardExitSec) {
                Darwin._exit(code)
            }
            capture.stopImmediatelyOnExit()
        }
        _ = fflush(stdout)
        Darwin.exit(code)
    }
}

/// Headless, ephemeral camera + Vision worker invoked via `check-yo-self --probe` (one-shot),
/// `check-yo-self --stream --interval <sec>`, or `check-yo-self --restore-center-stage`.
/// Never initializes AppKit/WindowServer; on exit the macOS kernel immediately reclaims
/// AVFoundation/CMIO/IOSurface/Vision memory.
enum ProbeWorker {
    static func runRestoreCenterStage() -> Never {
        signal(SIGPIPE, SIG_IGN)
        CaptureController.restoreCenterStageFromBreadcrumbIfNeeded()
        Darwin.exit(0)
    }

    static func runSingleProbe(
        timeoutSec: TimeInterval = WorkerBudgets.probeWorkerTimeoutSec,
        requireParentAuth: Bool = true
    ) -> Never {
        signal(SIGPIPE, SIG_IGN)
        setvbuf(stdout, nil, _IOLBF, 0)

        if requireParentAuth {
            enforceParentAuthOrExit()
        }

        let capture = CaptureController()
        let vision = VisionPostureEngine()
        let exitCoord = WorkerExitCoordinator(capture: capture)

        let sources = installExitWatchers {
            exitCoord.exitOnce(code: 0, stopCapture: true)
        }

        capture.onExternalCameraConflict = {
            capture.stopImmediatelyOnExit()
            _ = emit(.error(.cameraInUse))
            exitCoord.exitOnce(code: 0, stopCapture: false)
        }

        // Buffer sample via `.finishBurst(sample)` — `CaptureController` calls `stopSessionLocked()`
        // FIRST and delivers `.sample(sample)` in completion, guaranteeing emit-after-stop!
        capture.onPixelBuffer = { pixelBuffer, _ in
            guard let sample = vision.analyze(pixelBuffer: pixelBuffer, lidAngleDeg: nil) else {
                return .retry
            }
            return .finishBurst(sample)
        }

        capture.runSingleBurst(timeoutSec: timeoutSec) { outcome in
            switch outcome {
            case .sample(let sample):
                _ = emit(.sample(sample))
                exitCoord.exitOnce(code: 0, stopCapture: false)
            case .noFace:
                _ = emit(.noFace)
                exitCoord.exitOnce(code: 0, stopCapture: false)
            case .error(let code):
                _ = emit(.error(code))
                exitCoord.exitOnce(code: code == .cameraInUse ? 0 : 1, stopCapture: false)
            }
        }

        withExtendedLifetime(sources) {
            dispatchMain()
        }
    }

    static func runStream(
        intervalSec: TimeInterval,
        requireParentAuth: Bool = true
    ) -> Never {
        signal(SIGPIPE, SIG_IGN)
        setvbuf(stdout, nil, _IOLBF, 0)

        if requireParentAuth {
            enforceParentAuthOrExit()
        }

        let capture = CaptureController()
        let vision = VisionPostureEngine()
        let exitCoord = WorkerExitCoordinator(capture: capture)

        let sources = installExitWatchers {
            exitCoord.exitOnce(code: 0, stopCapture: true)
        }

        capture.onExternalCameraConflict = {
            capture.stopImmediatelyOnExit()
            _ = emit(.error(.cameraInUse))
            exitCoord.exitOnce(code: 0, stopCapture: false)
        }

        capture.onPixelBuffer = { pixelBuffer, _ in
            let event: ProbeWireEvent
            if let sample = vision.analyze(pixelBuffer: pixelBuffer, lidAngleDeg: nil) {
                event = .sample(sample)
            } else {
                event = .noFace
            }
            if !emit(event) {
                exitCoord.exitOnce(code: 0, stopCapture: true)
            }
            return .retry
        }

        let clamped = min(WorkerBudgets.maxStreamIntervalSec, max(WorkerBudgets.minStreamIntervalSec, intervalSec))
        capture.startContinuous(minIntervalSec: clamped) { code in
            _ = emit(.error(code))
            // Callback runs on `com.checkyoself.capture` when camera did not start, so skip `queue.sync`.
            exitCoord.exitOnce(code: code == .cameraInUse ? 0 : 1, stopCapture: false)
        }

        withExtendedLifetime(sources) {
            dispatchMain()
        }
    }

    private static func enforceParentAuthOrExit() {
        switch WorkerParentAuth.verify() {
        case .success:
            return
        case .failure(let reason):
            let msg = "Unauthorized worker invocation (\(reason.rawValue))\n"
            fputs(msg, stderr)
            _ = fflush(stderr)
            Darwin.exit(77)
        }
    }

    @discardableResult
    private static func emit(_ event: ProbeWireEvent) -> Bool {
        guard let data = try? JSONEncoder().encode(event),
              var line = String(data: data, encoding: .utf8) else {
            return false
        }
        line.append("\n")
        if fputs(line, stdout) == EOF || fflush(stdout) == EOF {
            return false
        }
        return true
    }

    /// Watches SIGTERM, SIGINT, and stdin EOF (when parent closes pipe or terminates)
    /// so the worker NEVER becomes an orphan and ALWAYS restores Center Stage before exiting.
    private static func installExitWatchers(onExit: @escaping @Sendable () -> Void) -> [any DispatchSourceProtocol] {
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        signal(SIGPIPE, SIG_IGN)

        let q = DispatchQueue(label: "com.checkyoself.worker.signals", qos: .utility)
        var retainers: [any DispatchSourceProtocol] = []

        for sig in [SIGTERM, SIGINT] {
            let src = DispatchSource.makeSignalSource(signal: sig, queue: q)
            src.setEventHandler(handler: onExit)
            src.resume()
            retainers.append(src)
        }

        // Watch stdin for EOF (parent closed stdin pipe or crashed); ignore transient EINTR/EAGAIN.
        let stdinSrc = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: q)
        stdinSrc.setEventHandler {
            var buf = [UInt8](repeating: 0, count: 64)
            let n = Darwin.read(STDIN_FILENO, &buf, buf.count)
            if n < 0 && (errno == EINTR || errno == EAGAIN) {
                return
            }
            if n <= 0 {
                stdinSrc.cancel()
                onExit()
            }
        }
        stdinSrc.resume()
        retainers.append(stdinSrc)

        return retainers
    }
}
