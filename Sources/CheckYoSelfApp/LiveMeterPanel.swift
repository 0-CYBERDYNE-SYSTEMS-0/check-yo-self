import AppKit
import QuartzCore
import CheckYoSelfCore

struct LiveMeterConfig {
    let state: PostureState
    let metrics: PostureMetricsSnapshot?
    let traces: [DecisionTraceEntry]
    let scheduleLabel: String
    let alertStyle: AlertStyle
    let appearance: AlertAppearance
    let sensitivity: SensitivityPreset
    let holdDuration: HoldDuration
    let activeDrawer: LiveMeterDrawer
}

/// Draggable, non-activating floating glass HUD supporting 3 clean views:
/// - `.none` (Compact): ONLY the sleek Radar + 3 Live Severity Bars card (170 pt tall)
/// - `.tune`: Expands the Alert Style, Color Swatches + Wheel, 3-Tier Meter Palette, Strength, Sensitivity & Hold studio
/// - `.logs`: Expands the live Decision Traces console (ring buffer, Copy, Clear)
/// Supports both Traffic Light (`Green / Yellow / Red`) and Primary-derived 3-Tier severity coloring.
@MainActor
final class LiveMeterPanel {
    private var panel: NSPanel?
    private var cardView: LiveMeterStudioView?
    private var didOpenColorPanel = false

    var onClose: (() -> Void)?
    var onCalibrate: (() -> Void)?
    var onDrawerChanged: ((LiveMeterDrawer) -> Void)?
    var onAlertStyleChanged: ((AlertStyle) -> Void)?
    var onAppearanceChanged: ((AlertAppearance) -> Void)?
    var onSensitivityChanged: ((SensitivityPreset) -> Void)?
    var onHoldDurationChanged: ((HoldDuration) -> Void)?
    var onPreviewAlert: (() -> Void)?
    var onClearTraces: (() -> Void)?

    var isVisible: Bool {
        panel != nil
    }

    private func height(for drawer: LiveMeterDrawer) -> CGFloat {
        switch drawer {
        case .none: 170
        case .tune: 396
        case .logs: 360
        }
    }

    func show(config: LiveMeterConfig) {
        ensurePanel(drawer: config.activeDrawer)
        let targetH = height(for: config.activeDrawer)
        if let panel, abs(panel.frame.height - targetH) > 1.0 {
            resizeKeepingTopAnchor(panel: panel, newHeight: targetH)
        }
        cardView?.apply(config: config)
        panel?.orderFrontRegardless()
    }

    func update(config: LiveMeterConfig) {
        guard let panel else { return }
        let targetH = height(for: config.activeDrawer)
        if abs(panel.frame.height - targetH) > 1.0 {
            resizeKeepingTopAnchor(panel: panel, newHeight: targetH)
        }
        cardView?.apply(config: config)
    }

    func openColorPicker(currentAppearance: AlertAppearance) {
        guard let cardView else { return }
        let colorPanel = NSColorPanel.shared
        // Detach target before updating color so setting initial swatch never fires a spurious `.custom` flip.
        colorPanel.setTarget(nil)
        colorPanel.setAction(nil)
        colorPanel.showsAlpha = false
        colorPanel.hidesOnDeactivate = false
        colorPanel.color = currentAppearance.resolvedRGB.nsColor
        colorPanel.setTarget(cardView)
        colorPanel.setAction(#selector(LiveMeterStudioView.colorPanelDidChange(_:)))
        colorPanel.level = .floating
        NSApp.activate(ignoringOtherApps: true)
        colorPanel.makeKeyAndOrderFront(nil)
        didOpenColorPanel = true
    }

    func close() {
        if didOpenColorPanel {
            let colorPanel = NSColorPanel.shared
            colorPanel.setTarget(nil)
            colorPanel.setAction(nil)
            colorPanel.close()
            didOpenColorPanel = false
        }
        if let p = panel {
            p.orderOut(nil)
            p.contentView = nil
            p.close()
        }
        panel = nil
        cardView = nil
    }

    private func ensurePanel(drawer: LiveMeterDrawer) {
        if panel != nil { return }

        let size = NSSize(width: 386, height: height(for: drawer))
        let screenFrame = activeScreenFrame()
        let origin = NSPoint(
            x: screenFrame.maxX - size.width - 24,
            y: screenFrame.maxY - size.height - 52
        )

        let p = NSPanel(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.hidesOnDeactivate = false
        p.becomesKeyOnlyIfNeeded = true
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isMovableByWindowBackground = true
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.isReleasedWhenClosed = false

        let card = LiveMeterStudioView(frame: NSRect(origin: .zero, size: size))
        card.autoresizingMask = [.width, .height]
        card.onClose = { [weak self] in self?.onClose?() }
        card.onCalibrate = { [weak self] in self?.onCalibrate?() }
        card.onDrawerChanged = { [weak self] d in self?.onDrawerChanged?(d) }
        card.onAlertStyleChanged = { [weak self] style in self?.onAlertStyleChanged?(style) }
        card.onAppearanceChanged = { [weak self] app in self?.onAppearanceChanged?(app) }
        card.onOpenCustomColor = { [weak self] app in self?.openColorPicker(currentAppearance: app) }
        card.onSensitivityChanged = { [weak self] sens in self?.onSensitivityChanged?(sens) }
        card.onHoldDurationChanged = { [weak self] hold in self?.onHoldDurationChanged?(hold) }
        card.onPreviewAlert = { [weak self] in self?.onPreviewAlert?() }
        card.onClearTraces = { [weak self] in self?.onClearTraces?() }
        p.contentView = card

        self.panel = p
        self.cardView = card
    }

    private func resizeKeepingTopAnchor(panel: NSPanel, newHeight: CGFloat) {
        var frame = panel.frame
        let delta = newHeight - frame.height
        frame.origin.y -= delta
        frame.size.height = newHeight
        panel.setFrame(frame, display: true, animate: false)
    }

    private func activeScreenFrame() -> NSRect {
        let mouseLocation = NSEvent.mouseLocation
        if let active = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) }) {
            return active.visibleFrame
        }
        return NSScreen.main?.visibleFrame ?? NSScreen.screens.first?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }
}

// MARK: - Main Studio Card View

private final class LiveMeterStudioView: NSVisualEffectView {
    // Header
    private let statusDot = NSView()
    private let statusLabel = NSTextField(labelWithString: "Posture looks good")
    private let tuneButton = NSButton(title: "Tune", target: nil, action: nil)
    private let logsButton = NSButton(title: "Logs", target: nil, action: nil)
    private let calibrateButton = NSButton(title: "Cal", target: nil, action: nil)
    private let closeButton = NSButton(title: "×", target: nil, action: nil)

    // Live Biometrics (always visible — this exact view is Compact mode)
    private let radarView = PostureRadarView()
    private let leanLabel = NSTextField(labelWithString: "")
    private let leanBar = StudioMeterBarView()
    private let duckLabel = NSTextField(labelWithString: "")
    private let duckBar = StudioMeterBarView()
    private let tiltLabel = NSTextField(labelWithString: "")
    private let tiltBar = StudioMeterBarView()
    private let telemetryLabel = NSTextField(labelWithString: "")

    // Shared Drawer Divider
    private let dividerView = NSView()

    // Tune Studio Drawer
    private let tuneDrawer = NSView()
    private let styleTitle = NSTextField(labelWithString: "Alert Style")
    private let stylePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let previewButton = NSButton(title: "Preview", target: nil, action: nil)

    private let colorTitle = NSTextField(labelWithString: "Alert Color")
    private var swatchButtons: [ColorSwatchButton] = []
    private let customColorButton = NSButton(title: "Custom…", target: nil, action: nil)

    private let meterModeTitle = NSTextField(labelWithString: "Meter Tiers")
    private let meterModeSegmented = NSSegmentedControl(labels: ["G / Y / R", "Primary 3-Tier"], trackingMode: .selectOne, target: nil, action: nil)
    private let tierPreviewDots = TierPreviewDotsView()

    private let strengthTitle = NSTextField(labelWithString: "Strength")
    private let strengthSlider = NSSlider(value: 0.72, minValue: 0.25, maxValue: 1.0, target: nil, action: nil)
    private let strengthValueLabel = NSTextField(labelWithString: "72%")

    private let sensTitle = NSTextField(labelWithString: "Sensitivity")
    private let sensSegmented = NSSegmentedControl(labels: SensitivityPreset.allCases.map(\.title), trackingMode: .selectOne, target: nil, action: nil)

    private let holdTitle = NSTextField(labelWithString: "Hold Alert")
    private let holdSegmented = NSSegmentedControl(labels: ["1.5s", "2.0s", "3.5s"], trackingMode: .selectOne, target: nil, action: nil)

    // Decision Traces Logs Drawer
    private let logsDrawer = NSView()
    private let logsScrollView = NSScrollView()
    private let logsTextView = NSTextView()
    private let logsCountLabel = NSTextField(labelWithString: "")
    private let copyLogsButton = NSButton(title: "Copy", target: nil, action: nil)
    private let clearLogsButton = NSButton(title: "Clear", target: nil, action: nil)

    private var currentAppearance = AlertAppearance()
    private var activeDrawer: LiveMeterDrawer = .none
    private var lastRenderedTraceID: UInt64 = 0
    private var lastRenderedTraceCount: Int = -1
    private var lastRenderedPaletteMode: MeterColorMode?
    private var lastRenderedPrimaryHex: String = ""
    private var latestTracesForCopy: [DecisionTraceEntry] = []

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss.S"
        return df
    }()

    var onClose: (() -> Void)?
    var onCalibrate: (() -> Void)?
    var onDrawerChanged: ((LiveMeterDrawer) -> Void)?
    var onAlertStyleChanged: ((AlertStyle) -> Void)?
    var onAppearanceChanged: ((AlertAppearance) -> Void)?
    var onOpenCustomColor: ((AlertAppearance) -> Void)?
    var onSensitivityChanged: ((SensitivityPreset) -> Void)?
    var onHoldDurationChanged: ((HoldDuration) -> Void)?
    var onPreviewAlert: (() -> Void)?
    var onClearTraces: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        material = .hudWindow
        blendingMode = .behindWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 16
        layer?.masksToBounds = true
        layer?.borderWidth = 1.0
        layer?.borderColor = NSColor.separatorColor.cgColor

        setupHeader()
        setupBiometrics()
        setupTuneDrawer()
        setupLogsDrawer()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    private func setupHeader() {
        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 4.5
        statusDot.layer?.backgroundColor = NSColor.systemGreen.cgColor

        statusLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        statusLabel.textColor = .labelColor
        statusLabel.lineBreakMode = .byTruncatingTail

        tuneButton.bezelStyle = .inline
        tuneButton.setButtonType(.pushOnPushOff)
        tuneButton.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        tuneButton.target = self
        tuneButton.action = #selector(handleToggleTune)
        tuneButton.toolTip = "Show or collapse Alert Style, Color & Severity controls"

        logsButton.bezelStyle = .inline
        logsButton.setButtonType(.pushOnPushOff)
        logsButton.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        logsButton.target = self
        logsButton.action = #selector(handleToggleLogs)
        logsButton.toolTip = "Show or collapse live Decision Traces log"

        calibrateButton.bezelStyle = .inline
        calibrateButton.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        calibrateButton.target = self
        calibrateButton.action = #selector(handleCalibrate)
        calibrateButton.toolTip = "Recalibrate upright posture right now"

        closeButton.bezelStyle = .inline
        closeButton.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        closeButton.target = self
        closeButton.action = #selector(handleClose)
        closeButton.toolTip = "Close Live Posture Meter and stop live camera stream"

        for v in [statusDot, statusLabel, tuneButton, logsButton, calibrateButton, closeButton] {
            addSubview(v)
        }
    }

    private func setupBiometrics() {
        for lbl in [leanLabel, duckLabel, tiltLabel] {
            lbl.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            lbl.textColor = .secondaryLabelColor
            lbl.lineBreakMode = .byTruncatingTail
        }

        telemetryLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        telemetryLabel.textColor = .tertiaryLabelColor
        telemetryLabel.lineBreakMode = .byTruncatingTail

        for v in [radarView, leanLabel, leanBar, duckLabel, duckBar, tiltLabel, tiltBar, telemetryLabel] {
            addSubview(v)
        }
    }

    private func setupTuneDrawer() {
        dividerView.wantsLayer = true
        dividerView.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.55).cgColor
        addSubview(dividerView)
        addSubview(tuneDrawer)

        for title in [styleTitle, colorTitle, meterModeTitle, strengthTitle, sensTitle, holdTitle] {
            title.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
            title.textColor = .secondaryLabelColor
            tuneDrawer.addSubview(title)
        }

        stylePopup.controlSize = .small
        stylePopup.font = NSFont.systemFont(ofSize: 11.5)
        for style in AlertStyle.allCases {
            stylePopup.addItem(withTitle: style.title)
        }
        stylePopup.target = self
        stylePopup.action = #selector(handleStylePopup)
        tuneDrawer.addSubview(stylePopup)

        previewButton.bezelStyle = .rounded
        previewButton.controlSize = .small
        previewButton.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        previewButton.target = self
        previewButton.action = #selector(handlePreview)
        previewButton.toolTip = "Preview the selected visual alert style, color & strength for 3s"
        tuneDrawer.addSubview(previewButton)

        for preset in AlertColorPreset.swatches {
            let swatch = ColorSwatchButton(preset: preset)
            swatch.target = self
            swatch.action = #selector(handleSwatchTap(_:))
            swatch.toolTip = preset.title
            swatchButtons.append(swatch)
            tuneDrawer.addSubview(swatch)
        }

        customColorButton.bezelStyle = .inline
        customColorButton.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        customColorButton.target = self
        customColorButton.action = #selector(handleCustomColorTap)
        customColorButton.toolTip = "Pick any custom alert color with the macOS color wheel"
        tuneDrawer.addSubview(customColorButton)

        meterModeSegmented.controlSize = .small
        meterModeSegmented.segmentStyle = .rounded
        meterModeSegmented.target = self
        meterModeSegmented.action = #selector(handleMeterModeSegmented)
        meterModeSegmented.toolTip = "Switch Live Meter between Green/Yellow/Red traffic lights or 3 tiers derived from your Alert Color"
        tuneDrawer.addSubview(meterModeSegmented)
        tuneDrawer.addSubview(tierPreviewDots)

        strengthSlider.controlSize = .small
        strengthSlider.isContinuous = true
        strengthSlider.target = self
        strengthSlider.action = #selector(handleStrengthSlider)
        tuneDrawer.addSubview(strengthSlider)

        strengthValueLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        strengthValueLabel.textColor = .secondaryLabelColor
        strengthValueLabel.alignment = .right
        tuneDrawer.addSubview(strengthValueLabel)

        sensSegmented.controlSize = .small
        sensSegmented.segmentStyle = .rounded
        sensSegmented.target = self
        sensSegmented.action = #selector(handleSensSegmented)
        tuneDrawer.addSubview(sensSegmented)

        holdSegmented.controlSize = .small
        holdSegmented.segmentStyle = .rounded
        holdSegmented.target = self
        holdSegmented.action = #selector(handleHoldSegmented)
        tuneDrawer.addSubview(holdSegmented)
    }

    private func setupLogsDrawer() {
        addSubview(logsDrawer)

        logsScrollView.hasVerticalScroller = true
        logsScrollView.hasHorizontalScroller = false
        logsScrollView.drawsBackground = true
        logsScrollView.backgroundColor = NSColor.black.withAlphaComponent(0.24)
        logsScrollView.wantsLayer = true
        logsScrollView.layer?.cornerRadius = 9
        logsScrollView.layer?.masksToBounds = true
        logsScrollView.layer?.borderWidth = 0.8
        logsScrollView.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor

        logsTextView.isEditable = false
        logsTextView.isSelectable = true
        logsTextView.drawsBackground = false
        logsTextView.textContainerInset = NSSize(width: 6, height: 6)
        logsTextView.isVerticallyResizable = true
        logsTextView.isHorizontallyResizable = false
        logsTextView.autoresizingMask = [.width]
        logsTextView.textContainer?.widthTracksTextView = true

        logsScrollView.documentView = logsTextView
        logsDrawer.addSubview(logsScrollView)

        logsCountLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        logsCountLabel.textColor = .tertiaryLabelColor
        logsDrawer.addSubview(logsCountLabel)

        copyLogsButton.bezelStyle = .inline
        copyLogsButton.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        copyLogsButton.target = self
        copyLogsButton.action = #selector(handleCopyLogs)
        copyLogsButton.toolTip = "Copy all decision traces to clipboard"
        logsDrawer.addSubview(copyLogsButton)

        clearLogsButton.bezelStyle = .inline
        clearLogsButton.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        clearLogsButton.target = self
        clearLogsButton.action = #selector(handleClearLogs)
        clearLogsButton.toolTip = "Clear decision traces buffer"
        logsDrawer.addSubview(clearLogsButton)
    }

    override func layout() {
        super.layout()
        let pad: CGFloat = 14
        let h = bounds.height
        let w = bounds.width

        // Header row (anchored cleanly to top edge regardless of drawer height)
        closeButton.frame = CGRect(x: w - pad - 24, y: h - 32, width: 24, height: 22)
        calibrateButton.frame = CGRect(x: closeButton.frame.minX - 42, y: h - 32, width: 38, height: 22)
        logsButton.frame = CGRect(x: calibrateButton.frame.minX - 48, y: h - 32, width: 44, height: 22)
        tuneButton.frame = CGRect(x: logsButton.frame.minX - 48, y: h - 32, width: 44, height: 22)
        statusDot.frame = CGRect(x: pad, y: h - 25.5, width: 9, height: 9)
        let statusMaxW = max(90, tuneButton.frame.minX - (pad + 15) - 6)
        statusLabel.frame = CGRect(x: pad + 15, y: h - 30, width: statusMaxW, height: 18)

        // Biometrics row: Radar (left) + 3 bars (right)
        let bioTop = h - 44
        let radarSize: CGFloat = 94
        radarView.frame = CGRect(x: pad, y: bioTop - radarSize, width: radarSize, height: radarSize)

        let barsX = pad + radarSize + 14
        let barsW = w - barsX - pad

        leanLabel.frame = CGRect(x: barsX, y: bioTop - 16, width: barsW, height: 15)
        leanBar.frame = CGRect(x: barsX, y: bioTop - 27, width: barsW, height: 7)

        duckLabel.frame = CGRect(x: barsX, y: bioTop - 48, width: barsW, height: 15)
        duckBar.frame = CGRect(x: barsX, y: bioTop - 59, width: barsW, height: 7)

        tiltLabel.frame = CGRect(x: barsX, y: bioTop - 80, width: barsW, height: 15)
        tiltBar.frame = CGRect(x: barsX, y: bioTop - 91, width: barsW, height: 7)

        telemetryLabel.frame = CGRect(x: pad, y: bioTop - radarSize - 21, width: w - pad * 2, height: 14)

        let drawerTop = bioTop - radarSize - 30
        dividerView.frame = CGRect(x: pad, y: drawerTop, width: w - pad * 2, height: 1)

        let drawerRect = CGRect(x: 0, y: 0, width: w, height: max(0, drawerTop - 2))
        tuneDrawer.frame = drawerRect
        logsDrawer.frame = drawerRect

        if activeDrawer == .tune {
            layoutTuneDrawer(w: w, dh: drawerRect.height, pad: pad)
        } else if activeDrawer == .logs {
            layoutLogsDrawer(w: w, dh: drawerRect.height, pad: pad)
        }
    }

    private func layoutTuneDrawer(w: CGFloat, dh: CGFloat, pad: CGFloat) {
        let labelW: CGFloat = 76
        let ctrlX = pad + labelW + 6
        let ctrlW = w - ctrlX - pad

        // Row 1: Alert Style + Preview
        let r1 = dh - 28
        styleTitle.frame = CGRect(x: pad, y: r1 + 2, width: labelW, height: 16)
        previewButton.frame = CGRect(x: w - pad - 68, y: r1 - 1, width: 68, height: 22)
        stylePopup.frame = CGRect(x: ctrlX, y: r1 - 1, width: previewButton.frame.minX - ctrlX - 6, height: 22)

        // Row 2: Color Swatches + Custom…
        let r2 = dh - 62
        colorTitle.frame = CGRect(x: pad, y: r2 + 3, width: labelW, height: 16)
        let swatchSize: CGFloat = 20
        let swatchSpacing: CGFloat = 6
        for (idx, btn) in swatchButtons.enumerated() {
            let x = ctrlX + CGFloat(idx) * (swatchSize + swatchSpacing)
            btn.frame = CGRect(x: x, y: r2 + 1, width: swatchSize, height: swatchSize)
        }
        let customX = ctrlX + CGFloat(swatchButtons.count) * (swatchSize + swatchSpacing) + 2
        customColorButton.frame = CGRect(x: customX, y: r2, width: max(64, w - pad - customX), height: 22)

        // Row 3: 3-Tier Meter Palette + 3 live preview dots
        let r3 = dh - 96
        meterModeTitle.frame = CGRect(x: pad, y: r3 + 2, width: labelW, height: 16)
        tierPreviewDots.frame = CGRect(x: w - pad - 44, y: r3 + 2, width: 44, height: 18)
        meterModeSegmented.frame = CGRect(x: ctrlX, y: r3 - 1, width: tierPreviewDots.frame.minX - ctrlX - 6, height: 22)

        // Row 4: Strength Slider
        let r4 = dh - 130
        strengthTitle.frame = CGRect(x: pad, y: r4 + 2, width: labelW, height: 16)
        strengthValueLabel.frame = CGRect(x: w - pad - 36, y: r4 + 2, width: 36, height: 16)
        strengthSlider.frame = CGRect(x: ctrlX, y: r4, width: strengthValueLabel.frame.minX - ctrlX - 6, height: 20)

        // Row 5: Sensitivity Segmented Control
        let r5 = dh - 164
        sensTitle.frame = CGRect(x: pad, y: r5 + 2, width: labelW, height: 16)
        sensSegmented.frame = CGRect(x: ctrlX, y: r5 - 1, width: ctrlW, height: 22)

        // Row 6: Hold Duration Segmented Control
        let r6 = dh - 198
        holdTitle.frame = CGRect(x: pad, y: r6 + 2, width: labelW, height: 16)
        holdSegmented.frame = CGRect(x: ctrlX, y: r6 - 1, width: ctrlW, height: 22)
    }

    private func layoutLogsDrawer(w: CGFloat, dh: CGFloat, pad: CGFloat) {
        let footerH: CGFloat = 24
        clearLogsButton.frame = CGRect(x: w - pad - 46, y: 8, width: 46, height: 20)
        copyLogsButton.frame = CGRect(x: clearLogsButton.frame.minX - 50, y: 8, width: 46, height: 20)
        logsCountLabel.frame = CGRect(x: pad, y: 10, width: copyLogsButton.frame.minX - pad - 8, height: 16)

        let scrollY: CGFloat = footerH + 12
        let scrollH = max(40, dh - scrollY - 8)
        logsScrollView.frame = CGRect(x: pad, y: scrollY, width: w - pad * 2, height: scrollH)
        logsTextView.minSize = NSSize(width: 0, height: scrollH)
        logsTextView.frame.size.width = logsScrollView.contentSize.width
    }

    func apply(config: LiveMeterConfig) {
        let previousDrawer = self.activeDrawer
        self.currentAppearance = config.appearance
        self.activeDrawer = config.activeDrawer
        self.latestTracesForCopy = config.traces

        let palette = config.appearance.meterPalette
        let goodColor = palette.good.nsColor
        let warnColor = palette.warning.nsColor
        let critColor = palette.critical.nsColor

        tuneButton.state = (config.activeDrawer == .tune) ? .on : .off
        logsButton.state = (config.activeDrawer == .logs) ? .on : .off
        dividerView.isHidden = (config.activeDrawer == .none)
        tuneDrawer.isHidden = (config.activeDrawer != .tune)
        logsDrawer.isHidden = (config.activeDrawer != .logs)

        // Overall 3-tier severity state for header dot, headline, radar, and border
        let leanProg = config.metrics?.distanceProgress ?? 0
        let duckProg = config.metrics?.duckProgress ?? 0
        let tiltProg = config.metrics?.pitchProgress ?? 0
        let peakProg = max(leanProg, max(duckProg, tiltProg))

        let overallTier: SeverityTier = {
            if config.state.isAlerting { return .critical }
            if case .confirming = config.state { return .warning }
            if case .calibrating = config.state { return .warning }
            return SeverityTier.from(progress: peakProg)
        }()
        let overallColor = palette.color(for: overallTier).nsColor

        statusLabel.stringValue = config.state.plainEnglishStatus
        statusLabel.textColor = (overallTier == .good) ? .labelColor : overallColor
        statusDot.layer?.backgroundColor = overallColor.cgColor
        layer?.borderColor = (overallTier == .good
            ? NSColor.separatorColor
            : overallColor.withAlphaComponent(overallTier == .critical ? 0.80 : 0.55)).cgColor

        // Live 3-tier bars
        let leanPct = config.metrics?.distanceChangePercent ?? 0
        let leanThreshPct = Int(round((config.sensitivity.distanceRatioThreshold - 1.0) * 100.0))
        let leanSign = leanPct >= 0 ? "+" : ""
        leanLabel.stringValue = String(format: "Lean-In: %@%.0f%%  (limit +%d%%)", leanSign, leanPct, leanThreshPct)
        leanBar.update(progress: leanProg, palette: palette)

        let dropPct = (config.metrics?.verticalDrop ?? 0) * 100.0
        let dropThreshPct = Int(round(config.sensitivity.verticalDropThreshold * 100.0))
        if config.metrics?.faceLostAfterDuck == true {
            duckLabel.stringValue = "Duck / Drop: face below frame!"
        } else if config.metrics?.clippedBottomEdge == true {
            duckLabel.stringValue = String(format: "Duck / Drop: %.0f%% (bottom edge!)", dropPct)
        } else {
            duckLabel.stringValue = String(format: "Duck / Drop: %.0f%%  (limit %d%%)", dropPct, dropThreshPct)
        }
        duckBar.update(progress: duckProg, palette: palette)

        let tiltDeg = config.metrics?.pitchDeltaDeg ?? 0
        let tiltThreshDeg = Int(round(config.sensitivity.pitchDeltaThresholdRad * 180.0 / .pi))
        tiltLabel.stringValue = String(format: "Head Tilt: %+.0f°  (limit +%d°)", tiltDeg, tiltThreshDeg)
        tiltBar.update(progress: tiltProg, palette: palette)

        // 2D Posture Radar colored by exact 3-tier severity palette
        radarView.update(
            leanProgress: leanProg,
            verticalDropNorm: (config.metrics?.verticalDrop ?? 0) / max(0.01, config.sensitivity.verticalDropThreshold),
            yawDeg: config.metrics?.yawDeg ?? 0,
            overallTier: overallTier,
            palette: palette
        )

        // Footer telemetry
        var footerParts = [config.scheduleLabel]
        if let lid = config.metrics?.lidAngleDeg {
            footerParts.append(String(format: "Lid %.0f°", lid))
        }
        if let ms = config.metrics?.inferenceMs, ms > 0 {
            footerParts.append(String(format: "ANE %.1f ms", ms))
        }
        footerParts.append("Drag to move")
        telemetryLabel.stringValue = footerParts.joined(separator: " · ")

        // Sync Tune controls only when Tune drawer is active
        if config.activeDrawer == .tune {
            if let styleIdx = AlertStyle.allCases.firstIndex(of: config.alertStyle) {
                stylePopup.selectItem(at: styleIdx)
            }
            for swatch in swatchButtons {
                swatch.isSelectedSwatch = (config.appearance.preset == swatch.preset)
            }
            customColorButton.title = (config.appearance.preset == .custom)
                ? config.appearance.resolvedRGB.hexString
                : "Custom…"

            if let modeIdx = MeterColorMode.allCases.firstIndex(of: config.appearance.meterColorMode) {
                meterModeSegmented.selectedSegment = modeIdx
            }
            tierPreviewDots.update(good: goodColor, warning: warnColor, critical: critColor)

            strengthSlider.doubleValue = config.appearance.intensity
            strengthValueLabel.stringValue = "\(Int(round(config.appearance.intensity * 100.0)))%"

            if let sensIdx = SensitivityPreset.allCases.firstIndex(of: config.sensitivity) {
                sensSegmented.selectedSegment = sensIdx
            }
            if let holdIdx = HoldDuration.allCases.firstIndex(of: config.holdDuration) {
                holdSegmented.selectedSegment = holdIdx
            }
        }

        needsLayout = true

        // Layout drawer frames BEFORE rendering traces so logsScrollView has real width/height for bottom scrolling.
        if config.activeDrawer == .logs {
            layoutSubtreeIfNeeded()
            renderTracesIfNeeded(
                traces: config.traces,
                palette: palette,
                mode: config.appearance.meterColorMode,
                primaryHex: config.appearance.resolvedRGB.hexString,
                forceScrollToBottom: (previousDrawer != .logs)
            )
        }
    }

    private func renderTracesIfNeeded(
        traces: [DecisionTraceEntry],
        palette: ThreeTierPalette,
        mode: MeterColorMode,
        primaryHex: String,
        forceScrollToBottom: Bool
    ) {
        let newestID = traces.last?.id ?? 0
        if !forceScrollToBottom
            && newestID == lastRenderedTraceID
            && traces.count == lastRenderedTraceCount
            && mode == lastRenderedPaletteMode
            && primaryHex == lastRenderedPrimaryHex {
            return
        }

        // Preserve user's text selection while inspecting logs instead of yanking it away every 0.4s.
        if !forceScrollToBottom && logsTextView.selectedRange().length > 0 {
            return
        }

        let clipBounds = logsScrollView.contentView.bounds
        let docHeight = logsTextView.bounds.height
        let wasNearBottom = forceScrollToBottom || (docHeight <= clipBounds.height) || ((clipBounds.maxY) >= (docHeight - 28.0))
        let savedOrigin = clipBounds.origin

        lastRenderedTraceID = newestID
        lastRenderedTraceCount = traces.count
        lastRenderedPaletteMode = mode
        lastRenderedPrimaryHex = primaryHex

        logsCountLabel.stringValue = "\(traces.count) decision traces (ring max 80)"

        let attr = NSMutableAttributedString()
        let monoFont = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
        let boldMono = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold)
        let timeColor = NSColor.tertiaryLabelColor
        let bodyColor = NSColor.labelColor.withAlphaComponent(0.90)

        if traces.isEmpty {
            attr.append(NSAttributedString(
                string: "Waiting for posture evaluations…",
                attributes: [.font: monoFont, .foregroundColor: timeColor]
            ))
        } else {
            for (idx, entry) in traces.enumerated() {
                if idx > 0 { attr.append(NSAttributedString(string: "\n")) }
                let ts = Self.timeFormatter.string(from: entry.timestamp)
                let paddedTag = entry.tag.padding(toLength: 5, withPad: " ", startingAt: 0)
                let tagColor = palette.color(for: entry.tier).nsColor

                attr.append(NSAttributedString(string: "\(ts) ", attributes: [.font: monoFont, .foregroundColor: timeColor]))
                attr.append(NSAttributedString(string: "[\(paddedTag)] ", attributes: [.font: boldMono, .foregroundColor: tagColor]))
                attr.append(NSAttributedString(string: entry.message, attributes: [.font: monoFont, .foregroundColor: bodyColor]))
            }
        }

        logsTextView.textStorage?.setAttributedString(attr)
        if let layoutMgr = logsTextView.layoutManager, let container = logsTextView.textContainer {
            layoutMgr.ensureLayout(for: container)
        }
        if wasNearBottom {
            logsTextView.scrollToEndOfDocument(nil)
        } else {
            logsScrollView.contentView.scroll(to: savedOrigin)
            logsScrollView.reflectScrolledClipView(logsScrollView.contentView)
        }
    }

    // MARK: - Actions

    @objc private func handleClose() { onClose?() }
    @objc private func handleCalibrate() { onCalibrate?() }
    @objc private func handlePreview() { onPreviewAlert?() }

    @objc private func handleToggleTune() {
        let next: LiveMeterDrawer = (activeDrawer == .tune) ? .none : .tune
        onDrawerChanged?(next)
    }

    @objc private func handleToggleLogs() {
        let next: LiveMeterDrawer = (activeDrawer == .logs) ? .none : .logs
        onDrawerChanged?(next)
    }

    @objc private func handleStylePopup() {
        let idx = stylePopup.indexOfSelectedItem
        guard idx >= 0 && idx < AlertStyle.allCases.count else { return }
        onAlertStyleChanged?(AlertStyle.allCases[idx])
    }

    @objc private func handleSwatchTap(_ sender: ColorSwatchButton) {
        var next = currentAppearance
        next.preset = sender.preset
        onAppearanceChanged?(next)
    }

    @objc private func handleCustomColorTap() {
        onOpenCustomColor?(currentAppearance)
    }

    @objc func colorPanelDidChange(_ sender: NSColorPanel) {
        guard let rgbColor = sender.color.usingColorSpace(.sRGB) else { return }
        let rgb = AlertRGB(
            r: Double(rgbColor.redComponent),
            g: Double(rgbColor.greenComponent),
            b: Double(rgbColor.blueComponent)
        )
        var next = currentAppearance
        next.preset = .custom
        next.customHex = rgb.hexString
        onAppearanceChanged?(next)
    }

    @objc private func handleMeterModeSegmented() {
        let idx = meterModeSegmented.selectedSegment
        guard idx >= 0 && idx < MeterColorMode.allCases.count else { return }
        var next = currentAppearance
        next.meterColorMode = MeterColorMode.allCases[idx]
        onAppearanceChanged?(next)
    }

    @objc private func handleStrengthSlider() {
        var next = currentAppearance
        next.intensity = min(1.0, max(0.25, strengthSlider.doubleValue))
        strengthValueLabel.stringValue = "\(Int(round(next.intensity * 100.0)))%"
        onAppearanceChanged?(next)
    }

    @objc private func handleSensSegmented() {
        let idx = sensSegmented.selectedSegment
        guard idx >= 0 && idx < SensitivityPreset.allCases.count else { return }
        onSensitivityChanged?(SensitivityPreset.allCases[idx])
    }

    @objc private func handleHoldSegmented() {
        let idx = holdSegmented.selectedSegment
        guard idx >= 0 && idx < HoldDuration.allCases.count else { return }
        onHoldDurationChanged?(HoldDuration.allCases[idx])
    }

    @objc private func handleCopyLogs() {
        let lines = latestTracesForCopy.map { entry in
            let ts = Self.timeFormatter.string(from: entry.timestamp)
            return "\(ts) [\(entry.tag)] \(entry.message)"
        }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines, forType: .string)
    }

    @objc private func handleClearLogs() {
        onClearTraces?()
    }
}

// MARK: - 2D Live Posture Radar (3-Tier Colored)

private final class PostureRadarView: NSView {
    private var leanProgress: Double = 0
    private var verticalDropNorm: Double = 0
    private var yawDeg: Double = 0
    private var overallTier: SeverityTier = .good
    private var palette = ThreeTierPalette.resolve(mode: .trafficLight, primary: AlertRGB(r: 1, g: 0.55, b: 0.12))

    override var isOpaque: Bool { false }

    func update(
        leanProgress: Double,
        verticalDropNorm: Double,
        yawDeg: Double,
        overallTier: SeverityTier,
        palette: ThreeTierPalette
    ) {
        self.leanProgress = leanProgress
        self.verticalDropNorm = verticalDropNorm
        self.yawDeg = yawDeg
        self.overallTier = overallTier
        self.palette = palette
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let rect = bounds.insetBy(dx: 1, dy: 1)

        let bgPath = CGPath(roundedRect: rect, cornerWidth: 12, cornerHeight: 12, transform: nil)
        ctx.addPath(bgPath)
        ctx.setFillColor(NSColor.labelColor.withAlphaComponent(0.06).cgColor)
        ctx.fillPath()
        ctx.addPath(bgPath)
        ctx.setStrokeColor(NSColor.separatorColor.withAlphaComponent(0.45).cgColor)
        ctx.setLineWidth(1)
        ctx.strokePath()

        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let outerR = min(bounds.width, bounds.height) * 0.40
        let targetR = outerR * 0.56

        // Crosshairs
        ctx.setStrokeColor(NSColor.labelColor.withAlphaComponent(0.10).cgColor)
        ctx.setLineWidth(0.8)
        ctx.move(to: CGPoint(x: center.x - outerR, y: center.y))
        ctx.addLine(to: CGPoint(x: center.x + outerR, y: center.y))
        ctx.move(to: CGPoint(x: center.x, y: center.y - outerR))
        ctx.addLine(to: CGPoint(x: center.x, y: center.y + outerR))
        ctx.strokePath()

        // Outer reference ring (dashed)
        ctx.saveGState()
        ctx.setLineDash(phase: 0, lengths: [3, 3])
        ctx.setStrokeColor(NSColor.labelColor.withAlphaComponent(0.16).cgColor)
        ctx.strokeEllipse(in: CGRect(x: center.x - outerR, y: center.y - outerR, width: outerR * 2, height: outerR * 2))
        ctx.restoreGState()

        // Target zone ring colored by current 3-tier severity
        let tierColor = palette.color(for: overallTier).nsColor
        ctx.setFillColor(tierColor.withAlphaComponent(0.11).cgColor)
        ctx.fillEllipse(in: CGRect(x: center.x - targetR, y: center.y - targetR, width: targetR * 2, height: targetR * 2))
        ctx.setStrokeColor(tierColor.withAlphaComponent(0.60).cgColor)
        ctx.setLineWidth(1.2)
        ctx.strokeEllipse(in: CGRect(x: center.x - targetR, y: center.y - targetR, width: targetR * 2, height: targetR * 2))

        // Live head orb
        let clampedX = max(-1.0, min(1.0, yawDeg / 35.0))
        let clampedY = max(-1.15, min(1.15, -verticalDropNorm * 0.72))
        let orbCenter = CGPoint(
            x: center.x + CGFloat(clampedX) * outerR * 0.78,
            y: center.y + CGFloat(clampedY) * outerR * 0.80
        )

        let baseOrbR: CGFloat = 6.5
        let orbR = baseOrbR + CGFloat(max(0.0, min(1.2, leanProgress))) * 5.0

        // Soft orb halo
        let haloR = orbR * 1.9
        ctx.setFillColor(tierColor.withAlphaComponent(0.24).cgColor)
        ctx.fillEllipse(in: CGRect(x: orbCenter.x - haloR, y: orbCenter.y - haloR, width: haloR * 2, height: haloR * 2))

        // Crisp orb core
        ctx.setFillColor(tierColor.cgColor)
        ctx.fillEllipse(in: CGRect(x: orbCenter.x - orbR, y: orbCenter.y - orbR, width: orbR * 2, height: orbR * 2))
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.85).cgColor)
        ctx.setLineWidth(1.2)
        ctx.strokeEllipse(in: CGRect(x: orbCenter.x - orbR, y: orbCenter.y - orbR, width: orbR * 2, height: orbR * 2))
    }
}

// MARK: - 3-Tier Preview Dots (Good · Warn · Alert)

private final class TierPreviewDotsView: NSView {
    private var colors: [NSColor] = [.systemGreen, .systemYellow, .systemRed]

    override var isOpaque: Bool { false }

    func update(good: NSColor, warning: NSColor, critical: NSColor) {
        colors = [good, warning, critical]
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let d: CGFloat = 10
        let gap: CGFloat = 5
        let startX = (bounds.width - (d * 3 + gap * 2)) / 2.0
        let y = (bounds.height - d) / 2.0
        for (i, c) in colors.enumerated() {
            let rect = CGRect(x: startX + CGFloat(i) * (d + gap), y: y, width: d, height: d)
            ctx.setFillColor(c.cgColor)
            ctx.fillEllipse(in: rect)
            ctx.setStrokeColor(NSColor.labelColor.withAlphaComponent(0.22).cgColor)
            ctx.setLineWidth(0.7)
            ctx.strokeEllipse(in: rect)
        }
    }
}

// MARK: - Tactile Color Swatch Button

private final class ColorSwatchButton: NSButton {
    let preset: AlertColorPreset
    var isSelectedSwatch: Bool = false {
        didSet { needsDisplay = true }
    }

    init(preset: AlertColorPreset) {
        self.preset = preset
        super.init(frame: .zero)
        isBordered = false
        title = ""
        bezelStyle = .regularSquare
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override var mouseDownCanMoveWindow: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let color = (AlertRGB.fromHex(preset.defaultHex) ?? AlertRGB(r: 1, g: 0.55, b: 0.12)).nsColor
        let outer = bounds.insetBy(dx: 1.5, dy: 1.5)
        let inner = bounds.insetBy(dx: isSelectedSwatch ? 4.0 : 2.5, dy: isSelectedSwatch ? 4.0 : 2.5)

        if isSelectedSwatch {
            ctx.setStrokeColor(NSColor.labelColor.withAlphaComponent(0.92).cgColor)
            ctx.setLineWidth(1.8)
            ctx.strokeEllipse(in: outer)
        } else {
            ctx.setStrokeColor(NSColor.labelColor.withAlphaComponent(0.20).cgColor)
            ctx.setLineWidth(0.8)
            ctx.strokeEllipse(in: inner)
        }

        ctx.setFillColor(color.cgColor)
        ctx.fillEllipse(in: inner)
    }
}

// MARK: - Studio Meter Bar View (3-Tier Colored)

private final class StudioMeterBarView: NSView {
    private var progress: Double = 0
    private var palette = ThreeTierPalette.resolve(mode: .trafficLight, primary: AlertRGB(r: 1, g: 0.55, b: 0.12))

    override var isOpaque: Bool { false }

    func update(progress: Double, palette: ThreeTierPalette) {
        self.progress = progress
        self.palette = palette
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let radius = bounds.height / 2.0
        let bgPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
        ctx.addPath(bgPath)
        ctx.setFillColor(NSColor.labelColor.withAlphaComponent(0.14).cgColor)
        ctx.fillPath()

        let clamped = max(0.0, min(1.0, progress))
        if clamped > 0.01 {
            let fillRect = CGRect(x: 0, y: 0, width: bounds.width * CGFloat(clamped), height: bounds.height)
            let fillRadius = min(radius, fillRect.width / 2.0)
            let fillPath = CGPath(roundedRect: fillRect, cornerWidth: fillRadius, cornerHeight: fillRadius, transform: nil)
            let tier = SeverityTier.from(progress: progress)
            ctx.addPath(fillPath)
            ctx.setFillColor(palette.color(for: tier).nsColor.cgColor)
            ctx.fillPath()
        }
    }
}
