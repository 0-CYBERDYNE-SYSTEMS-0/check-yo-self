import AppKit
import CheckYoSelfRuntime
import CoreGraphics
import CoreMediaIO
import Foundation
import IOKit
import IOKit.hid

/// Reads the Apple Silicon MacBook built-in SPU Lid Angle Sensor (HID Usage Page 0x0020, Usage 0x008A).
/// Verified on M4 MacBook Air: Report ID 1 returns 3 bytes `[1, lo, hi]` representing whole degrees.
/// Zero background polling; opens on-demand, retries transient open failures after 30s,
/// and combines readings with cross-Mac `AppleClamshellState`.
final class LidAngleSensor: @unchecked Sendable {
    private let lock = NSLock()
    private var manager: IOHIDManager?
    private var device: IOHIDDevice?
    private var retryPolicy = LidSensorRetryPolicy(retryCooldownSec: 30.0)

    func readAngleDegrees() -> Double? {
        lock.lock()
        defer { lock.unlock() }

        let now = ProcessInfo.processInfo.systemUptime
        if device == nil, retryPolicy.shouldAttemptSetup(at: now) {
            setupLocked(at: now)
        }
        guard let device else { return nil }

        var buffer = [UInt8](repeating: 0, count: 8)
        var length = CFIndex(buffer.count)
        let status = IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, 1, &buffer, &length)
        guard status == kIOReturnSuccess, length >= 3 else {
            // Reset stale HID handle (e.g., after sleep/wake) so the next call reconnects cleanly.
            teardownLocked()
            return nil
        }

        let raw = UInt16(buffer[1]) | (UInt16(buffer[2]) << 8)
        let degrees = Double(raw)
        // Guard against impossible readings if hardware/report format differs on another Mac.
        guard degrees >= 0.0 && degrees <= 185.0 else { return nil }
        return degrees
    }

    /// Reads `AppleClamshellState` from `IOPMrootDomain` (supported across M1-M4 MacBooks).
    func isClamshellClosed() -> Bool? {
        guard let matching = IOServiceMatching("IOPMrootDomain") else { return nil }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(service) }

        guard let prop = IORegistryEntryCreateCFProperty(
            service,
            "AppleClamshellState" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() else {
            return nil
        }
        if let closed = prop as? Bool {
            return closed
        }
        if let num = prop as? NSNumber {
            return num.boolValue
        }
        return nil
    }

    /// Combines `AppleClamshellState` with the SPU hinge-angle sensor reading.
    func isLidClosed() -> Bool {
        let clamshell = isClamshellClosed()
        let angle = clamshell == true ? nil : readAngleDegrees()
        lock.lock()
        let policy = retryPolicy
        lock.unlock()
        return policy.isLidClosed(clamshellClosed: clamshell, angleDegrees: angle)
    }

    private func teardownLocked() {
        if let device {
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
            self.device = nil
        }
        if let manager {
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            self.manager = nil
        }
    }

    private func setupLocked(at now: TimeInterval) {
        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let match: [String: Any] = [
            kIOHIDVendorIDKey: 0x05AC,
            kIOHIDProductIDKey: 0x8104,
            kIOHIDDeviceUsagePageKey: 0x0020,
            kIOHIDDeviceUsageKey: 0x008A
        ]
        IOHIDManagerSetDeviceMatching(mgr, match as CFDictionary)
        guard IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else {
            IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
            retryPolicy.recordSetupFailure(at: now)
            return
        }
        guard let devices = IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice>,
              let first = devices.first else {
            IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
            retryPolicy.recordSetupFailure(at: now)
            return
        }
        guard IOHIDDeviceOpen(first, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else {
            IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
            retryPolicy.recordSetupFailure(at: now)
            return
        }
        self.manager = mgr
        self.device = first
        retryPolicy.recordSetupSuccess()
    }

    deinit {
        lock.lock()
        defer { lock.unlock() }
        teardownLocked()
    }
}

/// Reliably checks whether *any* camera device is currently running in macOS via CoreMediaIO
/// (`kCMIODevicePropertyDeviceIsRunningSomewhere`). Much more reliable than
/// `AVCaptureDevice.isInUseByAnotherApplication` on modern macOS where `cameracaptured` shares streams.
@MainActor
final class ExternalCameraMonitor {
    private static let builtInTransportType: UInt32 = 0x626C746E // kIOAudioDeviceTransportTypeBuiltIn ('bltn')

    private var deviceIDs: [CMIOObjectID] = []
    private nonisolated(unsafe) var listenerBlocks: [(CMIOObjectID, CMIOObjectPropertyListenerBlock)] = []
    private nonisolated(unsafe) var devicesListBlock: CMIOObjectPropertyListenerBlock?
    var onCameraStateChanged: (() -> Void)?

    init() {
        refreshDevices()
    }

    deinit {
        removeAllListeners()
    }

    /// True if any CoreMediaIO video device is currently active anywhere on the system.
    func isAnyCameraRunningSomewhere() -> Bool {
        if deviceIDs.isEmpty {
            refreshDevices()
        }
        for id in deviceIDs where queryIsRunningSomewhere(deviceID: id) {
            return true
        }
        return false
    }

    /// True if a CoreMediaIO video device is running, optionally excluding the built-in camera
    /// so active `--stream` monitoring can still yield to external, virtual, or secondary cameras.
    func isOtherCameraRunningSomewhere(excludingBuiltIn: Bool) -> Bool {
        if deviceIDs.isEmpty {
            refreshDevices()
        }
        for id in deviceIDs {
            if excludingBuiltIn, isBuiltInDevice(deviceID: id) {
                continue
            }
            if queryIsRunningSomewhere(deviceID: id) {
                return true
            }
        }
        return false
    }

    func startListening() {
        stopListening()
        attachDeviceListListener()
        attachPerDeviceListeners()
    }

    func stopListening() {
        removeAllListeners()
    }

    private nonisolated func removeAllListeners() {
        var perDeviceAddress = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeWildcard),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        for (id, block) in listenerBlocks {
            CMIOObjectRemovePropertyListenerBlock(id, &perDeviceAddress, DispatchQueue.main, block)
        }
        listenerBlocks.removeAll()

        if let block = devicesListBlock {
            var listAddress = CMIOObjectPropertyAddress(
                mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
                mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
            )
            CMIOObjectRemovePropertyListenerBlock(CMIOObjectID(kCMIOObjectSystemObject), &listAddress, DispatchQueue.main, block)
            devicesListBlock = nil
        }
    }

    private func attachDeviceListListener() {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        let block: CMIOObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.detachPerDeviceListeners()
                self.attachPerDeviceListeners()
                self.onCameraStateChanged?()
            }
        }
        if CMIOObjectAddPropertyListenerBlock(CMIOObjectID(kCMIOObjectSystemObject), &address, DispatchQueue.main, block) == noErr {
            devicesListBlock = block
        }
    }

    private func attachPerDeviceListeners() {
        refreshDevices()

        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeWildcard),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )

        for id in deviceIDs {
            let block: CMIOObjectPropertyListenerBlock = { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.onCameraStateChanged?()
                }
            }
            let status = CMIOObjectAddPropertyListenerBlock(id, &address, DispatchQueue.main, block)
            if status == noErr {
                listenerBlocks.append((id, block))
            }
        }
    }

    private func detachPerDeviceListeners() {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeWildcard),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        for (id, block) in listenerBlocks {
            CMIOObjectRemovePropertyListenerBlock(id, &address, DispatchQueue.main, block)
        }
        listenerBlocks.removeAll()
    }

    private func refreshDevices() {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var dataSize: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            deviceIDs = []
            return
        }

        let count = Int(dataSize) / MemoryLayout<CMIOObjectID>.size
        var ids = [CMIOObjectID](repeating: 0, count: count)
        var dataUsed: UInt32 = 0
        let status = CMIOObjectGetPropertyData(
            CMIOObjectID(kCMIOObjectSystemObject),
            &address,
            0,
            nil,
            dataSize,
            &dataUsed,
            &ids
        )
        deviceIDs = status == noErr ? ids : []
    }

    private func isBuiltInDevice(deviceID: CMIOObjectID) -> Bool {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyTransportType),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        guard CMIOObjectHasProperty(deviceID, &address) else { return false }

        var transportType: UInt32 = 0
        var dataUsed: UInt32 = 0
        let status = CMIOObjectGetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<UInt32>.size),
            &dataUsed,
            &transportType
        )
        return status == noErr && transportType == Self.builtInTransportType
    }

    private func queryIsRunningSomewhere(deviceID: CMIOObjectID) -> Bool {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeWildcard),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        guard CMIOObjectHasProperty(deviceID, &address) else { return false }

        var isRunning: UInt32 = 0
        var dataUsed: UInt32 = 0
        let status = CMIOObjectGetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<UInt32>.size),
            &dataUsed,
            &isRunning
        )
        return status == noErr && isRunning != 0
    }
}

/// Zero-cost system gates: display sleep, screen lock, HID inactivity, Low Power Mode, and thermal state.
@MainActor
final class SystemPowerGate {
    private var state: SystemPowerGateState

    var isScreenUnavailable: Bool {
        state.isScreenUnavailable
    }

    var isDisplayAsleepOrLockedOrResigned: Bool {
        state.isScreenUnavailable
    }

    var isLowPowerMode: Bool {
        state.isLowPowerMode
    }

    var thermalState: ProcessInfo.ThermalState {
        state.thermalState
    }

    var onGateChanged: (() -> Void)?

    private nonisolated(unsafe) var workspaceObservers: [NSObjectProtocol] = []
    private nonisolated(unsafe) var defaultObservers: [NSObjectProtocol] = []
    private nonisolated(unsafe) var distributedObservers: [NSObjectProtocol] = []

    init() {
        // Per NSProcessInfo.h: read thermalState BEFORE registering thermalStateDidChangeNotification.
        // Note: CGSSessionScreenIsLocked is undocumented; parseSessionLocked safely defaults to false.
        let initialLocked = SystemPowerGateState.parseSessionLocked(
            from: CGSessionCopyCurrentDictionary() as? [String: Any]
        )
        self.state = SystemPowerGateState(
            isDisplayAsleep: false,
            isScreenLocked: initialLocked,
            isSessionResigned: false,
            isLowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            thermalState: ProcessInfo.processInfo.thermalState
        )
        installObservers()
    }

    deinit {
        let ws = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers {
            ws.removeObserver(obs)
        }
        workspaceObservers.removeAll()

        let nc = NotificationCenter.default
        for obs in defaultObservers {
            nc.removeObserver(obs)
        }
        defaultObservers.removeAll()

        let dnc = DistributedNotificationCenter.default()
        for obs in distributedObservers {
            dnc.removeObserver(obs)
        }
        distributedObservers.removeAll()
    }

    /// Seconds since last keyboard, mouse, or trackpad input.
    func hidIdleSeconds() -> TimeInterval {
        let anyEvent = CGEventType(rawValue: ~0) ?? .null
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyEvent)
    }

    var isLowPowerOrWarm: Bool {
        state.isLowPowerOrWarm
    }

    /// Recommended continuous capture cadence (seconds between Vision evaluations).
    var continuousIntervalSec: TimeInterval {
        state.continuousIntervalSec
    }

    var isThermalCritical: Bool {
        state.isThermalCritical
    }

    private func installObservers() {
        let ws = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            ws.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.state.screensDidSleep()
                    self?.onGateChanged?()
                }
            }
        )
        workspaceObservers.append(
            ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.state.systemWillSleep()
                    self?.onGateChanged?()
                }
            }
        )
        workspaceObservers.append(
            ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.state.screensDidWake()
                    self?.onGateChanged?()
                }
            }
        )
        workspaceObservers.append(
            ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    // Dark Wake fires didWakeNotification without waking the display; keep isDisplayAsleep latched.
                    self?.state.systemDidWake()
                    self?.onGateChanged?()
                }
            }
        )
        workspaceObservers.append(
            ws.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.state.sessionDidResign()
                    self?.onGateChanged?()
                }
            }
        )
        workspaceObservers.append(
            ws.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.state.sessionDidBecomeActive()
                    self?.onGateChanged?()
                }
            }
        )

        let nc = NotificationCenter.default
        defaultObservers.append(
            nc.addObserver(forName: NSNotification.Name.NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.state.updateLowPowerMode(ProcessInfo.processInfo.isLowPowerModeEnabled)
                    self?.onGateChanged?()
                }
            }
        )
        defaultObservers.append(
            nc.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.state.updateThermalState(ProcessInfo.processInfo.thermalState)
                    self?.onGateChanged?()
                }
            }
        )

        let dnc = DistributedNotificationCenter.default()
        distributedObservers.append(
            dnc.addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.state.screenDidLock()
                    self?.onGateChanged?()
                }
            }
        )
        distributedObservers.append(
            dnc.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.state.screenDidUnlock()
                    self?.onGateChanged?()
                }
            }
        )
    }
}
