import AppKit
import Foundation
import ServiceManagement
import CheckYoSelfCore

/// Top-level macOS menu-bar coordinator (~13 MB lifetime footprint).
/// NEVER initializes AVCaptureSession or Vision in-process: delegates all camera checks to
/// short-lived self-exec `--probe` / `--stream` child workers so the OS kernel immediately reclaims
/// 100% of camera/CMIO/IOSurface/SceneKit/Vision RAM and drops `cameracaptured` to 0.0% CPU between checks.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    private let settings = SettingsStore()
    private let lidSensor = LidAngleSensor()
    private let externalCameraMonitor = ExternalCameraMonitor()
    private let powerGate = SystemPowerGate()
    private let probeManager = ProbeProcessManager()
    private let airPodsProvider = AirPodsPostureProvider()
    private let overlay = VisualNudgeOverlay()
    private let liveMeterPanel = LiveMeterPanel()

    private var machine: PostureStateMachine
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()

    // Dynamic menu items refreshed on open / state change
    private let statusHeaderItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let scheduleInfoItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let metricsItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let recalibrateHintItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let permissionItem = NSMenuItem(title: "Grant Camera Access in System Settings…", action: #selector(openCameraSettings), keyEquivalent: "")
    private let pauseResumeItem = NSMenuItem(title: "Pause Monitoring", action: #selector(togglePause), keyEquivalent: "p")
    private let snoozeItem = NSMenuItem(title: "Snooze for 15 Minutes", action: #selector(snooze15Minutes), keyEquivalent: "")
    private let liveTestItem = NSMenuItem(title: "Open Live Posture Meter", action: #selector(toggleLiveMeter), keyEquivalent: "t")
    private let logsItem = NSMenuItem(title: "Open Decision Traces Log", action: #selector(openLogsDrawer), keyEquivalent: "l")
    private let launchAtLoginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")

    private var schedulerTimer: Timer?
    private var menuCountdownTimer: Timer?
    private var isLiveMeterOpen: Bool = false

    private var userPaused: Bool = false
    private var snoozeUntil: Date?
    private var isPreviewingAlert: Bool = false
    private var previewGeneration: UInt64 = 0
    private var isMenuOpen: Bool = false
    private var isBurstInFlight: Bool = false
    private var burstGeneration: UInt64 = 0
    private var calibrationToastUntil: Date?
    private var calibrationStartedAt: Date?
    private var lastBurstCompletedAt: Date = .distantPast
    private var lastLidAngleDeg: Double?

    private static let idlePauseThresholdSec: TimeInterval = 45.0
    private static let liveMeterIdleCloseSec: TimeInterval = 90.0
    private static let calibrationTimeoutSec: TimeInterval = 15.0
    private static let lidClosedThresholdDeg: Double = 32.0

    override init() {
        self.machine = PostureStateMachine(
            baseline: settings.baseline,
            schedule: settings.checkSchedule,
            sensitivity: settings.sensitivity,
            holdDuration: settings.holdDuration
        )
        super.init()
        setupStatusItem()
        wireCallbacks()
        start()
    }

    func shutdown() {
        schedulerTimer?.invalidate()
        schedulerTimer = nil
        menuCountdownTimer?.invalidate()
        menuCountdownTimer = nil
        liveMeterPanel.close()
        isLiveMeterOpen = false
        externalCameraMonitor.stopListening()
        airPodsProvider.stop()
        probeManager.stopImmediatelyOnExit()
        overlay.hideImmediately()
    }

    // MARK: - Setup

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        menu.autoenablesItems = false
        buildMenu()
        statusItem.menu = menu
        refreshUI()
    }

    private func buildMenu() {
        menu.removeAllItems()

        statusHeaderItem.isEnabled = false
        menu.addItem(statusHeaderItem)

        scheduleInfoItem.isEnabled = false
        menu.addItem(scheduleInfoItem)

        metricsItem.isEnabled = false
        metricsItem.isHidden = true
        menu.addItem(metricsItem)

        recalibrateHintItem.isEnabled = false
        recalibrateHintItem.isHidden = true
        menu.addItem(recalibrateHintItem)

        permissionItem.target = self
        permissionItem.isHidden = true
        menu.addItem(permissionItem)

        menu.addItem(.separator())

        let calibrateItem = NSMenuItem(
            title: "Calibrate Upright Posture (2s)",
            action: #selector(startCalibration),
            keyEquivalent: "k"
        )
        calibrateItem.target = self
        menu.addItem(calibrateItem)

        liveTestItem.target = self
        menu.addItem(liveTestItem)

        logsItem.target = self
        menu.addItem(logsItem)

        pauseResumeItem.target = self
        menu.addItem(pauseResumeItem)

        snoozeItem.target = self
        menu.addItem(snoozeItem)

        menu.addItem(.separator())

        // Check Every submenu
        let scheduleMenu = NSMenu()
        for schedule in CheckSchedule.allCases {
            let item = NSMenuItem(title: schedule.title, action: #selector(selectCheckSchedule(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = "sched:" + schedule.rawValue
            scheduleMenu.addItem(item)
        }
        let scheduleRoot = NSMenuItem(title: "Check Every", action: nil, keyEquivalent: "")
        scheduleRoot.submenu = scheduleMenu
        menu.addItem(scheduleRoot)

        // Hold Before Alert submenu
        let holdMenu = NSMenu()
        for hold in HoldDuration.allCases {
            let item = NSMenuItem(title: hold.title, action: #selector(selectHoldDuration(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = "hold:" + hold.rawValue
            holdMenu.addItem(item)
        }
        let holdRoot = NSMenuItem(title: "Hold Before Alert", action: nil, keyEquivalent: "")
        holdRoot.submenu = holdMenu
        menu.addItem(holdRoot)

        // Visual Alert submenu
        let alertMenu = NSMenu()
        for style in AlertStyle.allCases {
            let item = NSMenuItem(title: style.title, action: #selector(selectAlertStyle(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = "alert:" + style.rawValue
            alertMenu.addItem(item)
        }
        let alertRoot = NSMenuItem(title: "Visual Alert", action: nil, keyEquivalent: "")
        alertRoot.submenu = alertMenu
        menu.addItem(alertRoot)

        // Alert Color submenu
        let colorMenu = NSMenu()
        for preset in AlertColorPreset.allCases {
            let item = NSMenuItem(title: preset.title, action: #selector(selectAlertColor(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = "color:" + preset.rawValue
            if preset != .custom, let rgb = AlertRGB.fromHex(preset.defaultHex) {
                item.image = makeColorDotImage(color: rgb.nsColor)
            }
            colorMenu.addItem(item)
        }
        let colorRoot = NSMenuItem(title: "Alert Color", action: nil, keyEquivalent: "")
        colorRoot.submenu = colorMenu
        menu.addItem(colorRoot)

        // Meter Color Tiers submenu
        let meterColorMenu = NSMenu()
        for mode in MeterColorMode.allCases {
            let item = NSMenuItem(title: mode.title, action: #selector(selectMeterColorMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = "mcolor:" + mode.rawValue
            meterColorMenu.addItem(item)
        }
        let meterColorRoot = NSMenuItem(title: "Live Meter Tiers", action: nil, keyEquivalent: "")
        meterColorRoot.submenu = meterColorMenu
        menu.addItem(meterColorRoot)

        // Sensitivity submenu
        let sensMenu = NSMenu()
        for preset in SensitivityPreset.allCases {
            let item = NSMenuItem(title: preset.title, action: #selector(selectSensitivity(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = "sens:" + preset.rawValue
            sensMenu.addItem(item)
        }
        let sensRoot = NSMenuItem(title: "Sensitivity", action: nil, keyEquivalent: "")
        sensRoot.submenu = sensMenu
        menu.addItem(sensRoot)

        let previewItem = NSMenuItem(title: "Preview Visual Alert (3s)", action: #selector(previewAlert), keyEquivalent: "")
        previewItem.target = self
        menu.addItem(previewItem)

        menu.addItem(.separator())

        launchAtLoginItem.target = self
        menu.addItem(launchAtLoginItem)

        let howItWorks = NSMenuItem(title: "How Check Yo Self Works…", action: #selector(showHowItWorks), keyEquivalent: "")
        howItWorks.target = self
        menu.addItem(howItWorks)

        let quitItem = NSMenuItem(title: "Quit Check Yo Self", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private func wireCallbacks() {
        powerGate.onGateChanged = { [weak self] in
            self?.evaluateSchedulerTick()
        }

        externalCameraMonitor.onCameraStateChanged = { [weak self] in
            self?.evaluateSchedulerTick()
        }

        airPodsProvider.onConnectionChanged = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.evaluateSchedulerTick()
            }
        }

        airPodsProvider.onSample = { [weak self] sample in
            Task { @MainActor [weak self] in
                self?.handleAirPodsSample(sample)
            }
        }

        liveMeterPanel.onClose = { [weak self] in
            self?.closeLiveMeter()
        }

        liveMeterPanel.onCalibrate = { [weak self] in
            self?.beginCalibrationFlow(keepLiveMeterOpen: true)
        }

        liveMeterPanel.onDrawerChanged = { [weak self] drawer in
            guard let self else { return }
            self.settings.liveMeterDrawer = drawer
            self.syncLiveMeterPanel()
        }

        liveMeterPanel.onClearTraces = { [weak self] in
            guard let self else { return }
            self.machine.clearDecisionTraces()
            self.syncLiveMeterPanel()
        }

        liveMeterPanel.onAlertStyleChanged = { [weak self] style in
            guard let self else { return }
            self.settings.alertStyle = style
            self.refreshActiveAlertOrPreview()
            self.syncLiveMeterPanel()
            self.refreshUI()
        }

        liveMeterPanel.onAppearanceChanged = { [weak self] appearance in
            guard let self else { return }
            self.settings.alertAppearance = appearance
            self.refreshActiveAlertOrPreview()
            self.syncLiveMeterPanel()
            self.refreshUI()
        }

        liveMeterPanel.onSensitivityChanged = { [weak self] preset in
            guard let self else { return }
            self.settings.sensitivity = preset
            self.machine.sensitivity = preset
            self.syncLiveMeterPanel()
            self.refreshUI()
        }

        liveMeterPanel.onHoldDurationChanged = { [weak self] hold in
            guard let self else { return }
            self.settings.holdDuration = hold
            self.machine.holdDuration = hold
            self.syncLiveMeterPanel()
            self.refreshUI()
        }

        liveMeterPanel.onPreviewAlert = { [weak self] in
            self?.previewAlert()
        }
    }

    private func start() {
        externalCameraMonitor.startListening()

        // 2s coalesced heartbeat keeps Smart Pulse punctual with minimal background wakeups.
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.evaluateSchedulerTick()
            }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        self.schedulerTimer = timer

        evaluateSchedulerTick()
    }

    // MARK: - Core Scheduling Loop

    private func currentBurstIntervalSec() -> TimeInterval {
        settings.checkSchedule.burstIntervalSeconds(
            hidIdleSec: powerGate.hidIdleSeconds(),
            lowPowerOrWarm: powerGate.isLowPowerOrWarm
        )
    }

    private func evaluateSchedulerTick() {
        if let until = snoozeUntil, Date() >= until {
            snoozeUntil = nil
        }

        // Safety guard: bound calibration to 15s so walking away mid-calibration never leaves the camera open.
        if case .calibrating = machine.state,
           let started = calibrationStartedAt,
           Date().timeIntervalSince(started) >= Self.calibrationTimeoutSec {
            calibrationStartedAt = nil
            machine.cancelCalibration(for: settings.checkSchedule, reason: "Calibration timed out (15s)")
            if settings.checkSchedule.isPulsedCamera && !isLiveMeterOpen {
                probeManager.stop()
            }
            overlay.hide()
            refreshUI()
        }

        // Safety guard: auto-close Live Meter if user steps away >90s so the live stream never burns battery unattended.
        if isLiveMeterOpen && powerGate.hidIdleSeconds() >= Self.liveMeterIdleCloseSec {
            closeLiveMeter(resumeMonitoring: false)
        }

        if let pauseReason = activeGatePauseReason() {
            if isLiveMeterOpen { closeLiveMeter(resumeMonitoring: false) }
            stopAllSensors()
            if machine.state != .paused(pauseReason) {
                machine.setPaused(pauseReason, for: settings.checkSchedule)
            }
            if !isPreviewingAlert {
                overlay.hide()
            }
            refreshUI()
            return
        }

        if case .paused = machine.state {
            machine.setPaused(nil, for: settings.checkSchedule)
        }
        machine.reconcileSchedule(settings.checkSchedule)

        switch settings.checkSchedule {
        case .airPodsOnly:
            invalidateBurstInFlight()
            probeManager.stop()
            airPodsProvider.start()
            if !airPodsProvider.isConnected {
                machine.setPaused(.waitingForAirPods, for: .airPodsOnly)
                if !isPreviewingAlert { overlay.hide() }
            }
            refreshUI()

        case .continuous, .smartPulse, .every5s, .every10s, .every15s, .every20s:
            airPodsProvider.stop()

            let auth = CaptureController.authorizationStatus()
            if auth == .denied || auth == .restricted {
                probeManager.stop()
                machine.setPaused(.waitingForPermission, for: settings.checkSchedule)
                syncOverlayWithState(machine.state)
                refreshUI()
                return
            }

            if machine.state == .uncalibrated {
                probeManager.stop()
                syncOverlayWithState(machine.state)
                refreshUI()
                return
            }

            if auth == .notDetermined {
                CaptureController.requestAccessIfNeeded { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.evaluateSchedulerTick()
                    }
                }
                return
            }

            if isLiveMeterOpen || machine.state.wantsFastTracking {
                invalidateBurstInFlight()
                startWorkerStream(intervalSec: 0.42)
            } else if settings.checkSchedule == .continuous {
                invalidateBurstInFlight()
                startWorkerStream(intervalSec: powerGate.continuousIntervalSec)
            } else {
                // Pulsed schedules: ensure no persistent worker is alive while `.good` (0 MB camera RAM, 0% cameracaptured!)
                if probeManager.isStreaming {
                    probeManager.stop()
                }
                let interval = currentBurstIntervalSec()
                let elapsed = Date().timeIntervalSince(lastBurstCompletedAt)
                if !isBurstInFlight && elapsed >= interval {
                    triggerEphemeralProbe()
                }
            }
            refreshUI()
        }
    }

    private func startWorkerStream(intervalSec: TimeInterval) {
        probeManager.startStreaming(intervalSec: intervalSec) { [weak self] event in
            self?.handleProbeEvent(event, isBurst: false)
        }
    }

    private func invalidateBurstInFlight() {
        burstGeneration &+= 1
        isBurstInFlight = false
    }

    private func triggerEphemeralProbe() {
        if !probeManager.isActiveOrRecentlyStopped && externalCameraMonitor.isAnyCameraRunningSomewhere() {
            machine.setPaused(.cameraInUse, for: settings.checkSchedule)
            refreshUI()
            return
        }

        burstGeneration &+= 1
        let gen = burstGeneration
        isBurstInFlight = true
        refreshUI()

        probeManager.runSingleProbe(timeoutSec: 2.4) { [weak self] event in
            guard let self, self.burstGeneration == gen else { return }
            self.isBurstInFlight = false
            self.lastBurstCompletedAt = Date()

            if let event {
                self.handleProbeEvent(event, isBurst: true)
            } else {
                self.handleMissingFace()
            }

            if self.machine.state.wantsFastTracking {
                self.evaluateSchedulerTick()
            } else {
                self.refreshUI()
            }
        }
    }

    private func activeGatePauseReason() -> PauseReason? {
        if userPaused { return .userPaused }
        if let until = snoozeUntil, Date() < until { return .snoozed(until: until) }
        if powerGate.isScreenUnavailable { return .screenLocked }
        if powerGate.isThermalCritical { return .thermalCritical }

        if let lid = lidSensor.readAngleDegrees() {
            lastLidAngleDeg = lid
            if lid < Self.lidClosedThresholdDeg {
                return .lidClosed
            }
        }

        // Enforce camera-in-use gate EVEN during calibration so we yield cleanly to Zoom/FaceTime.
        if settings.checkSchedule.usesCamera {
            if !probeManager.isActiveOrRecentlyStopped && externalCameraMonitor.isAnyCameraRunningSomewhere() {
                return .cameraInUse
            }
        }

        if case .calibrating = machine.state { return nil }

        // Allow longer hands-off tuning while the Live Posture Meter is explicitly open (90s auto-close handled above).
        if !isLiveMeterOpen && powerGate.hidIdleSeconds() >= Self.idlePauseThresholdSec {
            return .idle
        }

        return nil
    }

    private func stopAllSensors() {
        invalidateBurstInFlight()
        probeManager.stop()
        airPodsProvider.stop()
    }

    // MARK: - Event Handling

    private func handleProbeEvent(_ event: ProbeWireEvent, isBurst: Bool) {
        switch event.kind {
        case .sample:
            let lidAngle = lidSensor.readAngleDegrees()
            if let lidAngle { lastLidAngleDeg = lidAngle }
            if let sample = event.toVisionSample(lidAngleDeg: lidAngle) {
                handleVisionSample(sample, isBurst: isBurst)
            }
        case .noFace:
            handleMissingFace()
        case .error:
            let msg = event.message ?? "unknown"
            if msg == "camera_in_use" {
                if isLiveMeterOpen { closeLiveMeter(resumeMonitoring: false) }
                stopAllSensors()
                machine.setPaused(.cameraInUse, for: settings.checkSchedule)
                overlay.hide()
                refreshUI()
            } else {
                machine.recordExternalTrace(tag: "ERR", tier: .warning, message: "Camera worker error: \(msg)")
                probeManager.stop()
                if case .calibrating = machine.state {
                    calibrationStartedAt = nil
                    machine.cancelCalibration(for: settings.checkSchedule, reason: "Camera unavailable")
                    overlay.hide()
                }
                refreshUI()
            }
        }
    }

    private func handleVisionSample(_ sample: VisionSample, isBurst: Bool) {
        let previousState = machine.state
        let newState = machine.ingest(vision: sample, isBurstSample: isBurst)

        if case .calibrating = previousState, newState == .good {
            calibrationStartedAt = nil
            settings.baseline = machine.baseline
            if !isLiveMeterOpen {
                showTimedCalibrationSuccess(message: "Calibrated! Sit back and relax ✓")
            }
            if settings.checkSchedule.isPulsedCamera && !isLiveMeterOpen {
                lastBurstCompletedAt = Date()
                probeManager.stop()
            }
        } else if case .calibrating(let collected, let needed) = newState, !isLiveMeterOpen {
            overlay.showCalibrationPill(
                message: "Sit upright & look at screen… (\(collected)/\(needed))",
                appearance: settings.alertAppearance
            )
        }

        syncOverlayWithState(newState)

        // Immediately release `--stream` worker the moment posture returns to `.good` in pulsed mode!
        if settings.checkSchedule.isPulsedCamera && !isLiveMeterOpen {
            if previousState.wantsFastTracking != newState.wantsFastTracking {
                if newState.wantsFastTracking {
                    startWorkerStream(intervalSec: 0.45)
                } else {
                    lastBurstCompletedAt = Date()
                    probeManager.stop()
                }
            }
        }

        refreshUI()
    }

    private func handleMissingFace() {
        let previousState = machine.state
        let active = powerGate.hidIdleSeconds() < 10.0
        let newState = machine.ingestMissingFace(at: Date(), userActivelyWorking: active)
        syncOverlayWithState(newState)
        if settings.checkSchedule.isPulsedCamera && !isLiveMeterOpen && previousState.wantsFastTracking != newState.wantsFastTracking {
            if newState.wantsFastTracking {
                startWorkerStream(intervalSec: 0.45)
            } else {
                lastBurstCompletedAt = Date()
                probeManager.stop()
            }
        }
        refreshUI()
    }

    private func handleAirPodsSample(_ sample: HeadphoneSample) {
        guard settings.checkSchedule == .airPodsOnly else { return }
        let previousState = machine.state
        let newState = machine.ingest(headphone: sample)

        if case .calibrating = previousState, newState == .good {
            calibrationStartedAt = nil
            settings.baseline = machine.baseline
            if !isLiveMeterOpen {
                showTimedCalibrationSuccess(message: "AirPods calibrated ✓")
            }
        } else if case .calibrating(let collected, let needed) = newState, !isLiveMeterOpen {
            overlay.showCalibrationPill(
                message: "Sit tall wearing AirPods… (\(collected)/\(needed))",
                appearance: settings.alertAppearance
            )
        }

        syncOverlayWithState(newState)
        refreshUI()
    }

    private func showTimedCalibrationSuccess(message: String) {
        let hideAt = Date().addingTimeInterval(1.4)
        calibrationToastUntil = hideAt
        overlay.showCalibrationPill(message: message, appearance: settings.alertAppearance)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.45) { [weak self] in
            guard let self else { return }
            if let until = self.calibrationToastUntil, Date() >= until {
                self.calibrationToastUntil = nil
                self.syncOverlayWithState(self.machine.state)
            }
        }
    }

    private func makeLiveMeterConfig() -> LiveMeterConfig {
        LiveMeterConfig(
            state: machine.state,
            metrics: machine.latestMetrics,
            traces: machine.decisionTraces,
            scheduleLabel: settings.checkSchedule.shortLabel,
            alertStyle: settings.alertStyle,
            appearance: settings.alertAppearance,
            sensitivity: settings.sensitivity,
            holdDuration: settings.holdDuration,
            activeDrawer: settings.liveMeterDrawer
        )
    }

    private func syncLiveMeterPanel() {
        guard isLiveMeterOpen else { return }
        liveMeterPanel.update(config: makeLiveMeterConfig())
    }

    private func refreshActiveAlertOrPreview() {
        if isPreviewingAlert {
            let previewStyle = (settings.alertStyle == .menuBarOnly) ? .neonFrame : settings.alertStyle
            overlay.showAlert(
                style: previewStyle,
                appearance: settings.alertAppearance,
                issue: .tooClose,
                severity: 0.78
            )
            schedulePreviewAutoHide(seconds: 3.0)
        } else {
            syncOverlayWithState(machine.state)
        }
    }

    private func syncOverlayWithState(_ state: PostureState) {
        if isLiveMeterOpen {
            syncLiveMeterPanel()
        }

        guard !isPreviewingAlert else { return }
        if let until = calibrationToastUntil, Date() < until, !state.isAlerting {
            return
        }
        switch state {
        case .alerting(let issue, let severity):
            calibrationToastUntil = nil
            overlay.showAlert(
                style: settings.alertStyle,
                appearance: settings.alertAppearance,
                issue: issue,
                severity: severity
            )
        case .calibrating:
            break
        default:
            overlay.hide()
        }
    }

    // MARK: - Floating Live Posture Meter (Stay-Open Until Closed)

    private func openLiveMeter(openColorPickerAfter: Bool = false) {
        userPaused = false
        snoozeUntil = nil
        isPreviewingAlert = false

        if settings.checkSchedule.usesCamera {
            CaptureController.requestAccessIfNeeded { [weak self] granted in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    guard granted else {
                        self.machine.setPaused(.waitingForPermission, for: self.settings.checkSchedule)
                        self.refreshUI()
                        return
                    }
                    self.presentLiveMeterPanel(openColorPickerAfter: openColorPickerAfter)
                }
            }
        } else {
            presentLiveMeterPanel(openColorPickerAfter: openColorPickerAfter)
        }
    }

    private func presentLiveMeterPanel(openColorPickerAfter: Bool = false) {
        if machine.state == .uncalibrated {
            beginCalibrationFlow(keepLiveMeterOpen: true, openColorPickerAfter: openColorPickerAfter)
            return
        }
        isLiveMeterOpen = true
        liveMeterPanel.show(config: makeLiveMeterConfig())
        if openColorPickerAfter {
            liveMeterPanel.openColorPicker(currentAppearance: settings.alertAppearance)
        }
        evaluateSchedulerTick()
        refreshUI()
    }

    private func closeLiveMeter(resumeMonitoring: Bool = true) {
        isLiveMeterOpen = false
        liveMeterPanel.close()

        // If the user closed (or auto-closed) the meter mid-calibration, cancel calibration cleanly
        // so `--stream` is never left running unattended.
        if case .calibrating = machine.state {
            calibrationStartedAt = nil
            machine.cancelCalibration(for: settings.checkSchedule, reason: "Calibration canceled")
        }

        guard resumeMonitoring else {
            probeManager.stop()
            syncOverlayWithState(machine.state)
            refreshUI()
            return
        }

        if settings.checkSchedule.isPulsedCamera && !machine.state.wantsFastTracking {
            lastBurstCompletedAt = Date()
            probeManager.stop()
        } else if settings.checkSchedule == .continuous && !machine.state.wantsFastTracking {
            startWorkerStream(intervalSec: powerGate.continuousIntervalSec)
        }
        syncOverlayWithState(machine.state)
        refreshUI()
    }

    // MARK: - Menu & Status Bar UI

    private func refreshUI() {
        updateStatusBarIcon()

        statusHeaderItem.title = statusDotPrefix(for: machine.state) + machine.state.plainEnglishStatus
        scheduleInfoItem.title = "  " + buildScheduleSummaryLine()

        if snoozeUntil != nil {
            pauseResumeItem.title = "Resume Monitoring (Cancel Snooze)"
        } else {
            pauseResumeItem.title = userPaused ? "Resume Monitoring" : "Pause Monitoring"
        }

        liveTestItem.title = isLiveMeterOpen ? "Close Live Posture Meter" : "Open Live Posture Meter"
        refreshLaunchAtLoginItem()

        let needsPermission = (machine.state == .paused(.waitingForPermission))
        permissionItem.isHidden = !needsPermission

        if let m = machine.latestMetrics {
            let leanSign = m.distanceChangePercent >= 0 ? "+" : ""
            var parts: [String] = [
                String(format: "Lean %@%.0f%%", leanSign, m.distanceChangePercent),
                String(format: "Duck %.0f%%", m.verticalDrop * 100.0),
                String(format: "Tilt %+.0f°", m.pitchDeltaDeg)
            ]
            if let lid = m.lidAngleDeg ?? lastLidAngleDeg {
                parts.append(String(format: "Lid %.0f°", lid))
            }
            if settings.checkSchedule.usesCamera {
                parts.append(String(format: "ANE %.1f ms", m.inferenceMs))
            }
            metricsItem.title = "  " + parts.joined(separator: " · ")
            metricsItem.isHidden = false

            if m.suggestRecalibration {
                recalibrateHintItem.title = "  Tip: Screen angle shifted >22° — click Calibrate"
                recalibrateHintItem.isHidden = false
            } else {
                recalibrateHintItem.isHidden = true
            }
        } else {
            metricsItem.isHidden = true
            recalibrateHintItem.isHidden = true
        }

        updateSubmenuCheckmarks()
    }

    private func buildScheduleSummaryLine() -> String {
        let holdStr = String(format: "%.1fs", settings.holdDuration.seconds)
        switch settings.checkSchedule {
        case .airPodsOnly:
            return "AirPods IMU (0% camera) · Hold \(holdStr)"
        case .continuous:
            let sec = Int(round(powerGate.continuousIntervalSec))
            return "Continuous: every \(sec)s (high camera CPU) · Hold \(holdStr)"
        case .smartPulse, .every5s, .every10s, .every15s, .every20s:
            let interval = currentBurstIntervalSec()
            let intSec = Int(round(interval))
            let modeLabel: String
            if settings.checkSchedule == .smartPulse {
                let phase = powerGate.hidIdleSeconds() < 12.0 ? "active" : "reading"
                modeLabel = "Smart (\(intSec)s \(phase))"
            } else {
                modeLabel = "Every \(intSec)s"
            }

            if case .paused = machine.state {
                return "\(modeLabel) · Hold \(holdStr)"
            }
            if machine.state == .uncalibrated {
                return "\(modeLabel) · Hold \(holdStr) · Waiting to calibrate"
            }
            if isLiveMeterOpen {
                return "Live Meter open (click × to stop) · Hold \(holdStr)"
            }
            if machine.state.wantsFastTracking {
                return "\(modeLabel) · Checking live (2 Hz) · Hold \(holdStr)"
            }
            let elapsed = Date().timeIntervalSince(lastBurstCompletedAt)
            let remaining = max(0, Int(ceil(interval - elapsed)))
            let nextText = isBurstInFlight ? "Checking now…" : "Next in \(remaining)s"
            return "\(modeLabel) · Hold \(holdStr) · \(nextText)"
        }
    }

    private func updateStatusBarIcon() {
        guard let button = statusItem.button else { return }

        let symbolName: String
        let titleSuffix: String
        switch machine.state {
        case .alerting(let issue, _):
            symbolName = "exclamationmark.triangle.fill"
            titleSuffix = (settings.alertStyle == .menuBarOnly) ? " \(issue.shortTag)" : ""
        case .calibrating:
            symbolName = "viewfinder"
            titleSuffix = " Calibrating"
        case .uncalibrated:
            symbolName = "person.crop.circle.badge.questionmark"
            titleSuffix = ""
        case .paused:
            symbolName = "pause.circle"
            titleSuffix = ""
        case .good, .confirming:
            symbolName = "figure.seated.side.right"
            titleSuffix = ""
        }

        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Check Yo Self Posture")
            ?? NSImage(systemSymbolName: "eye", accessibilityDescription: "Check Yo Self Posture")
        image?.isTemplate = !machine.state.isAlerting

        button.contentTintColor = machine.state.isAlerting ? settings.alertAppearance.resolvedRGB.nsColor : nil
        button.image = image
        button.title = titleSuffix
        button.toolTip = "Check Yo Self — \(machine.state.plainEnglishStatus)"
    }

    private func statusDotPrefix(for state: PostureState) -> String {
        switch state {
        case .good: "● "
        case .alerting: "▲ "
        case .confirming, .calibrating: "◐ "
        case .paused, .uncalibrated: "○ "
        }
    }

    private func updateSubmenuCheckmarks() {
        let activeTokens: Set<String> = [
            "sched:" + settings.checkSchedule.rawValue,
            "hold:" + settings.holdDuration.rawValue,
            "alert:" + settings.alertStyle.rawValue,
            "color:" + settings.alertAppearance.preset.rawValue,
            "mcolor:" + settings.alertAppearance.meterColorMode.rawValue,
            "sens:" + settings.sensitivity.rawValue
        ]
        for item in menu.items {
            guard let sub = item.submenu else { continue }
            for child in sub.items {
                guard let token = child.representedObject as? String else { continue }
                child.state = activeTokens.contains(token) ? .on : .off
            }
        }
    }

    private func makeColorDotImage(color: NSColor) -> NSImage {
        let size = NSSize(width: 12, height: 12)
        let img = NSImage(size: size)
        img.lockFocus()
        let rect = NSRect(x: 1, y: 1, width: 10, height: 10)
        color.setFill()
        NSBezierPath(ovalIn: rect).fill()
        NSColor.labelColor.withAlphaComponent(0.22).setStroke()
        let border = NSBezierPath(ovalIn: rect)
        border.lineWidth = 0.8
        border.stroke()
        img.unlockFocus()
        img.isTemplate = false
        return img
    }

    func menuWillOpen(_ menu: NSMenu) {
        isMenuOpen = true
        refreshUI()
        menuCountdownTimer?.invalidate()
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshUI()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        menuCountdownTimer = t
    }

    func menuDidClose(_ menu: NSMenu) {
        isMenuOpen = false
        menuCountdownTimer?.invalidate()
        menuCountdownTimer = nil
    }

    // MARK: - User Actions

    @objc private func startCalibration() {
        beginCalibrationFlow(keepLiveMeterOpen: isLiveMeterOpen, openColorPickerAfter: false)
    }

    private func beginCalibrationFlow(keepLiveMeterOpen: Bool, openColorPickerAfter: Bool = false) {
        if !keepLiveMeterOpen && isLiveMeterOpen {
            closeLiveMeter()
        }
        userPaused = false
        snoozeUntil = nil
        isPreviewingAlert = false

        if settings.checkSchedule.usesCamera {
            CaptureController.requestAccessIfNeeded { [weak self] granted in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    guard granted else {
                        self.machine.setPaused(.waitingForPermission, for: self.settings.checkSchedule)
                        self.refreshUI()
                        return
                    }
                    self.calibrationStartedAt = Date()
                    self.machine.beginCalibration()
                    if keepLiveMeterOpen {
                        self.isLiveMeterOpen = true
                        self.liveMeterPanel.show(config: self.makeLiveMeterConfig())
                        if openColorPickerAfter {
                            self.liveMeterPanel.openColorPicker(currentAppearance: self.settings.alertAppearance)
                        }
                    } else {
                        self.overlay.showCalibrationPill(
                            message: "Sit upright & look at screen… (0/4)",
                            appearance: self.settings.alertAppearance
                        )
                    }
                    self.evaluateSchedulerTick()
                }
            }
        } else {
            calibrationStartedAt = Date()
            machine.beginCalibration()
            if keepLiveMeterOpen {
                isLiveMeterOpen = true
                liveMeterPanel.show(config: makeLiveMeterConfig())
                if openColorPickerAfter {
                    liveMeterPanel.openColorPicker(currentAppearance: settings.alertAppearance)
                }
            } else {
                overlay.showCalibrationPill(
                    message: "Sit tall wearing AirPods… (0/4)",
                    appearance: settings.alertAppearance
                )
            }
            evaluateSchedulerTick()
        }
    }

    @objc private func toggleLiveMeter() {
        if isLiveMeterOpen {
            closeLiveMeter()
        } else {
            openLiveMeter()
        }
    }

    @objc private func openLogsDrawer() {
        settings.liveMeterDrawer = .logs
        if isLiveMeterOpen {
            syncLiveMeterPanel()
        } else {
            openLiveMeter()
        }
    }

    @objc private func togglePause() {
        if snoozeUntil != nil {
            snoozeUntil = nil
            userPaused = false
        } else {
            userPaused.toggle()
        }
        evaluateSchedulerTick()
    }

    @objc private func snooze15Minutes() {
        userPaused = false
        snoozeUntil = Date().addingTimeInterval(15 * 60)
        evaluateSchedulerTick()
    }

    @objc private func selectCheckSchedule(_ sender: NSMenuItem) {
        guard let token = sender.representedObject as? String,
              token.hasPrefix("sched:"),
              let schedule = CheckSchedule(rawValue: String(token.dropFirst(6))) else { return }
        settings.checkSchedule = schedule
        lastBurstCompletedAt = .distantPast
        evaluateSchedulerTick()
    }

    @objc private func selectHoldDuration(_ sender: NSMenuItem) {
        guard let token = sender.representedObject as? String,
              token.hasPrefix("hold:"),
              let hold = HoldDuration(rawValue: String(token.dropFirst(5))) else { return }
        settings.holdDuration = hold
        machine.holdDuration = hold
        syncOverlayWithState(machine.state)
        refreshUI()
    }

    @objc private func selectAlertStyle(_ sender: NSMenuItem) {
        guard let token = sender.representedObject as? String,
              token.hasPrefix("alert:"),
              let style = AlertStyle(rawValue: String(token.dropFirst(6))) else { return }
        settings.alertStyle = style
        refreshActiveAlertOrPreview()
        syncLiveMeterPanel()
        refreshUI()
    }

    @objc private func selectAlertColor(_ sender: NSMenuItem) {
        guard let token = sender.representedObject as? String,
              token.hasPrefix("color:"),
              let preset = AlertColorPreset(rawValue: String(token.dropFirst(6))) else { return }
        if preset == .custom {
            settings.liveMeterDrawer = .tune
            if isLiveMeterOpen {
                syncLiveMeterPanel()
                liveMeterPanel.openColorPicker(currentAppearance: settings.alertAppearance)
            } else {
                openLiveMeter(openColorPickerAfter: true)
            }
        } else {
            var next = settings.alertAppearance
            next.preset = preset
            settings.alertAppearance = next
            refreshActiveAlertOrPreview()
            syncLiveMeterPanel()
            refreshUI()
        }
    }

    @objc private func selectMeterColorMode(_ sender: NSMenuItem) {
        guard let token = sender.representedObject as? String,
              token.hasPrefix("mcolor:"),
              let mode = MeterColorMode(rawValue: String(token.dropFirst(7))) else { return }
        var next = settings.alertAppearance
        next.meterColorMode = mode
        settings.alertAppearance = next
        syncLiveMeterPanel()
        refreshUI()
    }

    @objc private func selectSensitivity(_ sender: NSMenuItem) {
        guard let token = sender.representedObject as? String,
              token.hasPrefix("sens:"),
              let preset = SensitivityPreset(rawValue: String(token.dropFirst(5))) else { return }
        settings.sensitivity = preset
        machine.sensitivity = preset
        syncOverlayWithState(machine.state)
        refreshUI()
    }

    @objc private func previewAlert() {
        isPreviewingAlert = true
        let previewStyle = (settings.alertStyle == .menuBarOnly) ? .neonFrame : settings.alertStyle
        overlay.showAlert(
            style: previewStyle,
            appearance: settings.alertAppearance,
            issue: .tooClose,
            severity: 0.78
        )
        schedulePreviewAutoHide(seconds: 3.0)
    }

    private func schedulePreviewAutoHide(seconds: TimeInterval) {
        previewGeneration &+= 1
        let gen = previewGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.previewGeneration == gen else { return }
            self.isPreviewingAlert = false
            self.syncOverlayWithState(self.machine.state)
        }
    }

    private func refreshLaunchAtLoginItem() {
        switch SMAppService.mainApp.status {
        case .enabled:
            launchAtLoginItem.title = "Launch at Login"
            launchAtLoginItem.state = .on
        case .requiresApproval:
            launchAtLoginItem.title = "Launch at Login (Approve in Settings…)"
            launchAtLoginItem.state = .mixed
        default:
            launchAtLoginItem.title = "Launch at Login"
            launchAtLoginItem.state = .off
        }
    }

    @objc private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled:
                try service.unregister()
            case .requiresApproval:
                SMAppService.openSystemSettingsLoginItems()
            default:
                try service.register()
                if service.status == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                }
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Could Not Update Launch at Login"
            alert.informativeText = "Make sure check-yo-self.app is running from /Applications.\n\nDetails: \(error.localizedDescription)"
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Open Login Items Settings")
            alert.addButton(withTitle: "OK")
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn {
                SMAppService.openSystemSettingsLoginItems()
            }
        }
        refreshLaunchAtLoginItem()
    }

    @objc private func openCameraSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func showHowItWorks() {
        let alert = NSAlert()
        alert.messageText = "How Check Yo Self Works"
        alert.informativeText = """
        1. Sit comfortably upright and click "Calibrate Upright Posture (2s)".

        2. In Smart Pulse mode (default), Check Yo Self stays at ~13 MB RAM and 0% camera CPU—spawning a tiny 0.5-second check every 8 seconds while you're actively working (18 seconds while reading), then exiting so macOS frees 100% of camera memory immediately.

        3. Click "Open Live Posture Meter" anytime for a tiny draggable corner card with live Lean-In and Duck/Slouch bars, 1-click Recalibrate, and × Close (auto-closes after 90s away).

        4. Everything runs 100% locally on Apple's Neural Engine. No images are ever saved or sent anywhere.
        """
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Got It")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    @objc private func quitApp() {
        shutdown()
        NSApp.terminate(nil)
    }
}
