import AVFoundation
import CheckYoSelfCore
import CheckYoSelfRuntime
import CoreVideo
import Foundation

enum CaptureFrameDisposition: Sendable {
    /// No usable face yet (e.g., camera still settling); keep waiting during a burst.
    case retry
    /// Valid reading obtained; shut down the camera immediately before emitting the sample.
    case finishBurst(VisionSample)
}

/// Ultra-low-power macOS webcam capture controller:
/// - Runs exclusively on a serial `.utility` queue (Apple Silicon Efficiency Cores)
/// - Selects the lowest-resolution binned `420v` NV12 format + lowest hardware-supported FPS (never forcing invalid 1 fps)
/// - Disables Center Stage *only* while capturing and restores `.user` immediately on stop
/// - Supports both Eco Burst (camera OFF between checks) and software-gated Continuous streaming
final class CaptureController: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.checkyoself.capture", qos: .utility)
    private let stateLock = NSLock()

    private var session: AVCaptureSession?
    private var device: AVCaptureDevice?
    private var videoOutput: AVCaptureVideoDataOutput?

    private var isRunningInternal = false
    private var didOverrideCenterStage = false
    private var frameCountSinceStart = 0
    private var lastProcessedTimestamp: CFAbsoluteTime = 0
    private var minFrameIntervalSec: TimeInterval = 0.65

    private var isBurstMode = false
    private var burstDelivered = false
    private var burstTimeoutWorkItem: DispatchWorkItem?
    private var burstCompletion: (@Sendable (BurstOutcome) -> Void)?
    private var inUseObservation: NSKeyValueObservation?
    private var sessionInterruptedObserver: NSObjectProtocol?

    /// Called on the `.utility` queue with a zero-copy `420v` `CVPixelBuffer`.
    var onPixelBuffer: ((CVPixelBuffer, Bool) -> CaptureFrameDisposition)?

    /// Called when another application claims/interrupts the active camera session.
    var onExternalCameraConflict: (() -> Void)?

    var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isRunningInternal
    }

    static func authorizationStatus() -> AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .video)
    }

    static func requestAccessIfNeeded(completion: @escaping @Sendable (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            completion(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                completion(granted)
            }
        case .denied, .restricted:
            completion(false)
        @unknown default:
            completion(false)
        }
    }

    /// Starts a brief single-frame burst: wakes the built-in camera, skips 2 warm-up frames,
    /// delivers frames until `onPixelBuffer` returns `.finishBurst(sample)` (or `timeoutSec` elapses),
    /// then stops the session and restores Center Stage before invoking `completion`.
    func runSingleBurst(
        timeoutSec: TimeInterval = WorkerBudgets.probeWorkerTimeoutSec,
        completion: @escaping @Sendable (BurstOutcome) -> Void
    ) {
        queue.async { [weak self] in
            guard let self else {
                completion(.error(.cameraUnavailable))
                return
            }
            guard self.configureSessionIfNeeded() else {
                completion(.error(.cameraUnavailable))
                return
            }
            if self.device?.isInUseByAnotherApplication == true {
                completion(.error(.cameraInUse))
                return
            }

            self.burstTimeoutWorkItem?.cancel()
            self.isBurstMode = true
            self.burstDelivered = false
            self.burstCompletion = completion
            self.frameCountSinceStart = 0
            self.minFrameIntervalSec = 0.12

            // Schedule the monotonic deadline BEFORE calling startSessionLocked() so slow camera startup
            // cannot stretch past the worker budget.
            let deadline = DispatchTime.now() + timeoutSec
            let timeout = DispatchWorkItem { [weak self] in
                guard let self else { return }
                if self.isBurstMode && !self.burstDelivered {
                    self.burstDelivered = true
                    self.isBurstMode = false
                    self.burstTimeoutWorkItem = nil
                    self.stopSessionLocked()
                    let cb = self.burstCompletion
                    self.burstCompletion = nil
                    cb?(.noFace)
                }
            }
            self.burstTimeoutWorkItem = timeout
            self.queue.asyncAfter(deadline: deadline, execute: timeout)

            self.startSessionLocked()
            if !self.isRunning && self.isBurstMode && !self.burstDelivered {
                self.burstDelivered = true
                self.isBurstMode = false
                self.burstTimeoutWorkItem?.cancel()
                self.burstTimeoutWorkItem = nil
                self.stopSessionLocked()
                let cb = self.burstCompletion
                self.burstCompletion = nil
                cb?(.error(.cameraStartFailed))
            }
        }
    }

    /// Holds camera open with software frame decimation (`minIntervalSec`) for calibration, confirmation,
    /// active alerting (for instant <300ms recovery), or user-selected Continuous mode.
    /// Calls `onStartupFailure` with a typed `WorkerErrorCode` if the camera cannot be configured or started.
    func startContinuous(
        minIntervalSec: TimeInterval,
        onStartupFailure: (@Sendable (WorkerErrorCode) -> Void)? = nil
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            self.burstTimeoutWorkItem?.cancel()
            self.burstTimeoutWorkItem = nil
            self.isBurstMode = false
            self.burstCompletion = nil
            self.minFrameIntervalSec = max(0.25, minIntervalSec)

            guard self.configureSessionIfNeeded() else {
                onStartupFailure?(.cameraUnavailable)
                return
            }
            if self.device?.isInUseByAnotherApplication == true {
                onStartupFailure?(.cameraInUse)
                return
            }
            if !self.isRunning {
                self.frameCountSinceStart = 0
                self.startSessionLocked()
                if !self.isRunning {
                    onStartupFailure?(.cameraStartFailed)
                }
            }
        }
    }

    func updateContinuousInterval(_ minIntervalSec: TimeInterval) {
        queue.async { [weak self] in
            self?.minFrameIntervalSec = max(0.25, minIntervalSec)
        }
    }

    /// Immediately shuts down the camera sensor (`DevicePowerState=0`) and restores Center Stage control to `.user`.
    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.burstTimeoutWorkItem?.cancel()
            self.burstTimeoutWorkItem = nil
            self.isBurstMode = false
            self.burstDelivered = true
            let pending = self.burstCompletion
            self.burstCompletion = nil
            self.stopSessionLocked()
            pending?(.noFace)
        }
    }

    /// Synchronous teardown for `applicationWillTerminate` so Center Stage & camera are always cleanly released.
    func stopImmediatelyOnExit() {
        queue.sync {
            burstTimeoutWorkItem?.cancel()
            burstTimeoutWorkItem = nil
            isBurstMode = false
            burstDelivered = true
            burstCompletion = nil
            stopSessionLocked()
        }
    }

    // MARK: - Private Setup

    private func configureSessionIfNeeded() -> Bool {
        if session != nil { return true }

        // Restrict discovery strictly to the built-in camera so Continuity Camera is never woken.
        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .unspecified) else {
            return false
        }

        let captureSession = AVCaptureSession()
        captureSession.beginConfiguration()

        guard let input = try? AVCaptureDeviceInput(device: camera),
              captureSession.canAddInput(input) else {
            captureSession.commitConfiguration()
            return false
        }
        captureSession.addInput(input)

        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ]
        output.setSampleBufferDelegate(self, queue: queue)

        guard captureSession.canAddOutput(output) else {
            captureSession.commitConfiguration()
            return false
        }
        captureSession.addOutput(output)

        selectLowestPowerFormat(for: camera)
        captureSession.commitConfiguration()

        self.device = camera
        self.videoOutput = output
        self.session = captureSession
        installConflictObservers(camera: camera, session: captureSession)
        return true
    }

    private func installConflictObservers(camera: AVCaptureDevice, session: AVCaptureSession) {
        inUseObservation?.invalidate()
        inUseObservation = camera.observe(\.isInUseByAnotherApplication, options: [.new]) { [weak self] _, change in
            if change.newValue == true {
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    self?.onExternalCameraConflict?()
                }
            }
        }
        if let existing = sessionInterruptedObserver {
            NotificationCenter.default.removeObserver(existing)
        }
        sessionInterruptedObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.wasInterruptedNotification,
            object: session,
            queue: nil
        ) { [weak self] _ in
            DispatchQueue.global(qos: .utility).async { [weak self] in
                self?.onExternalCameraConflict?()
            }
        }
    }

    /// Picks the lowest-resolution (320..640 wide) native `420v` format and its lowest hardware-supported FPS.
    private func selectLowestPowerFormat(for camera: AVCaptureDevice) {
        let candidates = camera.formats.compactMap { format -> (AVCaptureDevice.Format, Int32, Int32, Bool)? in
            let desc = format.formatDescription
            let subType = CMFormatDescriptionGetMediaSubType(desc)
            let is420v = (subType == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
            let dims = CMVideoFormatDescriptionGetDimensions(desc)
            guard dims.width >= 320, dims.width <= 1280 else { return nil }
            return (format, dims.width, dims.height, is420v)
        }

        // Prefer 420v, width <= 640, smallest pixel area.
        let sorted = candidates.sorted { a, b in
            if a.3 != b.3 { return a.3 && !b.3 }
            let aSmall = a.1 <= 640
            let bSmall = b.1 <= 640
            if aSmall != bSmall { return aSmall && !bSmall }
            return (a.1 * a.2) < (b.1 * b.2)
        }

        guard let chosen = sorted.first?.0 else { return }

        do {
            try camera.lockForConfiguration()
            defer { camera.unlockForConfiguration() }

            camera.activeFormat = chosen

            // Pick a clamped hardware-advertised frame duration (targeting 10 fps) so fractional-FPS cameras
            // (29.97, 14.985, 7.5 fps) never trigger an uncatchable NSInvalidArgumentException / SIGABRT.
            let specs = chosen.videoSupportedFrameRateRanges.map { range in
                FrameRateRangeSpec(
                    minFrameRate: range.minFrameRate,
                    maxFrameRate: range.maxFrameRate,
                    minFrameDuration: range.minFrameDuration,
                    maxFrameDuration: range.maxFrameDuration
                )
            }
            if let targetDuration = FrameDurationSelector.select(from: specs, targetFPS: 10.0) {
                camera.activeVideoMinFrameDuration = targetDuration
                camera.activeVideoMaxFrameDuration = targetDuration
            }
        } catch {
            // Keep default camera format if lock fails.
        }
    }

    private func startSessionLocked() {
        guard let session else { return }
        guard !isRunning else { return }

        // Mark active BEFORE calling startRunning() so CoreMediaIO's synchronous/async
        // `DeviceIsRunningSomewhere = 1` notification never mistakes our own startup for another app.
        stateLock.lock()
        isRunningInternal = true
        stateLock.unlock()

        disableCenterStageForCapture()
        session.startRunning()

        let started = session.isRunning
        if !started {
            restoreCenterStageControl()
        }
        stateLock.lock()
        isRunningInternal = started
        stateLock.unlock()
    }

    private func stopSessionLocked() {
        inUseObservation?.invalidate()
        inUseObservation = nil
        if let obs = sessionInterruptedObserver {
            NotificationCenter.default.removeObserver(obs)
            sessionInterruptedObserver = nil
        }
        if let session, session.isRunning {
            session.stopRunning()
        }
        restoreCenterStageControl()

        stateLock.lock()
        isRunningInternal = false
        stateLock.unlock()
    }

    /// Prevents M4 12MP Center Stage digital zoom from silently distorting face-size distance calibration.
    /// Persists an atomic breadcrumb before overriding Control Center so a SIGKILL/crash can still recover.
    private func disableCenterStageForCapture() {
        guard !didOverrideCenterStage else { return }
        if AVCaptureDevice.isCenterStageEnabled {
            CenterStageBreadcrumbStore.default.write(
                CenterStageBreadcrumb(overrideActive: true, wasEnabled: true)
            )
            AVCaptureDevice.centerStageControlMode = .app
            AVCaptureDevice.isCenterStageEnabled = false
            didOverrideCenterStage = true
        }
    }

    /// Always returns Center Stage toggle ownership (and prior enabled state) to macOS Control Center when idle.
    /// Never writes `isCenterStageEnabled` while `centerStageControlMode == .user`.
    private func restoreCenterStageControl() {
        guard didOverrideCenterStage else { return }
        if AVCaptureDevice.centerStageControlMode != .user {
            AVCaptureDevice.isCenterStageEnabled = true
            AVCaptureDevice.centerStageControlMode = .user
        }
        didOverrideCenterStage = false
        CenterStageBreadcrumbStore.default.clear()
    }

    /// Crash-safe recovery entry point invoked by the short-lived `--restore-center-stage` worker on startup.
    static func restoreCenterStageFromBreadcrumbIfNeeded() {
        let store = CenterStageBreadcrumbStore.default
        if let crumb = store.read(), crumb.overrideActive {
            if AVCaptureDevice.centerStageControlMode != .user {
                AVCaptureDevice.isCenterStageEnabled = crumb.wasEnabled
                AVCaptureDevice.centerStageControlMode = .user
            }
        }
        store.clear()
    }

    // MARK: - AVCaptureVideoDataOutputSampleBufferDelegate

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        frameCountSinceStart += 1

        // Skip initial 2 warm-up frames (~133 ms @ 15 fps) so auto-exposure isn't pitch black/blown out.
        if frameCountSinceStart <= 2 {
            return
        }

        let now = CFAbsoluteTimeGetCurrent()
        if (now - lastProcessedTimestamp) < minFrameIntervalSec {
            return
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastProcessedTimestamp = now

        let wasBurst = isBurstMode
        let disposition = onPixelBuffer?(pixelBuffer, wasBurst) ?? .retry

        if wasBurst && isBurstMode && !burstDelivered {
            switch disposition {
            case .retry:
                break
            case .finishBurst(let sample):
                burstDelivered = true
                isBurstMode = false
                burstTimeoutWorkItem?.cancel()
                burstTimeoutWorkItem = nil
                stopSessionLocked()
                let cb = burstCompletion
                burstCompletion = nil
                cb?(.sample(sample))
            }
        }
    }
}
