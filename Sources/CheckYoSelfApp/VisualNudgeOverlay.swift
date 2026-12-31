import AppKit
import QuartzCore
import CheckYoSelfCore

extension AlertRGB {
    var nsColor: NSColor {
        NSColor(srgbRed: CGFloat(r), green: CGFloat(g), blue: CGFloat(b), alpha: 1.0)
    }
}

/// Pure public-API, click-through peripheral nudge overlay supporting 6 custom-color visual styles
/// with CoreAnimation breathing effects. Strictly closes and releases its full-screen `NSWindow`
/// when posture is good/paused so WindowServer performs 0 GPU compositing passes AND macOS reclaims
/// the full-screen Retina `IOSurface` immediately.
@MainActor
final class VisualNudgeOverlay {
    private var window: NSWindow?
    private var effectCanvas: AlertEffectCanvasView?
    private var blurView: NSVisualEffectView?
    private var pillLabel: NSTextField?
    private var pillDot: NSView?
    private var pillContainer: NSVisualEffectView?
    private var hideGeneration: UInt64 = 0
    private var screenObserver: NSObjectProtocol?

    private(set) var isWindowOrderedIn: Bool = false

    init() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.repositionToActiveScreen()
            }
        }
    }

    /// Shows or live-updates a non-blocking peripheral posture nudge with the chosen style, color, and strength.
    func showAlert(
        style: AlertStyle,
        appearance: AlertAppearance,
        issue: PostureIssue,
        severity: Double
    ) {
        guard style != .menuBarOnly else {
            hideImmediately()
            return
        }
        ensureWindow()
        guard let window else { return }

        hideGeneration &+= 1
        repositionToActiveScreen()

        let accent = appearance.resolvedRGB.nsColor
        let userStrength = CGFloat(appearance.intensity)
        let severityScale = CGFloat(0.55 + 0.45 * max(0.0, min(1.0, severity)))
        let effectiveIntensity = min(1.0, max(0.18, userStrength * severityScale))

        pillLabel?.stringValue = issue.headline
        pillDot?.layer?.backgroundColor = accent.cgColor
        pillContainer?.layer?.borderColor = accent.withAlphaComponent(0.72).cgColor
        pillContainer?.isHidden = false
        layoutSubviews(in: window.contentView?.bounds ?? .zero)

        let shouldBlur = (style == .progressiveBlur)
        blurView?.isHidden = !shouldBlur
        blurView?.alphaValue = shouldBlur ? min(0.84, 0.30 + 0.54 * effectiveIntensity) : 0.0

        effectCanvas?.isHidden = false
        effectCanvas?.configure(
            style: style,
            color: accent,
            intensity: effectiveIntensity
        )

        if !isWindowOrderedIn {
            window.alphaValue = 0.0
            window.orderFrontRegardless()
            isWindowOrderedIn = true
        }

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.32
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            window.animator().alphaValue = 1.0
        }
    }

    /// Shows a tiny, unobtrusive top-center status toast during 2-second calibration (no edge glow or blur).
    func showCalibrationPill(message: String, appearance: AlertAppearance = AlertAppearance()) {
        ensureWindow()
        guard let window else { return }

        hideGeneration &+= 1
        repositionToActiveScreen()

        let accent = appearance.resolvedRGB.nsColor
        effectCanvas?.stopBreathing()
        effectCanvas?.isHidden = true
        blurView?.isHidden = true
        pillContainer?.isHidden = false
        pillDot?.layer?.backgroundColor = accent.cgColor
        pillContainer?.layer?.borderColor = accent.withAlphaComponent(0.60).cgColor
        pillLabel?.stringValue = message
        layoutSubviews(in: window.contentView?.bounds ?? .zero)

        if !isWindowOrderedIn {
            window.alphaValue = 0.0
            window.orderFrontRegardless()
            isWindowOrderedIn = true
        }

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            window.animator().alphaValue = 1.0
        }
    }

    /// Smoothly clears the alert in <220ms, then closes & releases the full-screen NSWindow
    /// so WindowServer drops to 0% GPU compositing AND macOS reclaims the Retina IOSurface immediately.
    func hide() {
        guard isWindowOrderedIn, let window else { return }
        hideGeneration &+= 1
        let gen = hideGeneration

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            window.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.hideGeneration == gen else { return }
                self.destroyWindow()
            }
        })
    }

    func hideImmediately() {
        hideGeneration &+= 1
        destroyWindow()
    }

    private func destroyWindow() {
        effectCanvas?.stopBreathing()
        if let win = window {
            win.alphaValue = 0.0
            win.orderOut(nil)
            win.contentView = nil
            win.close()
        }
        window = nil
        effectCanvas = nil
        blurView = nil
        pillLabel = nil
        pillDot = nil
        pillContainer = nil
        isWindowOrderedIn = false
    }

    // MARK: - Window Construction

    private func ensureWindow() {
        if window != nil { return }
        let frame = targetScreenFrame()

        let win = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.ignoresMouseEvents = true
        win.level = .statusBar
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        win.isReleasedWhenClosed = false

        let root = NSView(frame: CGRect(origin: .zero, size: frame.size))
        root.autoresizingMask = [.width, .height]

        let blur = NSVisualEffectView(frame: root.bounds)
        blur.autoresizingMask = [.width, .height]
        blur.blendingMode = .behindWindow
        blur.material = .hudWindow
        blur.state = .active
        blur.isHidden = true
        root.addSubview(blur)

        let canvas = AlertEffectCanvasView(frame: root.bounds)
        canvas.autoresizingMask = [.width, .height]
        canvas.isHidden = true
        root.addSubview(canvas)

        let pill = NSVisualEffectView()
        pill.material = .hudWindow
        pill.blendingMode = .behindWindow
        pill.state = .active
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 18
        pill.layer?.masksToBounds = true
        pill.layer?.borderWidth = 1.2

        let dot = NSView(frame: CGRect(x: 14, y: 13, width: 10, height: 10))
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 5
        pill.addSubview(dot)

        let label = NSTextField(labelWithString: "")
        label.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        label.textColor = .labelColor
        label.alignment = .left
        label.lineBreakMode = .byTruncatingTail
        pill.addSubview(label)
        root.addSubview(pill)

        win.contentView = root
        self.window = win
        self.blurView = blur
        self.effectCanvas = canvas
        self.pillContainer = pill
        self.pillDot = dot
        self.pillLabel = label
    }

    private func targetScreenFrame() -> NSRect {
        let mouseLocation = NSEvent.mouseLocation
        if let active = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) }) {
            return active.frame
        }
        return NSScreen.main?.frame ?? NSScreen.screens.first?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }

    private func repositionToActiveScreen() {
        guard let window else { return }
        let frame = targetScreenFrame()
        if window.frame != frame {
            window.setFrame(frame, display: false)
        }
        if let bounds = window.contentView?.bounds {
            layoutSubviews(in: bounds)
        }
    }

    private func layoutSubviews(in bounds: CGRect) {
        if let pill = pillContainer, let label = pillLabel, let dot = pillDot {
            label.sizeToFit()
            let pillWidth = max(224, min(bounds.width - 80, label.frame.width + 52))
            let pillHeight: CGFloat = 36
            let x = (bounds.width - pillWidth) / 2.0
            let y = bounds.height - pillHeight - 54
            pill.frame = CGRect(x: x, y: y, width: pillWidth, height: pillHeight)
            dot.frame = CGRect(x: 15, y: (pillHeight - 10) / 2.0, width: 10, height: 10)
            label.frame = CGRect(
                x: 32,
                y: (pillHeight - label.frame.height) / 2.0 - 1,
                width: pillWidth - 46,
                height: label.frame.height + 2
            )
        }
    }
}

/// Renders all 6 custom-color alert effects cleanly in CoreGraphics + hardware CoreAnimation breathing.
private final class AlertEffectCanvasView: NSView {
    private var style: AlertStyle = .edgeVignette
    private var accentColor: NSColor = .systemOrange
    private var intensity: CGFloat = 0.72
    private var isBreathing: Bool = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override var isOpaque: Bool { false }

    func configure(style: AlertStyle, color: NSColor, intensity: CGFloat) {
        self.style = style
        self.accentColor = color
        self.intensity = intensity
        needsDisplay = true

        switch style {
        case .neonFrame, .topBeam, .cornerBeacons:
            startBreathingIfNeeded()
        case .edgeVignette, .progressiveBlur, .cinemaDim, .menuBarOnly:
            stopBreathing()
        }
    }

    private func startBreathingIfNeeded() {
        guard !isBreathing, let layer else { return }
        isBreathing = true
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 0.62
        pulse.toValue = 1.0
        pulse.duration = 1.35
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(pulse, forKey: "checkyoself.breathe")
    }

    func stopBreathing() {
        isBreathing = false
        layer?.removeAnimation(forKey: "checkyoself.breathe")
        layer?.opacity = 1.0
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)

        switch style {
        case .edgeVignette:
            drawEdgeVignette(in: ctx)
        case .neonFrame:
            drawNeonFrame(in: ctx)
        case .topBeam:
            drawTopHorizonBeam(in: ctx)
        case .cornerBeacons:
            drawCornerBeacons(in: ctx)
        case .progressiveBlur:
            drawSubtleColorTint(in: ctx)
        case .cinemaDim:
            drawCinemaFocusDim(in: ctx)
        case .menuBarOnly:
            break
        }
    }

    // 1. Soft Edge Glow (radial ambient perimeter + crisp rim)
    private func drawEdgeVignette(in ctx: CGContext) {
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let maxRadius = hypot(bounds.width, bounds.height) * 0.54
        let innerRadius = min(bounds.width, bounds.height) * 0.36
        let cs = CGColorSpaceCreateDeviceRGB()

        let c0 = accentColor.withAlphaComponent(0.0).cgColor
        let c1 = accentColor.withAlphaComponent(intensity * 0.20).cgColor
        let c2 = accentColor.withAlphaComponent(intensity * 0.72).cgColor
        guard let grad = CGGradient(colorsSpace: cs, colors: [c0, c1, c2] as CFArray, locations: [0.0, 0.72, 1.0]) else { return }
        ctx.drawRadialGradient(grad, startCenter: center, startRadius: innerRadius, endCenter: center, endRadius: maxRadius, options: [.drawsAfterEndLocation])

        let rim = bounds.insetBy(dx: 3, dy: 3)
        ctx.setStrokeColor(accentColor.withAlphaComponent(intensity * 0.85).cgColor)
        ctx.setLineWidth(6)
        ctx.stroke(rim)
    }

    // 2. Breathing Neon Frame (layered soft bloom + bright laser-sharp display border, zero screen tint)
    private func drawNeonFrame(in ctx: CGContext) {
        let insetRect = bounds.insetBy(dx: 7, dy: 7)
        let path = CGPath(roundedRect: insetRect, cornerWidth: 16, cornerHeight: 16, transform: nil)

        // Outer ambient bloom passes
        for (lineW, alpha) in [(26.0, 0.14), (16.0, 0.24), (9.0, 0.48)] as [(CGFloat, CGFloat)] {
            ctx.addPath(path)
            ctx.setStrokeColor(accentColor.withAlphaComponent(intensity * alpha).cgColor)
            ctx.setLineWidth(lineW)
            ctx.strokePath()
        }

        // Crisp luminous core
        ctx.addPath(path)
        ctx.setStrokeColor(accentColor.blended(withFraction: 0.35, of: .white)?.withAlphaComponent(intensity * 0.95).cgColor ?? accentColor.cgColor)
        ctx.setLineWidth(3.2)
        ctx.strokePath()
    }

    // 3. Top Horizon Beam (atmospheric light curtain glowing down from top bezel/notch)
    private func drawTopHorizonBeam(in ctx: CGContext) {
        let beamHeight = bounds.height * (0.16 + 0.10 * intensity)
        let cs = CGColorSpaceCreateDeviceRGB()
        let topColor = accentColor.withAlphaComponent(intensity * 0.78).cgColor
        let midColor = accentColor.withAlphaComponent(intensity * 0.26).cgColor
        let clearColor = accentColor.withAlphaComponent(0.0).cgColor

        guard let grad = CGGradient(colorsSpace: cs, colors: [topColor, midColor, clearColor] as CFArray, locations: [0.0, 0.42, 1.0]) else { return }
        ctx.drawLinearGradient(
            grad,
            start: CGPoint(x: bounds.midX, y: bounds.maxY),
            end: CGPoint(x: bounds.midX, y: bounds.maxY - beamHeight),
            options: []
        )

        // Bright thin horizon light bar along the very top bezel
        let barRect = CGRect(x: 0, y: bounds.maxY - 5, width: bounds.width, height: 5)
        ctx.setFillColor(accentColor.blended(withFraction: 0.4, of: .white)?.withAlphaComponent(intensity * 0.95).cgColor ?? accentColor.cgColor)
        ctx.fill(barRect)
    }

    // 4. Corner Beacons (4 optical viewfinder brackets glowing cleanly in display corners)
    private func drawCornerBeacons(in ctx: CGContext) {
        let margin: CGFloat = 18 + (1.0 - intensity) * 14
        let arm: CGFloat = 68 + intensity * 38
        let cornerR: CGFloat = 14

        let minX = bounds.minX + margin
        let maxX = bounds.maxX - margin
        let minY = bounds.minY + margin
        let maxY = bounds.maxY - margin

        let path = CGMutablePath()
        // Bottom-left
        path.move(to: CGPoint(x: minX, y: minY + arm))
        path.addArc(tangent1End: CGPoint(x: minX, y: minY), tangent2End: CGPoint(x: minX + arm, y: minY), radius: cornerR)
        path.addLine(to: CGPoint(x: minX + arm, y: minY))
        // Bottom-right
        path.move(to: CGPoint(x: maxX - arm, y: minY))
        path.addArc(tangent1End: CGPoint(x: maxX, y: minY), tangent2End: CGPoint(x: maxX, y: minY + arm), radius: cornerR)
        path.addLine(to: CGPoint(x: maxX, y: minY + arm))
        // Top-right
        path.move(to: CGPoint(x: maxX, y: maxY - arm))
        path.addArc(tangent1End: CGPoint(x: maxX, y: maxY), tangent2End: CGPoint(x: maxX - arm, y: maxY), radius: cornerR)
        path.addLine(to: CGPoint(x: maxX - arm, y: maxY))
        // Top-left
        path.move(to: CGPoint(x: minX + arm, y: maxY))
        path.addArc(tangent1End: CGPoint(x: minX, y: maxY), tangent2End: CGPoint(x: minX, y: maxY - arm), radius: cornerR)
        path.addLine(to: CGPoint(x: minX, y: maxY - arm))

        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        // Glow bloom passes
        for (lineW, alpha) in [(22.0, 0.16), (12.0, 0.34)] as [(CGFloat, CGFloat)] {
            ctx.addPath(path)
            ctx.setStrokeColor(accentColor.withAlphaComponent(intensity * alpha).cgColor)
            ctx.setLineWidth(lineW)
            ctx.strokePath()
        }

        // Sharp core bracket
        ctx.addPath(path)
        ctx.setStrokeColor(accentColor.blended(withFraction: 0.35, of: .white)?.withAlphaComponent(intensity * 0.96).cgColor ?? accentColor.cgColor)
        ctx.setLineWidth(4.5)
        ctx.strokePath()
    }

    // 5. Subtle accent wash layered over NSVisualEffectView blur
    private func drawSubtleColorTint(in ctx: CGContext) {
        ctx.setFillColor(accentColor.withAlphaComponent(intensity * 0.14).cgColor)
        ctx.fill(bounds)

        let rim = bounds.insetBy(dx: 2, dy: 2)
        ctx.setStrokeColor(accentColor.withAlphaComponent(intensity * 0.55).cgColor)
        ctx.setLineWidth(4)
        ctx.stroke(rim)
    }

    // 6. Cinema Focus Dim (dark theatrical edge vignette rimmed in user's accent color)
    private func drawCinemaFocusDim(in ctx: CGContext) {
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let maxRadius = hypot(bounds.width, bounds.height) * 0.56
        let innerRadius = min(bounds.width, bounds.height) * 0.28
        let cs = CGColorSpaceCreateDeviceRGB()

        let c0 = NSColor.black.withAlphaComponent(0.0).cgColor
        let c1 = NSColor.black.withAlphaComponent(intensity * 0.35).cgColor
        let c2 = NSColor.black.withAlphaComponent(intensity * 0.82).cgColor
        guard let darkGrad = CGGradient(colorsSpace: cs, colors: [c0, c1, c2] as CFArray, locations: [0.0, 0.60, 1.0]) else { return }
        ctx.drawRadialGradient(darkGrad, startCenter: center, startRadius: innerRadius, endCenter: center, endRadius: maxRadius, options: [.drawsAfterEndLocation])

        // Colored outer cinema rim
        let rim = bounds.insetBy(dx: 4, dy: 4)
        ctx.setStrokeColor(accentColor.withAlphaComponent(intensity * 0.72).cgColor)
        ctx.setLineWidth(8)
        ctx.stroke(rim)
    }
}
