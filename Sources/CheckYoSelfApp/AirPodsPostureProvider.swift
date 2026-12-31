#if ENABLE_AIRPODS
import CoreMotion
import Foundation
import CheckYoSelfCore

/// Optional zero-camera, zero-LED posture sensor using AirPods 3/4 / Pro / Max head-motion IMU.
/// Throttled to ~2 Hz on a background operation queue so Bluetooth & CPU impact stay negligible.
final class AirPodsPostureProvider: NSObject, CMHeadphoneMotionManagerDelegate, @unchecked Sendable {
    private let manager = CMHeadphoneMotionManager()
    private let lock = NSLock()
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.checkyoself.airpods"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .utility
        return q
    }()

    private var lastEmitTime: CFAbsoluteTime = 0
    private var _isConnected: Bool = false

    var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isConnected
    }

    var onConnectionChanged: (@Sendable (Bool) -> Void)?
    var onSample: (@Sendable (HeadphoneSample) -> Void)?

    override init() {
        super.init()
        manager.delegate = self
    }

    var isSupported: Bool {
        manager.isDeviceMotionAvailable
    }

    func start() {
        guard manager.isDeviceMotionAvailable else {
            setConnected(false)
            return
        }
        if !manager.isConnectionStatusActive {
            manager.startConnectionStatusUpdates()
        }
        guard !manager.isDeviceMotionActive else { return }

        manager.startDeviceMotionUpdates(to: queue) { [weak self] motion, _ in
            guard let self, let motion else { return }
            let now = CFAbsoluteTimeGetCurrent()
            // Throttle 100 Hz AirPods stream to 2 Hz
            self.lock.lock()
            let shouldEmit = (now - self.lastEmitTime) >= 0.45
            if shouldEmit {
                self.lastEmitTime = now
            }
            self.lock.unlock()
            guard shouldEmit else { return }

            self.setConnected(true)

            // Flip CoreMotion pitch sign so nodding chin forward/down is positive (matches Vision convention).
            let sample = HeadphoneSample(
                timestamp: Date(),
                pitchRad: -motion.attitude.pitch,
                rollRad: motion.attitude.roll
            )
            self.onSample?(sample)
        }
    }

    func stop() {
        if manager.isDeviceMotionActive {
            manager.stopDeviceMotionUpdates()
        }
        if manager.isConnectionStatusActive {
            manager.stopConnectionStatusUpdates()
        }
        lock.lock()
        _isConnected = false
        lock.unlock()
    }

    private func setConnected(_ connected: Bool) {
        lock.lock()
        let changed = (_isConnected != connected)
        _isConnected = connected
        lock.unlock()
        if changed {
            onConnectionChanged?(connected)
        }
    }

    func headphoneMotionManagerDidConnect(_ manager: CMHeadphoneMotionManager) {
        setConnected(true)
    }

    func headphoneMotionManagerDidDisconnect(_ manager: CMHeadphoneMotionManager) {
        setConnected(false)
    }
}
#endif
