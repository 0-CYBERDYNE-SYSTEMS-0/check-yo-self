import AppKit
import CoreGraphics
import CoreMediaIO
import Foundation
import IOKit.hid

/// Reads the Apple Silicon MacBook built-in SPU Lid Angle Sensor (HID Usage Page 0x0020, Usage 0x008A).
/// Verified on M4 MacBook Air: Report ID 1 returns 3 bytes `[1, lo, hi]` representing whole degrees.
/// Zero background polling; opens on-demand and gracefully returns `nil` if unavailable.
final class LidAngleSensor: @unchecked Sendable {
    private let lock = NSLock()
    private var manager: IOHIDManager?
    private var device: IOHIDDevice?
    private var isSetupAttempted = false

    func readAngleDegrees() -> Double? {
        lock.lock()
        defer { lock.unlock() }

        if !isSetupAttempted {
            setupLocked()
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

    private func teardownLocked() {
        if let device {
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
            self.device = nil
        }
        if let manager {
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            self.manager = nil
        }
        isSetupAttempted = false
    }

    private func setupLocked() {
        isSetupAttempted = true
        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let match: [String: Any] = [
            kIOHIDVendorIDKey: 0x05AC,
            kIOHIDProductIDKey: 0x8104,
            kIOHIDDeviceUsagePageKey: 0x0020,
            kIOHIDDeviceUsageKey: 0x008A
        ]
        IOHIDManagerSetDeviceMatching(mgr, match as CFDictionary)
        guard IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else {
            return
        }
        guard let devices = IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice>,
              let first = devices.first else {
            IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
            return
        }
        guard IOHIDDeviceOpen(first, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else {
            IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
            return
        }
        self.manager = mgr
        self.device = first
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
    private var deviceIDs: [CMIOObjectID] = []
    private var listenerBlocks: [(CMIOObjectID, CMIOObjectPropertyListenerBlock)] = []
    private var devicesListBlock: CMIOObjectPropertyListenerBlock?
    var onCameraStateChanged: (() -> Void)?

    init() {
        refreshDevices()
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

    func startListening() {
        stopListening()
        attachDeviceListListener()
        attachPerDeviceListeners()
    }

    func stopListening() {
        detachPerDeviceListeners()
        if let block = devicesListBlock {
            var address = CMIOObjectPropertyAddress(
                mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
                mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
            )
            CMIOObjectRemovePropertyListenerBlock(CMIOObjectID(kCMIOObjectSystemObject), &address, DispatchQueue.main, block)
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
    private var isDisplayAsleep: Bool = false
    private var isScreenLocked: Bool = false
    private var isSessionResigned: Bool = false

    var isScreenUnavailable: Bool {
        isDisplayAsleep || isScreenLocked || isSessionResigned
    }

    private(set) var isLowPowerMode: Bool = false
    private(set) var thermalState: ProcessInfo.ThermalState = .nominal

    var onGateChanged: (() -> Void)?

    private var workspaceObservers: [NSObjectProtocol] = []
    private var defaultObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []

    init() {
        // Per NSProcessInfo.h: read thermalState BEFORE registering thermalStateDidChangeNotification.
        self.thermalState = ProcessInfo.processInfo.thermalState
        self.isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        installObservers()
    }

    /// Seconds since last keyboard, mouse, or trackpad input.
    func hidIdleSeconds() -> TimeInterval {
        let anyEvent = CGEventType(rawValue: ~0) ?? .null
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyEvent)
    }

    var isLowPowerOrWarm: Bool {
        isLowPowerMode || thermalState == .serious
    }

    /// Recommended continuous capture cadence (seconds between Vision evaluations).
    var continuousIntervalSec: TimeInterval {
        isLowPowerOrWarm ? 3.0 : 2.0
    }

    var isThermalCritical: Bool {
        thermalState == .critical
    }

    private func installObservers() {
        let ws = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            ws.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isDisplayAsleep = true
                    self?.onGateChanged?()
                }
            }
        )
        workspaceObservers.append(
            ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isDisplayAsleep = true
                    self?.onGateChanged?()
                }
            }
        )
        workspaceObservers.append(
            ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isDisplayAsleep = false
                    self?.onGateChanged?()
                }
            }
        )
        workspaceObservers.append(
            ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isDisplayAsleep = false
                    self?.onGateChanged?()
                }
            }
        )
        workspaceObservers.append(
            ws.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isSessionResigned = true
                    self?.onGateChanged?()
                }
            }
        )
        workspaceObservers.append(
            ws.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isSessionResigned = false
                    self?.onGateChanged?()
                }
            }
        )

        let nc = NotificationCenter.default
        defaultObservers.append(
            nc.addObserver(forName: NSNotification.Name.NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
                    self?.onGateChanged?()
                }
            }
        )
        defaultObservers.append(
            nc.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.thermalState = ProcessInfo.processInfo.thermalState
                    self?.onGateChanged?()
                }
            }
        )

        let dnc = DistributedNotificationCenter.default()
        distributedObservers.append(
            dnc.addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isScreenLocked = true
                    self?.onGateChanged?()
                }
            }
        )
        distributedObservers.append(
            dnc.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isScreenLocked = false
                    self?.onGateChanged?()
                }
            }
        )
    }
}
