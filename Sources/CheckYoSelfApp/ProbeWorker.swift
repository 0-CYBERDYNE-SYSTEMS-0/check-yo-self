import Darwin
import Foundation
import CheckYoSelfCore

/// Atomic once-only exit coordinator so completion, SIGTERM, SIGINT, and stdin EOF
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
            // Hard 400ms fallback in case CoreMediaIO/cameracaptured wedges stopRunning() during shutdown.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.40) {
                Darwin._exit(code)
            }
            capture.stopImmediatelyOnExit()
        }
        fflush(stdout)
        Darwin.exit(code)
    }
}

/// Headless, ephemeral camera + Vision worker invoked via `check-yo-self --probe` (one-shot)
/// or `check-yo-self --stream --interval <sec>`.
/// Never initializes AppKit/WindowServer; on exit the macOS kernel immediately reclaims
/// 100% of AVFoundation/CMIO/IOSurface/SceneKit/Vision RAM (~200 MB) and drops `cameracaptured` to 0% CPU.
enum ProbeWorker {
    static func runSingleProbe(timeoutSec: TimeInterval = 1.4) -> Never {
        setvbuf(stdout, nil, _IOLBF, 0)
        let capture = CaptureController()
        let vision = VisionPostureEngine()
        let exitCoord = WorkerExitCoordinator(capture: capture)

        let sources = installExitWatchers {
            exitCoord.exitOnce(code: 0, stopCapture: true)
        }

        capture.onExternalCameraConflict = {
            emit(.error("camera_in_use"))
            exitCoord.exitOnce(code: 0, stopCapture: true)
        }

        capture.onPixelBuffer = { pixelBuffer, _ in
            guard let sample = vision.analyze(pixelBuffer: pixelBuffer, lidAngleDeg: nil) else {
                return .retry
            }
            emit(.sample(sample))
            return .finishBurst
        }

        // Note: `runSingleBurst` completion executes on `com.checkyoself.capture` AFTER `stopSessionLocked()`
        // has already stopped the session and restored Center Stage, so pass `stopCapture: false`.
        capture.runSingleBurst(timeoutSec: timeoutSec) { foundFace in
            if !foundFace {
                emit(.noFace)
            }
            exitCoord.exitOnce(code: 0, stopCapture: false)
        }

        withExtendedLifetime(sources) {
            dispatchMain()
        }
    }

    static func runStream(intervalSec: TimeInterval) -> Never {
        setvbuf(stdout, nil, _IOLBF, 0)
        let capture = CaptureController()
        let vision = VisionPostureEngine()
        let exitCoord = WorkerExitCoordinator(capture: capture)

        let sources = installExitWatchers {
            exitCoord.exitOnce(code: 0, stopCapture: true)
        }

        capture.onExternalCameraConflict = {
            emit(.error("camera_in_use"))
            exitCoord.exitOnce(code: 0, stopCapture: true)
        }

        capture.onPixelBuffer = { pixelBuffer, _ in
            if let sample = vision.analyze(pixelBuffer: pixelBuffer, lidAngleDeg: nil) {
                emit(.sample(sample))
            } else {
                emit(.noFace)
            }
            return .retry
        }

        capture.startContinuous(minIntervalSec: max(0.30, intervalSec)) { reason in
            emit(.error(reason))
            // Callback runs on `com.checkyoself.capture` when camera did not start, so skip `queue.sync`.
            exitCoord.exitOnce(code: 1, stopCapture: false)
        }

        withExtendedLifetime(sources) {
            dispatchMain()
        }
    }

    private static func emit(_ event: ProbeWireEvent) {
        if let data = try? JSONEncoder().encode(event),
           var line = String(data: data, encoding: .utf8) {
            line.append("\n")
            fputs(line, stdout)
            fflush(stdout)
        }
    }

    /// Watches SIGTERM, SIGINT, and stdin EOF (when parent closes pipe or terminates)
    /// so the worker NEVER becomes an orphan and ALWAYS restores Center Stage before exiting.
    private static func installExitWatchers(onExit: @escaping @Sendable () -> Void) -> [any DispatchSourceProtocol] {
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)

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
