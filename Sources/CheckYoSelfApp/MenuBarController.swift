import AppKit
import AVFoundation
import Darwin
import Foundation
import ServiceManagement
import CheckYoSelfCore
import CheckYoSelfRuntime

/// Top-level macOS menu-bar coordinator.
/// Delegates camera capture & Vision inference to short-lived self-exec `--probe` / `--stream`
/// child workers so the OS kernel reclaims worker camera/Vision memory on exit.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    private let settings = SettingsStore()
    private let lidSensor = LidAngleSensor()
    private let externalCameraMonitor = ExternalCameraMonitor()
    private let powerGate = SystemPowerGate()
    private let probeManager = ProbeProcessManager()
    private let overlay = VisualNudgeOverlay()
    private let liveMeterPanel = LiveMeterPanel()

    private let tooCloseGuard = TooCloseConflictGuard(
        isRunning: {
            !NSRunningApplication.runningApplications(withBundleIdentifier: TooCloseConflictGuard.legacyBundleIdentifier).isEmpty
        },
        isInstalled: {
            FileManager.default.fileExists(atPath: TooCloseConflictGuard.legacyAppPath)
        }
    )

    private var machine: PostureStateMachine
    private var circuitBreaker = WorkerRetryCircuitBreaker()
    private var callYield = CallYieldCoordinator(clearDebounceSec: 2.0)
    private var permissionTraceLimiter = PermissionTraceRateLimiter(minIntervalSec: 60.0)

    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var welcomePopover: NSPopover?

    // Dynamic menu items refreshed on open / state change
    private let statusHeaderItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let scheduleInfoItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let metricsItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let recalibrateHintItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let permissionItem = NSMenuItem(title: "Grant Camera Access in System Settings…", action: #selector(openCameraSettings), keyEquivalent: "")
    private let retryCameraItem = NSMenuItem(title: "Retry Camera", action: #selector(retryCameraAfterCircuitBreaker), keyEquivalent: "")
    private let tooCloseGuideItem = NSMenuItem(title: "Resolve TooClose Conflict…", action: #selector(showTooCloseConflictGuide), keyEquivalent: "")
    private let pauseResumeItem = NSMenuItem(title: "Pause Monitoring", action: #selector(togglePause), keyEquivalent: "p")
    private let snoozeItem = NSMenuItem(title: "Snooze for 15 Minutes", action: #selector(snooze15Minutes), keyEquivalent: "")
    private let liveTestItem = NSMenuItem(title: "Open Live Posture Meter", action: #selector(toggleLiveMeter), keyEquivalent: "t")
    private let logsItem = NSMenuItem(title: "Open Decision Traces Log", action: #selector(openLogsDrawer), keyEquivalent: "l")
    private let resetCalibrationItem = NSMenuItem(title: "Reset Calibration…", action: #selector(resetCalibration), keyEquivalent: "")
    private let launchAtLoginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")

    private var schedulerTimer: Timer?
    private var currentTimerInterval: TimeInterval = 0
    private var menuCountdownTimer: Timer?
    private var isLiveMeterOpen: Bool = false
    private var isLiveMeterStreaming: Bool = false

    private var userPaused: Bool = false
    private var snoozeUntil: Date?
    private var isPreviewingAlert: Bool = false
    private var isPreviewingMenuBarOnly: Bool = false
    private var previewGeneration: UInt64 = 0
    private var isMenuOpen: Bool = false
    private var isBurstInFlight: Bool = false
    private var burstGeneration: UInt64 = 0
    private var isPermissionRequestInFlight: Bool = false
    private var didShowTooCloseConflictDialog: Bool = false
    private var didShowLegacyAirPodsNotice: Bool = false
    private var calibrationYawRejectCount: Int = 0
    private var calibrationToastUntil: Date?
    private var calibrationStartedMono: TimeInterval?
    private var lastBurstCompletedMono: TimeInterval = -10_000
    private var lastLidAngleDeg: Double?

    private nonisolated(unsafe) var activateObserver: NSObjectProtocol?

    private static let idlePauseThresholdSec: TimeInterval = 45.0
    private static let liveMeterIdleCloseSec: TimeInterval = 90.0
    private static let calibrationTimeoutSec: TimeInterval = 15.0

    override init() {
        let initialSchedule = settings.checkSchedule
        let containment = LegacyAirPodsContainment.evaluate(schedule: initialSchedule)

        self.machine = PostureStateMachine(
            baseline: settings.baseline,
            schedule: initialSchedule,
            sensitivity: settings.sensitivity,
            holdDuration: settings.holdDuration
        )
        super.init()

        if containment.isContained {
            self.userPaused = true
            self.machine.setPaused(.legacyAirPodsUnavailable, for: initialSchedule)
            if let notice = containment.noticeMessage {
                self.machine.recordExternalTrace(tag: "GATE", tier: .warning, message: notice)
            }
            AppLogger.lifecycle.info("Contained legacy airPodsOnly default in paused state with zero camera activation.")
        }

        // Recover Center Stage out-of-process if a previous worker was SIGKILLed mid-capture.
        probeManager.runCenterStageRecoveryIfNeeded()

        setupStatusItem()
        wireCallbacks()
        installActivateExistingObserver()
        start()
        presentWelcomePopoverIfNeeded()
    }

    deinit {
        if let obs = activateObserver {
            DistributedNotificationCenter.default().removeObserver(obs)
        }
    }

    func shutdown() {
        welcomePopover?.close()
        welcomePopover = nil
        schedulerTimer?.invalidate()
        schedulerTimer = nil
        currentTimerInterval = 0
        menuCountdownTimer?.invalidate()
        menuCountdownTimer = nil
        liveMeterPanel.close()
        isLiveMeterOpen = false
        isLiveMeterStreaming = false
        externalCameraMonitor.stopListening()
        probeManager.stopImmediatelyOnExit()
        overlay.hideImmediately()
        if let obs = activateObserver {
            DistributedNotificationCenter.default().removeObserver(obs)
            activateObserver = nil
        }
    }

    private func monotonicNow() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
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

        retryCameraItem.target = self
        retryCameraItem.isHidden = true
        menu.addItem(retryCameraItem)

        tooCloseGuideItem.target = self
        tooCloseGuideItem.isHidden = true
        menu.addItem(tooCloseGuideItem)

        menu.addItem(.separator())

        let calibrateItem = NSMenuItem(
            title: "Calibrate Upright Posture (2s)",
            action: #selector(startCalibration),
            keyEquivalent: "k"
        )
        calibrateItem.target = self
        menu.addItem(calibrateItem)

        resetCalibrationItem.target = self
        menu.addItem(resetCalibrationItem)

        liveTestItem.target = self
        menu.addItem(liveTestItem)

        logsItem.target = self
        menu.addItem(logsItem)

        let copyDiagItem = NSMenuItem(title: "Copy Diagnostics", action: #selector(copyDiagnosticsToPasteboard), keyEquivalent: "")
        copyDiagItem.target = self
        menu.addItem(copyDiagItem)

        pauseResumeItem.target = self
        menu.addItem(pauseResumeItem)

        snoozeItem.target = self
        menu.addItem(snoozeItem)

        menu.addItem(.separator())

        // Check Every submenu (strictly pilotCases — excludes AirPods Only per DEC-003 / IMP-009)
        let scheduleMenu = NSMenu()
        for schedule in CheckSchedule.pilotCases {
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

        liveMeterPanel.initialOrigin = settings.liveMeterOrigin
        liveMeterPanel.onOriginChanged = { [weak self] origin in
            self?.settings.liveMeterOrigin = origin
        }

        liveMeterPanel.onClose = { [weak self] in
            self?.closeLiveMeter()
        }

        liveMeterPanel.onStartLiveMeter = { [weak self] in
            self?.enableLiveMeterStreaming()
        }

        liveMeterPanel.onCalibrate = { [weak self] in
            self?.beginCalibrationFlow(keepLiveMeterOpen: true)
        }

        liveMeterPanel.onDrawerChanged = { [weak self] drawer in
            guard let self else { return }
            self.settings.liveMeterDrawer = drawer
            self.syncLiveMeterPanel()
        }

        liveMeterPanel.onCopyDiagnostics = { [weak self] in
            self?.buildDiagnosticsString() ?? ""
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

    private func installActivateExistingObserver() {
        activateObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.checkyoself.app.activateExisting"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                AppLogger.lifecycle.info("Secondary launch signaled activateExisting; surfacing status UI.")
                if self.isLiveMeterOpen {
                    self.liveMeterPanel.show(config: self.makeLiveMeterConfig())
                } else {
                    self.statusItem.button?.performClick(nil)
                }
            }
        }
    }

    private func start() {
        externalCameraMonitor.startListening()
        evaluateSchedulerTick()
    }

    private func rescheduleTimerIfNeeded(targetInterval: TimeInterval?) {
        guard let targetInterval else {
            if schedulerTimer != nil {
                schedulerTimer?.invalidate()
                schedulerTimer = nil
                currentTimerInterval = 0
            }
            return
        }
        if schedulerTimer != nil && abs(currentTimerInterval - targetInterval) < 0.1 {
            return
        }
        schedulerTimer?.invalidate()
        let timer = Timer(timeInterval: targetInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.evaluateSchedulerTick()
            }
        }
        timer.tolerance = min(1.0, targetInterval * 0.25)
        RunLoop.main.add(timer, forMode: .common)
        self.schedulerTimer = timer
        self.currentTimerInterval = targetInterval
    }

    // MARK: - First-Launch Welcome Popover (REL-018)

    private func presentWelcomePopoverIfNeeded() {
        guard !settings.hasSeenWelcome else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, !self.settings.hasSeenWelcome, let button = self.statusItem.button else { return }
            let vc = WelcomePopoverViewController(
                onCalibrate: { [weak self] in
                    self?.dismissWelcomePopover()
                    self?.startCalibration()
                },
                onOpenLiveMeter: { [weak self] in
                    self?.dismissWelcomePopover()
                    self?.openLiveMeter(streaming: true)
                },
                onDismiss: { [weak self] in
                    self?.dismissWelcomePopover()
                }
            )
            let pop = NSPopover()
            pop.behavior = .transient
            pop.contentSize = NSSize(width: 316, height: 196)
            pop.contentViewController = vc
            pop.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            self.welcomePopover = pop
            self.settings.hasSeenWelcome = true
        }
    }

    private func dismissWelcomePopover() {
        welcomePopover?.performClose(nil)
        welcomePopover = nil
        settings.hasSeenWelcome = true
    }

    // MARK: - Core Scheduling Loop

    private func currentBurstIntervalSec() -> TimeInterval {
        settings.checkSchedule.burstIntervalSeconds(
            hidIdleSec: powerGate.hidIdleSeconds(),
            lowPowerOrWarm: powerGate.isLowPowerOrWarm
        )
    }

    private func evaluateSchedulerTick() {
        let nowMono = monotonicNow()

        if let until = snoozeUntil, Date() >= until {
            snoozeUntil = nil
        }

        // Legacy AirPods containment (IMP-009): land safely paused with ZERO camera or CoreMotion activation.
        let airPodsContainment = LegacyAirPodsContainment.evaluate(schedule: settings.checkSchedule)
        if airPodsContainment.isContained {
            invalidateBurstInFlight()
            probeManager.stop()
            if machine.state != .paused(.legacyAirPodsUnavailable) {
                machine.setPaused(.legacyAirPodsUnavailable, for: settings.checkSchedule)
            }
            if !isPreviewingAlert { overlay.hide() }
            rescheduleTimerIfNeeded(targetInterval: nil)
            refreshUI()
            syncLiveMeterPanel()
            if !didShowLegacyAirPodsNotice, let msg = airPodsContainment.noticeMessage {
                didShowLegacyAirPodsNotice = true
                AppLogger.gates.info("\(msg, privacy: .public)")
            }
            return
        }

        // Safety guard: bound calibration to 15s using monotonic clock so walking away never leaves camera open.
        if case .calibrating = machine.state,
           let started = calibrationStartedMono,
           (nowMono - started) >= Self.calibrationTimeoutSec {
            calibrationStartedMono = nil
            calibrationYawRejectCount = 0
            machine.cancelCalibration(for: settings.checkSchedule, reason: "Calibration timed out (15s)")
            if settings.checkSchedule.isPulsedCamera && !isLiveMeterStreaming {
                probeManager.stop()
            }
            overlay.hide()
            showCalibrationFeedbackToast("Calibration timed out — sit upright facing the camera and try again")
            refreshUI()
            syncLiveMeterPanel()
        }

        // Safety guard: auto-close STREAMING Live Meter if user steps away >90s.
        // Non-streaming camera-free Logs/Tune drawers stay open!
        if isLiveMeterStreaming && powerGate.hidIdleSeconds() >= Self.liveMeterIdleCloseSec {
            closeLiveMeter(resumeMonitoring: false)
        }

        // Evaluate active gates (user pause, snooze, TooClose conflict, circuit breaker, power/lock, lid, call yield, idle).
        if let pauseReason = activeGatePauseReason(nowMono: nowMono) {
            if isLiveMeterStreaming {
                closeLiveMeter(resumeMonitoring: false)
            }
            stopAllSensors()
            if machine.state != .paused(pauseReason) {
                machine.setPaused(pauseReason, for: settings.checkSchedule)
            }
            if !isPreviewingAlert {
                overlay.hide()
            }
            // Timer suspension policy (IMP-006):
            // - Suspend completely on display sleep / screen lock / session resign / user pause / circuit breaker (event-driven wake).
            // - Use slow 10s check on lidClosed or idle so clamshell-open or returning to keyboard recovers automatically.
            // - Keep 2s check on cameraInUse (for 2s debounce) or snoozed / tooCloseConflict.
            switch pauseReason {
            case .screenLocked, .userPaused, .cameraCircuitBreakerTripped, .legacyAirPodsUnavailable:
                rescheduleTimerIfNeeded(targetInterval: nil)
            case .lidClosed, .idle:
                rescheduleTimerIfNeeded(targetInterval: 10.0)
            case .cameraInUse, .snoozed, .thermalCritical, .tooCloseConflict, .waitingForPermission, .waitingForAirPods:
                rescheduleTimerIfNeeded(targetInterval: 2.0)
            }
            refreshUI()
            syncLiveMeterPanel()
            return
        }

        // Check Camera TCC BEFORE clearing `.paused(.waitingForPermission)` so denied state NEVER floods traces every 2s!
        let auth = CaptureController.authorizationStatus()
        if auth == .denied || auth == .restricted {
            probeManager.stop()
            if isLiveMeterStreaming {
                isLiveMeterStreaming = false
            }
            if machine.state != .paused(.waitingForPermission) {
                machine.setPaused(.waitingForPermission, for: settings.checkSchedule)
            }
            if permissionTraceLimiter.shouldEmit(at: nowMono) {
                machine.recordExternalTrace(
                    tag: "GATE",
                    tier: .warning,
                    message: "Camera access denied/restricted — grant permission in System Settings → Privacy & Security → Camera"
                )
                AppLogger.gates.warning("Camera TCC status is denied/restricted.")
            }
            rescheduleTimerIfNeeded(targetInterval: 10.0)
            syncOverlayWithState(machine.state)
            refreshUI()
            return
        }
        permissionTraceLimiter.reset()

        if case .paused = machine.state {
            machine.setPaused(nil, for: settings.checkSchedule)
        }
        machine.reconcileSchedule(settings.checkSchedule)

        // Check circuit breaker before attempting to spawn any camera worker.
        switch circuitBreaker.canStart(at: nowMono) {
        case .tripped:
            stopAllSensors()
            if machine.state != .paused(.cameraCircuitBreakerTripped) {
                machine.setPaused(.cameraCircuitBreakerTripped, for: settings.checkSchedule)
            }
            rescheduleTimerIfNeeded(targetInterval: nil)
            refreshUI()
            syncLiveMeterPanel()
            return
        case .backoff:
            rescheduleTimerIfNeeded(targetInterval: 2.0)
            refreshUI()
            return
        case .allow:
            break
        }

        if machine.state == .uncalibrated && !isLiveMeterStreaming {
            probeManager.stop()
            rescheduleTimerIfNeeded(targetInterval: 10.0)
            syncOverlayWithState(machine.state)
            refreshUI()
            return
        }

        if auth == .notDetermined {
            // Deduplicate concurrent TCC prompts!
            guard !isPermissionRequestInFlight else {
                rescheduleTimerIfNeeded(targetInterval: 2.0)
                return
            }
            isPermissionRequestInFlight = true
            CaptureController.requestAccessIfNeeded { [weak self] granted in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isPermissionRequestInFlight = false
                    if !granted {
                        self.presentPermissionDeniedNotice()
                    }
                    self.evaluateSchedulerTick()
                }
            }
            return
        }

        rescheduleTimerIfNeeded(targetInterval: 2.0)

        if isLiveMeterStreaming || machine.state.wantsFastTracking {
            invalidateBurstInFlight()
            startWorkerStream(intervalSec: 0.42)
        } else if settings.checkSchedule == .continuous {
            invalidateBurstInFlight()
            startWorkerStream(intervalSec: powerGate.continuousIntervalSec)
        } else {
            if probeManager.isStreaming {
                probeManager.stop()
            }
            let interval = currentBurstIntervalSec()
            let elapsed = nowMono - lastBurstCompletedMono
            if !isBurstInFlight && elapsed >= interval {
                triggerEphemeralProbe()
            }
        }
        refreshUI()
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
        let nowMono = monotonicNow()
        let yielding = callYield.evaluate(
            workerActiveOrGrace: probeManager.isActiveOrRecentlyStopped,
            anyCameraRunning: externalCameraMonitor.isAnyCameraRunningSomewhere(),
            otherCameraRunningExcludingBuiltIn: externalCameraMonitor.isOtherCameraRunningSomewhere(excludingBuiltIn: true),
            at: nowMono
        )
        if yielding {
            machine.setPaused(.cameraInUse, for: settings.checkSchedule)
            refreshUI()
            return
        }

        burstGeneration &+= 1
        let gen = burstGeneration
        isBurstInFlight = true
        refreshUI()

        probeManager.runSingleProbe(timeoutSec: WorkerBudgets.probeHostWatchdogSec) { [weak self] event in
            guard let self, self.burstGeneration == gen else { return }
            self.isBurstInFlight = false
            self.lastBurstCompletedMono = self.monotonicNow()

            self.handleProbeEvent(event, isBurst: true)

            if self.machine.state.wantsFastTracking {
                self.evaluateSchedulerTick()
            } else {
                self.refreshUI()
            }
        }
    }

    private func activeGatePauseReason(nowMono: TimeInterval) -> PauseReason? {
        if userPaused { return .userPaused }
        if let until = snoozeUntil, Date() < until { return .snoozed(until: until) }

        // TooClose v0.3.0 conflict guard (IMP-008): pause & guide if legacy app is running simultaneously.
        let conflict = tooCloseGuard.evaluate()
        if conflict.shouldPauseMonitoring {
            if !didShowTooCloseConflictDialog {
                didShowTooCloseConflictDialog = true
                AppLogger.gates.warning("Detected running com.tooclose.app; pausing Check Yo Self to avoid dual-camera conflict.")
                DispatchQueue.main.async { [weak self] in
                    self?.showTooCloseConflictGuide()
                }
            }
            return .tooCloseConflict
        }

        if circuitBreaker.isTripped { return .cameraCircuitBreakerTripped }
        if powerGate.isScreenUnavailable { return .screenLocked }
        if powerGate.isThermalCritical { return .thermalCritical }

        if lidSensor.isLidClosed() {
            return .lidClosed
        }
        if let lid = lidSensor.readAngleDegrees() {
            lastLidAngleDeg = lid
        }

        // Active-stream-aware call yield (IMP-005):
        // Never suppresses secondary/external CMIO camera detection during `--stream`,
        // and enforces >=2.0s clear debounce after a call ends!
        let shouldYield = callYield.evaluate(
            workerActiveOrGrace: probeManager.isActiveOrRecentlyStopped,
            anyCameraRunning: externalCameraMonitor.isAnyCameraRunningSomewhere(),
            otherCameraRunningExcludingBuiltIn: externalCameraMonitor.isOtherCameraRunningSomewhere(excludingBuiltIn: true),
            at: nowMono
        )
        if shouldYield {
            return .cameraInUse
        }

        if case .calibrating = machine.state { return nil }

        if !isLiveMeterStreaming && powerGate.hidIdleSeconds() >= Self.idlePauseThresholdSec {
            return .idle
        }

        return nil
    }

    private func stopAllSensors() {
        invalidateBurstInFlight()
        probeManager.stop()
    }

    // MARK: - Event Handling

    private func handleProbeEvent(_ event: ProbeWireEvent, isBurst: Bool) {
        let nowMono = monotonicNow()

        switch event.kind {
        case .sample:
            circuitBreaker.recordSuccess()
            let lidAngle = lidSensor.readAngleDegrees()
            if let lidAngle { lastLidAngleDeg = lidAngle }
            if let sample = event.toVisionSample(lidAngleDeg: lidAngle) {
                handleVisionSample(sample, isBurst: isBurst, monotonicNow: nowMono)
            } else {
                // Invalid/non-finite payload — log error trace, NEVER route to handleMissingFace()!
                machine.recordExternalTrace(tag: "ERR", tier: .warning, message: "Dropped invalid worker payload")
                AppLogger.worker.warning("Dropped invalid/out-of-bounds VisionSample payload from worker.")
                refreshUI()
            }

        case .noFace:
            circuitBreaker.recordSuccess()
            handleMissingFace(monotonicNow: nowMono)

        case .error:
            let msg = event.message ?? WorkerErrorCode.workerCrashed.rawValue
            if msg == WorkerErrorCode.cameraInUse.rawValue {
                callYield.recordExternalConflict(at: nowMono)
                if isLiveMeterStreaming {
                    closeLiveMeter(resumeMonitoring: false)
                }
                stopAllSensors()
                machine.setPaused(.cameraInUse, for: settings.checkSchedule)
                overlay.hide()
                AppLogger.gates.info("Yielded camera immediately to external application (camera_in_use).")
                refreshUI()
                return
            }

            // All non-call worker errors route through retry circuit breaker (NEVER handleMissingFace!).
            probeManager.stop()
            let decision = circuitBreaker.recordFailure(at: nowMono)
            machine.recordExternalTrace(
                tag: "ERR",
                tier: decision == .tripped ? .critical : .warning,
                message: "Camera worker error (\(msg)) — failures \(circuitBreaker.recentFailureCount)/\(circuitBreaker.maxFailures)"
            )
            AppLogger.worker.error("Camera worker error: \(msg, privacy: .public) (count=\(self.circuitBreaker.recentFailureCount, privacy: .public))")

            if case .calibrating = machine.state {
                calibrationStartedMono = nil
                calibrationYawRejectCount = 0
                machine.cancelCalibration(for: settings.checkSchedule, reason: "Camera error (\(msg))")
                overlay.hide()
                showCalibrationFeedbackToast("Camera unavailable (\(msg)) — check camera connection and retry")
            }

            if decision == .tripped {
                if isLiveMeterStreaming {
                    isLiveMeterStreaming = false
                }
                machine.setPaused(.cameraCircuitBreakerTripped, for: settings.checkSchedule)
                overlay.hide()
            }
            refreshUI()
            syncLiveMeterPanel()
        }
    }

    private func handleVisionSample(_ sample: VisionSample, isBurst: Bool, monotonicNow: TimeInterval) {
        let previousState = machine.state
        let newState = machine.ingest(vision: sample, isBurstSample: isBurst, monotonicNow: monotonicNow)

        // Track repeated turned-head rejections during calibration so user gets actionable guidance.
        if case .calibrating(let prevC, _) = previousState,
           case .calibrating(let nextC, let needed) = newState {
            if nextC == prevC {
                calibrationYawRejectCount += 1
                if calibrationYawRejectCount == 3 && !isLiveMeterStreaming {
                    overlay.showCalibrationPill(
                        message: "Face the camera straight ahead… (\(nextC)/\(needed))",
                        appearance: settings.alertAppearance
                    )
                }
            } else {
                calibrationYawRejectCount = 0
                if !isLiveMeterStreaming {
                    overlay.showCalibrationPill(
                        message: "Sit upright & look at screen… (\(nextC)/\(needed))",
                        appearance: settings.alertAppearance
                    )
                }
            }
        } else if case .calibrating = previousState, newState == .good {
            calibrationStartedMono = nil
            calibrationYawRejectCount = 0
            if let baseline = machine.baseline {
                _ = settings.setBaseline(baseline)
            }
            if !isLiveMeterStreaming {
                showTimedCalibrationSuccess(message: "Calibrated! Sit back and relax ✓")
            }
            if settings.checkSchedule.isPulsedCamera && !isLiveMeterStreaming {
                lastBurstCompletedMono = monotonicNow
                probeManager.stop()
            }
        }

        syncOverlayWithState(newState)

        // Release `--stream` worker immediately once posture returns to `.good` in pulsed mode.
        if settings.checkSchedule.isPulsedCamera && !isLiveMeterStreaming {
            if previousState.wantsFastTracking != newState.wantsFastTracking {
                if newState.wantsFastTracking {
                    startWorkerStream(intervalSec: 0.45)
                } else {
                    lastBurstCompletedMono = monotonicNow
                    probeManager.stop()
                }
            }
        }

        refreshUI()
    }

    private func handleMissingFace(monotonicNow: TimeInterval) {
        let previousState = machine.state
        let active = powerGate.hidIdleSeconds() < 10.0
        let newState = machine.ingestMissingFace(at: Date(), userActivelyWorking: active, monotonicNow: monotonicNow)
        syncOverlayWithState(newState)
        if settings.checkSchedule.isPulsedCamera && !isLiveMeterStreaming && previousState.wantsFastTracking != newState.wantsFastTracking {
            if newState.wantsFastTracking {
                startWorkerStream(intervalSec: 0.45)
            } else {
                lastBurstCompletedMono = monotonicNow
                probeManager.stop()
            }
        }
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

    private func showCalibrationFeedbackToast(_ message: String) {
        let hideAt = Date().addingTimeInterval(2.6)
        calibrationToastUntil = hideAt
        overlay.showCalibrationPill(message: message, appearance: settings.alertAppearance)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.65) { [weak self] in
            guard let self else { return }
            if let until = self.calibrationToastUntil, Date() >= until {
                self.calibrationToastUntil = nil
                self.syncOverlayWithState(self.machine.state)
            }
        }
    }

    private func presentPermissionDeniedNotice() {
        let alert = NSAlert()
        alert.messageText = "Camera Access Required"
        alert.informativeText = "Check Yo Self needs macOS Camera permission to measure posture locally on your Mac. No images are ever saved or sent anywhere.\n\nOpen System Settings → Privacy & Security → Camera and enable Check Yo Self."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Not Now")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            openCameraSettings()
        }
    }

    private func makeLiveMeterConfig() -> LiveMeterConfig {
        let hint: String? = isLiveMeterStreaming
            ? nil
            : "Camera off (Logs/Tune only) · Click Start Live to stream"
        return LiveMeterConfig(
            state: machine.state,
            metrics: machine.latestMetrics,
            traces: machine.decisionTraces,
            scheduleLabel: settings.checkSchedule.shortLabel,
            alertStyle: settings.alertStyle,
            appearance: settings.alertAppearance,
            sensitivity: settings.sensitivity,
            holdDuration: settings.holdDuration,
            activeDrawer: settings.liveMeterDrawer,
            isStreaming: isLiveMeterStreaming,
            statusHint: hint
        )
    }

    private func syncLiveMeterPanel() {
        guard isLiveMeterOpen else { return }
        liveMeterPanel.update(config: makeLiveMeterConfig())
    }

    private func refreshActiveAlertOrPreview() {
        if isPreviewingAlert {
            if settings.alertStyle == .menuBarOnly {
                isPreviewingMenuBarOnly = true
                overlay.showCalibrationPill(
                    message: "Menu Bar Only preview — watch the top-right posture icon",
                    appearance: settings.alertAppearance
                )
                updateStatusBarIcon()
            } else {
                isPreviewingMenuBarOnly = false
                overlay.showAlert(
                    style: settings.alertStyle,
                    appearance: settings.alertAppearance,
                    issue: .tooClose,
                    severity: 0.78
                )
            }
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

    // MARK: - Floating Live Posture Meter (Decoupled Camera-Free vs Streaming Modes)

    /// Opens the HUD. When `streaming == false` (Logs / Tune / Custom Color), NEVER unpauses,
    /// NEVER requests Camera TCC, NEVER auto-calibrates, and NEVER starts a camera worker!
    private func openLiveMeter(streaming: Bool, openColorPickerAfter: Bool = false) {
        if !streaming {
            isLiveMeterOpen = true
            liveMeterPanel.initialOrigin = settings.liveMeterOrigin
            liveMeterPanel.show(config: makeLiveMeterConfig())
            if openColorPickerAfter {
                liveMeterPanel.openColorPicker(currentAppearance: settings.alertAppearance)
            }
            refreshUI()
            return
        }

        enableLiveMeterStreaming(openColorPickerAfter: openColorPickerAfter)
    }

    private func enableLiveMeterStreaming(openColorPickerAfter: Bool = false) {
        let airPodsContainment = LegacyAirPodsContainment.evaluate(schedule: settings.checkSchedule)
        if airPodsContainment.isContained {
            isLiveMeterOpen = true
            isLiveMeterStreaming = false
            liveMeterPanel.show(config: makeLiveMeterConfig())
            refreshUI()
            return
        }

        userPaused = false
        snoozeUntil = nil
        isPreviewingAlert = false
        isPreviewingMenuBarOnly = false

        let auth = CaptureController.authorizationStatus()
        if auth == .denied || auth == .restricted {
            isLiveMeterOpen = true
            isLiveMeterStreaming = false
            machine.setPaused(.waitingForPermission, for: settings.checkSchedule)
            liveMeterPanel.show(config: makeLiveMeterConfig())
            refreshUI()
            presentPermissionDeniedNotice()
            return
        }

        if auth == .notDetermined {
            guard !isPermissionRequestInFlight else { return }
            isPermissionRequestInFlight = true
            CaptureController.requestAccessIfNeeded { [weak self] granted in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isPermissionRequestInFlight = false
                    guard granted else {
                        self.machine.setPaused(.waitingForPermission, for: self.settings.checkSchedule)
                        self.refreshUI()
                        self.presentPermissionDeniedNotice()
                        return
                    }
                    self.presentStreamingLiveMeterPanel(openColorPickerAfter: openColorPickerAfter)
                }
            }
        } else {
            presentStreamingLiveMeterPanel(openColorPickerAfter: openColorPickerAfter)
        }
    }

    private func presentStreamingLiveMeterPanel(openColorPickerAfter: Bool = false) {
        if machine.state == .uncalibrated {
            beginCalibrationFlow(keepLiveMeterOpen: true, openColorPickerAfter: openColorPickerAfter)
            return
        }
        isLiveMeterOpen = true
        isLiveMeterStreaming = true
        liveMeterPanel.initialOrigin = settings.liveMeterOrigin
        liveMeterPanel.show(config: makeLiveMeterConfig())
        if openColorPickerAfter {
            liveMeterPanel.openColorPicker(currentAppearance: settings.alertAppearance)
        }
        evaluateSchedulerTick()
        refreshUI()
    }

    private func closeLiveMeter(resumeMonitoring: Bool = true) {
        let wasStreaming = isLiveMeterStreaming
        isLiveMeterOpen = false
        isLiveMeterStreaming = false
        liveMeterPanel.close()

        if case .calibrating = machine.state {
            calibrationStartedMono = nil
            calibrationYawRejectCount = 0
            machine.cancelCalibration(for: settings.checkSchedule, reason: "Calibration canceled")
        }

        guard wasStreaming else {
            refreshUI()
            return
        }

        guard resumeMonitoring else {
            probeManager.stop()
            syncOverlayWithState(machine.state)
            refreshUI()
            return
        }

        if settings.checkSchedule.isPulsedCamera && !machine.state.wantsFastTracking {
            lastBurstCompletedMono = monotonicNow()
            probeManager.stop()
        } else if settings.checkSchedule == .continuous && !machine.state.wantsFastTracking {
            startWorkerStream(intervalSec: powerGate.continuousIntervalSec)
        }
        syncOverlayWithState(machine.state)
        refreshUI()
    }

    // MARK: - Diagnostics Builder (IMP-007)

    private func hardwareModelIdentifier() -> String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        guard size > 0 else { return "Apple Silicon Mac" }
        var buf = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.model", &buf, &size, nil, 0)
        let bytes = buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    private func cameraAuthSummary() -> String {
        switch CaptureController.authorizationStatus() {
        case .authorized: "authorized"
        case .denied: "denied"
        case .restricted: "restricted"
        case .notDetermined: "notDetermined"
        @unknown default: "unknown"
        }
    }

    private func buildDiagnosticsString() -> String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "0.4.0"
        let build = info?["CFBundleVersion"] as? String ?? "4"
        let snap = DiagnosticsSnapshot(
            appVersion: version,
            appBuild: build,
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            hardwareModel: hardwareModelIdentifier(),
            scheduleLabel: settings.checkSchedule.shortLabel,
            sensitivityLabel: settings.sensitivity.title,
            holdLabel: String(format: "%.1fs", settings.holdDuration.seconds),
            alertStyleLabel: settings.alertStyle.title,
            stateSummary: machine.state.plainEnglishStatus,
            cameraAuthSummary: cameraAuthSummary(),
            lastWorkerStderr: probeManager.lastStderrTail,
            traces: machine.decisionTraces
        )
        return DiagnosticsFormatter.format(snap)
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

        liveTestItem.title = isLiveMeterStreaming ? "Close Live Posture Meter" : "Open Live Posture Meter"
        resetCalibrationItem.isEnabled = (settings.baseline != nil || machine.baseline != nil)
        refreshLaunchAtLoginItem()

        permissionItem.isHidden = (machine.state != .paused(.waitingForPermission))
        retryCameraItem.isHidden = !circuitBreaker.isTripped
        tooCloseGuideItem.isHidden = (machine.state != .paused(.tooCloseConflict))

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
            return "AirPods Only unavailable in v0.4.0 — select a camera cadence under Check Every"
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
            if isLiveMeterStreaming {
                return "Live Meter streaming (click × to stop) · Hold \(holdStr)"
            }
            if machine.state.wantsFastTracking {
                return "\(modeLabel) · Checking live (2 Hz) · Hold \(holdStr)"
            }
            let elapsed = monotonicNow() - lastBurstCompletedMono
            let remaining = max(0, Int(ceil(interval - elapsed)))
            let nextText = isBurstInFlight ? "Checking now…" : "Next in \(remaining)s"
            return "\(modeLabel) · Hold \(holdStr) · \(nextText)"
        }
    }

    private func updateStatusBarIcon() {
        guard let button = statusItem.button else { return }

        let showAlertStyle = machine.state.isAlerting || isPreviewingMenuBarOnly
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
            symbolName = isPreviewingMenuBarOnly ? "exclamationmark.triangle.fill" : "figure.seated.side.right"
            titleSuffix = isPreviewingMenuBarOnly ? " Back up" : ""
        }

        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Check Yo Self Posture")
            ?? NSImage(systemSymbolName: "eye", accessibilityDescription: "Check Yo Self Posture")

        if showAlertStyle {
            let isLightMenuBar = (button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .aqua)
            let rgb = settings.alertAppearance.resolvedRGB
            let luminance = 0.2126 * rgb.r + 0.7152 * rgb.g + 0.0722 * rgb.b
            if isLightMenuBar && luminance > 0.62 {
                // Light-mode contrast guard (IMP-007): never tint invisible Ice White / bright yellow on white menu bar!
                image?.isTemplate = true
                button.contentTintColor = nil
            } else {
                image?.isTemplate = false
                button.contentTintColor = rgb.nsColor
            }
        } else {
            image?.isTemplate = true
            button.contentTintColor = nil
        }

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
        NSColor.labelColor.withAlphaComponent(0.28).setStroke()
        let border = NSBezierPath(ovalIn: rect)
        border.lineWidth = 0.8
        border.stroke()
        img.unlockFocus()
        img.isTemplate = false
        return img
    }

    func menuWillOpen(_ menu: NSMenu) {
        dismissWelcomePopover()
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
        if LegacyAirPodsContainment.evaluate(schedule: settings.checkSchedule).isContained {
            settings.checkSchedule = .smartPulse
            machine.didChangeSchedule(to: .smartPulse)
        }

        if !keepLiveMeterOpen && isLiveMeterOpen {
            closeLiveMeter()
        }
        userPaused = false
        snoozeUntil = nil
        isPreviewingAlert = false
        isPreviewingMenuBarOnly = false
        circuitBreaker.reset()

        let auth = CaptureController.authorizationStatus()
        if auth == .denied || auth == .restricted {
            machine.setPaused(.waitingForPermission, for: settings.checkSchedule)
            refreshUI()
            presentPermissionDeniedNotice()
            return
        }

        if auth == .notDetermined {
            guard !isPermissionRequestInFlight else { return }
            isPermissionRequestInFlight = true
            CaptureController.requestAccessIfNeeded { [weak self] granted in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isPermissionRequestInFlight = false
                    guard granted else {
                        self.machine.setPaused(.waitingForPermission, for: self.settings.checkSchedule)
                        self.refreshUI()
                        self.presentPermissionDeniedNotice()
                        return
                    }
                    self.enterCalibrationState(keepLiveMeterOpen: keepLiveMeterOpen, openColorPickerAfter: openColorPickerAfter)
                }
            }
        } else {
            enterCalibrationState(keepLiveMeterOpen: keepLiveMeterOpen, openColorPickerAfter: openColorPickerAfter)
        }
    }

    private func enterCalibrationState(keepLiveMeterOpen: Bool, openColorPickerAfter: Bool) {
        calibrationStartedMono = monotonicNow()
        calibrationYawRejectCount = 0
        machine.beginCalibration()
        if keepLiveMeterOpen {
            isLiveMeterOpen = true
            isLiveMeterStreaming = true
            liveMeterPanel.initialOrigin = settings.liveMeterOrigin
            liveMeterPanel.show(config: makeLiveMeterConfig())
            if openColorPickerAfter {
                liveMeterPanel.openColorPicker(currentAppearance: settings.alertAppearance)
            }
        } else {
            overlay.showCalibrationPill(
                message: "Sit upright & look at screen… (0/4)",
                appearance: settings.alertAppearance
            )
        }
        evaluateSchedulerTick()
    }

    @objc private func resetCalibration() {
        let alert = NSAlert()
        alert.messageText = "Reset Calibration Baseline?"
        alert.informativeText = "This clears your saved upright posture baseline and returns Check Yo Self to uncalibrated until you run Calibrate Upright Posture (2s)."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Reset Calibration")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        calibrationStartedMono = nil
        calibrationYawRejectCount = 0
        settings.clearBaseline()
        machine.clearBaseline()
        if !isLiveMeterStreaming {
            probeManager.stop()
        }
        overlay.hide()
        AppLogger.lifecycle.info("User reset calibration baseline.")
        refreshUI()
        syncLiveMeterPanel()
    }

    @objc private func retryCameraAfterCircuitBreaker() {
        circuitBreaker.reset()
        userPaused = false
        snoozeUntil = nil
        machine.recordExternalTrace(tag: "GATE", tier: .good, message: "Manual camera retry requested")
        AppLogger.worker.info("User triggered manual Retry Camera after circuit breaker trip.")
        evaluateSchedulerTick()
    }

    @objc private func showTooCloseConflictGuide() {
        let conflict = tooCloseGuard.evaluate()
        let alert = NSAlert()
        alert.messageText = "TooClose v0.3.0 Conflict Detected"
        alert.informativeText = conflict.guidanceMessage
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    @objc private func toggleLiveMeter() {
        if isLiveMeterStreaming {
            closeLiveMeter()
        } else {
            openLiveMeter(streaming: true)
        }
    }

    @objc private func openLogsDrawer() {
        settings.liveMeterDrawer = .logs
        if isLiveMeterOpen {
            syncLiveMeterPanel()
            liveMeterPanel.show(config: makeLiveMeterConfig())
        } else {
            // Camera-free mode (IMP-007): NEVER unpauses or wakes camera!
            openLiveMeter(streaming: false)
        }
    }

    @objc private func copyDiagnosticsToPasteboard() {
        let text = buildDiagnosticsString()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        machine.recordExternalTrace(tag: "DIAG", tier: .good, message: "Copied sanitized diagnostics to clipboard")
        syncLiveMeterPanel()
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
              let schedule = CheckSchedule(rawValue: String(token.dropFirst(6))),
              CheckSchedule.pilotCases.contains(schedule) else { return }

        let wasLegacyAirPods = (settings.checkSchedule == .airPodsOnly)
        settings.checkSchedule = schedule
        if wasLegacyAirPods {
            userPaused = false
        }
        probeManager.stop()
        machine.didChangeSchedule(to: schedule)
        lastBurstCompletedMono = -10_000
        evaluateSchedulerTick()
        syncLiveMeterPanel()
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
                // Camera-free mode (IMP-007): NEVER unpauses or wakes camera!
                openLiveMeter(streaming: false, openColorPickerAfter: true)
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
        if settings.alertStyle == .menuBarOnly {
            isPreviewingMenuBarOnly = true
            overlay.showCalibrationPill(
                message: "Menu Bar Only preview — watch the top-right posture icon",
                appearance: settings.alertAppearance
            )
            updateStatusBarIcon()
        } else {
            isPreviewingMenuBarOnly = false
            overlay.showAlert(
                style: settings.alertStyle,
                appearance: settings.alertAppearance,
                issue: .tooClose,
                severity: 0.78
            )
        }
        schedulePreviewAutoHide(seconds: 3.0)
    }

    private func schedulePreviewAutoHide(seconds: TimeInterval) {
        previewGeneration &+= 1
        let gen = previewGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.previewGeneration == gen else { return }
            self.isPreviewingAlert = false
            self.isPreviewingMenuBarOnly = false
            self.updateStatusBarIcon()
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
        alert.messageText = "How Check Yo Self Works (v0.4.0)"
        alert.informativeText = """
        1. Sit comfortably upright and click "Calibrate Upright Posture (2s)". Check Yo Self asks for macOS Camera access once and processes every frame locally on Apple Silicon — zero saved images and zero network traffic.

        2. In Smart Pulse mode (default), short-lived helper checks run every 8s while you're actively typing/mousing (18s while reading) and exit immediately afterward so macOS reclaims camera and Vision memory between checks. Continuous mode keeps the camera open every 2s and is recommended plugged in.

        3. Lid-angle compensation adjusts for MacBook display tilts up to ±22° (with AppleClamshellState closed-lid detection), and Check Yo Self automatically yields to Zoom, FaceTime, and Google Meet while restoring Center Stage control to macOS.

        4. Open the Live Posture Meter (⌘T while menu is open) for live Lean-In, Duck/Drop, and Head Tilt meters, Tune controls, or camera-free Decision Traces Logs (⌘L while menu is open). Press Esc or ⌘W to close the HUD, and ⌘C in Logs to copy sanitized diagnostics.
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

// MARK: - First-Launch Menu-Bar Welcome Popover (REL-018)

@MainActor
private final class WelcomePopoverViewController: NSViewController {
    private let onCalibrate: () -> Void
    private let onOpenLiveMeter: () -> Void
    private let onDismiss: () -> Void

    init(
        onCalibrate: @escaping () -> Void,
        onOpenLiveMeter: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.onCalibrate = onCalibrate
        self.onOpenLiveMeter = onOpenLiveMeter
        self.onDismiss = onDismiss
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 316, height: 196))

        let title = NSTextField(labelWithString: "Check Yo Self lives right here")
        title.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        title.textColor = .labelColor
        title.frame = NSRect(x: 16, y: 158, width: 284, height: 20)
        root.addSubview(title)

        let body = NSTextField(wrappingLabelWithString: "Click this menu-bar icon anytime to calibrate, open the Live Posture Meter, or pause monitoring.\n\n100% local on Apple Silicon — zero saved frames, zero network traffic. Camera stays off until you calibrate.")
        body.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        body.textColor = .secondaryLabelColor
        body.frame = NSRect(x: 16, y: 74, width: 284, height: 78)
        root.addSubview(body)

        let calBtn = NSButton(title: "Calibrate (2s)", target: self, action: #selector(handleCalibrate))
        calBtn.bezelStyle = .rounded
        calBtn.keyEquivalent = "\r"
        calBtn.frame = NSRect(x: 16, y: 40, width: 138, height: 26)
        calBtn.setAccessibilityLabel("Calibrate upright posture for 2 seconds")
        root.addSubview(calBtn)

        let meterBtn = NSButton(title: "Live Meter", target: self, action: #selector(handleLiveMeter))
        meterBtn.bezelStyle = .rounded
        meterBtn.frame = NSRect(x: 162, y: 40, width: 138, height: 26)
        meterBtn.setAccessibilityLabel("Open Live Posture Meter")
        root.addSubview(meterBtn)

        let dismissBtn = NSButton(title: "Got It", target: self, action: #selector(handleDismiss))
        dismissBtn.bezelStyle = .inline
        dismissBtn.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        dismissBtn.frame = NSRect(x: 244, y: 10, width: 56, height: 20)
        dismissBtn.setAccessibilityLabel("Dismiss welcome popover")
        root.addSubview(dismissBtn)

        self.view = root
    }

    @objc private func handleCalibrate() { onCalibrate() }
    @objc private func handleLiveMeter() { onOpenLiveMeter() }
    @objc private func handleDismiss() { onDismiss() }
}
