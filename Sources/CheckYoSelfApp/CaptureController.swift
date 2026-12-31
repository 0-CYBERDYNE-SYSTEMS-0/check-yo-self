import AVFoundation
import CoreVideo
import Foundation

enum CaptureFrameDisposition: Sendable {
    /// No usable face yet (e.g., camera still settling); keep waiting during a burst.
    case retry
    /// Valid reading obtained; in Eco Burst mode, shut down the camera immediately.
    case finishBurst
    /// Burst frame spotted posture drift; seamlessly keep the warm session open at `minIntervalSec`
    /// with zero camera restart or extra LED blink.
    case promoteToContinuous(minIntervalSec: TimeInterval)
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
    private var burstCompletion: ((Bool) -> Void)?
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

    /// Starts a brief single-frame burst: wakes camera, skips 2 warm-up frames (~133ms @ 15fps),
    /// delivers frames until `onPixelBuffer` returns `.finishBurst` / `.promoteToContinuous` (or `timeoutSec` elapses),
    /// then shuts camera down immediately unless promoted to continuous tracking.
    func runSingleBurst(timeoutSec: TimeInterval = 1.0, completion: @escaping @Sendable (Bool) -> Void) {
        queue.async { [weak self] in
            guard let self else {
                completion(false)
                return
            }
            guard self.configureSessionIfNeeded() else {
                completion(false)
                return
            }
            if self.device?.isInUseByAnotherApplication == true {
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    self?.onExternalCameraConflict?()
                }
                return
            }

            self.burstTimeoutWorkItem?.cancel()
            self.isBurstMode = true
            self.burstDelivered = false
            self.burstCompletion = completion
            self.frameCountSinceStart = 0
            self.minFrameIntervalSec = 0.12

            self.startSessionLocked()

            let timeout = DispatchWorkItem { [weak self] in
                guard let self else { return }
                if self.isBurstMode && !self.burstDelivered {
                    self.burstDelivered = true
                    self.isBurstMode = false
                    self.stopSessionLocked()
                    let cb = self.burstCompletion
                    self.burstCompletion = nil
                    cb?(false)
                }
            }
            self.burstTimeoutWorkItem = timeout
            self.queue.asyncAfter(deadline: .now() + timeoutSec, execute: timeout)
        }
    }

    /// Holds camera open with software frame decimation (`minIntervalSec`) for calibration, confirmation,
    /// active alerting (for instant <300ms recovery), or user-selected Continuous mode.
    /// Calls `onStartupFailure` if the camera device cannot be configured or fails to start.
    func startContinuous(
        minIntervalSec: TimeInterval,
        onStartupFailure: (@Sendable (String) -> Void)? = nil
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            self.burstTimeoutWorkItem?.cancel()
            self.burstTimeoutWorkItem = nil
            self.isBurstMode = false
            self.burstCompletion = nil
            self.minFrameIntervalSec = max(0.25, minIntervalSec)

            guard self.configureSessionIfNeeded() else {
                onStartupFailure?("camera_unavailable")
                return
            }
            if self.device?.isInUseByAnotherApplication == true {
                onStartupFailure?("camera_in_use")
                return
            }
            if !self.isRunning {
                self.frameCountSinceStart = 0
                self.startSessionLocked()
                if !self.isRunning {
                    onStartupFailure?("camera_start_failed")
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
            let pending = self.burstCompletion
            self.burstCompletion = nil
            self.stopSessionLocked()
            pending?(false)
        }
    }

    /// Synchronous teardown for `applicationWillTerminate` so Center Stage & camera are always cleanly released.
    func stopImmediatelyOnExit() {
        queue.sync {
            burstTimeoutWorkItem?.cancel()
            burstTimeoutWorkItem = nil
            isBurstMode = false
            burstCompletion = nil
            stopSessionLocked()
        }
    }

    // MARK: - Private Setup

    private func configureSessionIfNeeded() -> Bool {
        if session != nil { return true }

        let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .unspecified)
            ?? AVCaptureDevice.default(for: .video)
        guard let camera else { return false }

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

            // Pick a low hardware-advertised frame rate (targeting 8-15 fps) so AE settles quickly inside bursts
            // without starving the burst timeout or forcing unsupported 1 fps durations.
            if let bestRange = chosen.videoSupportedFrameRateRanges.min(by: { $0.minFrameRate < $1.minFrameRate }) {
                let desiredFPS = min(bestRange.maxFrameRate, max(bestRange.minFrameRate, 10.0))
                let targetDuration = CMTime(value: 1, timescale: CMTimeScale(max(1, Int32(round(desiredFPS)))))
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
    /// Only overrides Control Center when Center Stage is actually enabled.
    private func disableCenterStageForCapture() {
        guard !didOverrideCenterStage else { return }
        if AVCaptureDevice.isCenterStageEnabled {
            AVCaptureDevice.centerStageControlMode = .app
            AVCaptureDevice.isCenterStageEnabled = false
            didOverrideCenterStage = true
        }
    }

    /// Always returns Center Stage toggle ownership (and prior enabled state) to macOS Control Center when idle.
    private func restoreCenterStageControl() {
        guard didOverrideCenterStage else { return }
        AVCaptureDevice.isCenterStageEnabled = true
        AVCaptureDevice.centerStageControlMode = .user
        didOverrideCenterStage = false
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
            case .finishBurst:
                burstDelivered = true
                isBurstMode = false
                burstTimeoutWorkItem?.cancel()
                burstTimeoutWorkItem = nil
                stopSessionLocked()
                let cb = burstCompletion
                burstCompletion = nil
                cb?(true)
            case .promoteToContinuous(let interval):
                burstDelivered = true
                isBurstMode = false
                burstTimeoutWorkItem?.cancel()
                burstTimeoutWorkItem = nil
                minFrameIntervalSec = max(0.25, interval)
                let cb = burstCompletion
                burstCompletion = nil
                cb?(true)
            }
        }
    }
}
