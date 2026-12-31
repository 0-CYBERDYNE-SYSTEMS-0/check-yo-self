import Foundation

/// Pure, deterministic posture evaluation engine built around single-pass FaceRectangles + MacBook lid angle.
/// Catches: (1) leaning too close, (2) ducking/slumping down even while still looking UP at the screen,
/// (3) ducking down to/below the bottom edge of the camera while actively working, and (4) forward chin dip.
public struct PostureStateMachine: Sendable {
    public private(set) var state: PostureState
    public private(set) var baseline: CalibrationBaseline?
    public private(set) var latestMetrics: PostureMetricsSnapshot?
    public private(set) var decisionTraces: [DecisionTraceEntry] = []
    public var sensitivity: SensitivityPreset
    public var holdDuration: HoldDuration

    private var nextTraceID: UInt64 = 1
    private let maxDecisionTraces = 80
    private var calibrationSamples: [VisionSample] = []
    private var airPodsCalibrationSamples: [Double] = []
    private let calibrationSampleTarget = 4

    // Smoothed signals
    private var smoothedDistanceRatio: Double?
    private var smoothedVerticalDrop: Double?
    private var smoothedPitchDeltaRad: Double?
    private var lastObservedLowFace: Bool = false
    private var missingFaceSince: Date?
    private var missingFaceStartedMono: TimeInterval?
    private var confirmingStartedMono: TimeInterval?
    private var confirmingBelowTriggerMono: TimeInterval?

    // Typical MacBook Air uncropped vertical FOV (~50 deg) for lid-tilt pinhole projection.
    private static let assumedVerticalFOVRad: Double = 50.0 * .pi / 180.0
    private static let maxValidYawRad: Double = 36.0 * .pi / 180.0
    private static let maxValidRollRad: Double = 30.0 * .pi / 180.0
    private static let maxCalibrationYawRad: Double = 22.0 * .pi / 180.0
    private static let maxLidCompensationDeg: Double = 22.0
    private static let bottomEdgeClipThreshold: Double = 0.03

    public init(
        baseline: CalibrationBaseline? = nil,
        schedule: CheckSchedule = .smartPulse,
        sensitivity: SensitivityPreset = .normal,
        holdDuration: HoldDuration = .balanced
    ) {
        self.baseline = baseline
        self.sensitivity = sensitivity
        self.holdDuration = holdDuration
        let hasCal = baseline?.hasBaseline(for: schedule) ?? false
        self.state = hasCal ? .good : .uncalibrated
    }

    public mutating func clearDecisionTraces() {
        decisionTraces.removeAll(keepingCapacity: true)
    }

    public mutating func recordExternalTrace(tag: String, tier: SeverityTier, message: String, at timestamp: Date = Date()) {
        appendTrace(tag: tag, tier: tier, message: message, at: timestamp)
    }

    public mutating func beginCalibration() {
        calibrationSamples.removeAll(keepingCapacity: true)
        airPodsCalibrationSamples.removeAll(keepingCapacity: true)
        resetSmoothing()
        state = .calibrating(collected: 0, needed: calibrationSampleTarget)
        appendTrace(tag: "CAL", tier: .warning, message: "Started calibration (need \(calibrationSampleTarget) upright samples)", at: Date())
    }

    public mutating func cancelCalibration(for schedule: CheckSchedule, reason: String = "Calibration timed out", at timestamp: Date = Date()) {
        guard case .calibrating = state else { return }
        calibrationSamples.removeAll(keepingCapacity: true)
        airPodsCalibrationSamples.removeAll(keepingCapacity: true)
        resetSmoothing()
        let hasCal = baseline?.hasBaseline(for: schedule) ?? false
        state = hasCal ? .good : .uncalibrated
        appendTrace(tag: "CAL", tier: .warning, message: "\(reason) — restored \(hasCal ? "previous baseline" : "uncalibrated")", at: timestamp)
    }

    public mutating func setPaused(_ reason: PauseReason?, for schedule: CheckSchedule = .smartPulse) {
        if let reason {
            let changed = (state != .paused(reason))
            state = .paused(reason)
            if changed {
                appendTrace(tag: "GATE", tier: .good, message: reason.summary, at: Date())
            }
        } else {
            let wasPaused: Bool = if case .paused = state { true } else { false }
            resetSmoothing()
            let hasCal = baseline?.hasBaseline(for: schedule) ?? false
            state = hasCal ? .good : .uncalibrated
            if wasPaused {
                appendTrace(tag: "GATE", tier: .good, message: "Resumed monitoring (\(hasCal ? "good" : "uncalibrated"))", at: Date())
            }
        }
    }

    /// Reconciles `.good` vs `.uncalibrated` when switching between camera and AirPods modes
    /// without losing calibration from the other sensor.
    public mutating func reconcileSchedule(_ schedule: CheckSchedule) {
        if case .calibrating = state { return }
        if case .paused = state { return }
        let hasCal = baseline?.hasBaseline(for: schedule) ?? false
        if !hasCal {
            resetSmoothing()
            state = .uncalibrated
        } else if state == .uncalibrated {
            resetSmoothing()
            state = .good
        }
    }

    /// Resets smoothing and clears transient `.confirming`/`.alerting` state when the schedule changes.
    public mutating func didChangeSchedule(to schedule: CheckSchedule) {
        if case .calibrating = state { return }
        if case .paused = state { return }
        resetSmoothing()
        let hasCal = baseline?.hasBaseline(for: schedule) ?? false
        state = hasCal ? .good : .uncalibrated
        appendTrace(
            tag: "GATE",
            tier: .good,
            message: "Schedule changed to \(schedule.shortLabel) — reset active state (\(hasCal ? "good" : "uncalibrated"))",
            at: Date()
        )
    }

    public mutating func clearBaseline() {
        baseline = nil
        resetSmoothing()
        state = .uncalibrated
        appendTrace(tag: "CAL", tier: .warning, message: "Cleared calibration baseline", at: Date())
    }

    /// Predicts whether an incoming burst sample transitions this exact machine (including EMA state)
    /// into fast tracking, allowing zero-restart seamless burst promotion.
    public func wouldPromoteBurstToFastTracking(sample: VisionSample) -> Bool {
        var copy = self
        let next = copy.ingest(vision: sample, isBurstSample: true)
        return next.wantsFastTracking
    }

    @discardableResult
    public mutating func ingest(vision sample: VisionSample, isBurstSample: Bool, monotonicNow: TimeInterval? = nil) -> PostureState {
        if case .paused = state { return state }

        if case .calibrating = state {
            return ingestCalibration(sample)
        }

        guard let cameraBaseline = baseline?.camera else {
            state = .uncalibrated
            return state
        }

        let monoNow = monotonicNow ?? sample.timestamp.timeIntervalSinceReferenceDate

        // Pose-validity and glance / side-monitor filter: do not trigger or reset recovery timer on invalid pose or turns.
        if !sample.hasValidPose || abs(sample.yawRad) > Self.maxValidYawRad || abs(sample.rollRad) > Self.maxValidRollRad {
            let reason: String
            if !sample.hasValidPose {
                reason = "Invalid pose ignored"
            } else {
                let yawD = Int(round(sample.yawRad * 180.0 / .pi))
                let rollD = Int(round(sample.rollRad * 180.0 / .pi))
                reason = "Glance ignored (yaw \(yawD)°, roll \(rollD)°)"
            }
            if state.wantsFastTracking {
                if let sinceMono = missingFaceStartedMono {
                    if monoNow - sinceMono >= 4.0 {
                        resetSmoothing()
                        state = .good
                        appendTrace(tag: "SKIP", tier: .good, message: "\(reason) for 4s — cleared active alert", at: sample.timestamp)
                        return state
                    }
                } else {
                    missingFaceSince = sample.timestamp
                    missingFaceStartedMono = monoNow
                }
            }
            appendTrace(tag: "SKIP", tier: .good, message: reason, at: sample.timestamp)
            return state
        }

        missingFaceSince = nil
        missingFaceStartedMono = nil

        let eval = evaluateRaw(sample: sample, baseline: cameraBaseline)

        // Responsive on spaced burst checks (no artificial lag!); smooth on 2 Hz stream.
        let alpha = isBurstSample ? 0.90 : 0.55
        let distRatio = ema(previous: smoothedDistanceRatio, current: eval.distanceRatio, alpha: alpha)
        let vDrop = ema(previous: smoothedVerticalDrop, current: eval.verticalDrop, alpha: alpha)
        let pDelta = ema(previous: smoothedPitchDeltaRad, current: eval.pitchDeltaRad, alpha: alpha)
        smoothedDistanceRatio = distRatio
        smoothedVerticalDrop = vDrop
        smoothedPitchDeltaRad = pDelta

        let clippedBottom = sample.faceMinY <= Self.bottomEdgeClipThreshold && vDrop > 0.02
        lastObservedLowFace = clippedBottom
            || (vDrop >= sensitivity.verticalDropThreshold * 0.85)
            || (sample.faceMinY < 0.08 && vDrop > 0.02)

        let distDelta = max(0.0, distRatio - 1.0)
        let distThreshDelta = max(0.01, sensitivity.distanceRatioThreshold - 1.0)
        let distProgress = distDelta / distThreshDelta

        let dropProgress = max(0.0, vDrop) / max(0.01, sensitivity.verticalDropThreshold)
        let pitchProgress = max(0.0, pDelta) / max(0.01, sensitivity.pitchDeltaThresholdRad)
        let duckProgress = clippedBottom ? max(1.2, max(dropProgress, pitchProgress)) : max(dropProgress, pitchProgress)

        latestMetrics = PostureMetricsSnapshot(
            distanceChangePercent: (distRatio - 1.0) * 100.0,
            distanceProgress: distProgress,
            verticalDrop: vDrop,
            duckProgress: duckProgress,
            pitchDeltaDeg: pDelta * 180.0 / .pi,
            pitchProgress: pitchProgress,
            yawDeg: sample.yawRad * 180.0 / .pi,
            clippedBottomEdge: clippedBottom,
            faceLostAfterDuck: false,
            lidAngleDeg: sample.lidAngleDeg,
            lidDeltaDeg: eval.lidDeltaDeg,
            suggestRecalibration: eval.suggestRecalibration,
            inferenceMs: sample.inferenceMs,
            lastUpdated: sample.timestamp
        )

        // 1. Too close: face scale grew past threshold.
        let tooClose = distRatio >= sensitivity.distanceRatioThreshold

        // 2. Ducking / hunching: head dropped vertically OR chin clipped bottom edge OR chin nodded down.
        // Crucially, vertical drop works INDEPENDENTLY of pitch (when ducking while looking UP at screen!).
        let slouching = clippedBottom
            || (vDrop >= sensitivity.verticalDropThreshold)
            || (pDelta >= sensitivity.pitchDeltaThresholdRad)

        let issue: PostureIssue? = switch (tooClose, slouching) {
        case (true, true): .tooCloseAndSlouching
        case (true, false): .tooClose
        case (false, true): .slouching
        case (false, false): nil
        }

        let leanPct = Int(round((distRatio - 1.0) * 100.0))
        let dropPct = Int(round(vDrop * 100.0))
        let tiltDeg = Int(round(pDelta * 180.0 / .pi))
        let srcTag = isBurstSample ? "burst" : "live"

        if let issue {
            let severity = min(1.0, max(0.30, max(distProgress - 0.7, duckProgress - 0.7)))
            let next = advanceBadPosture(issue: issue, severity: severity, at: sample.timestamp, monoNow: monoNow)
            switch next {
            case .alerting(let activeIssue, _):
                appendTrace(
                    tag: "ALERT",
                    tier: .critical,
                    message: "[\(srcTag)] Lean \(leanPct >= 0 ? "+" : "")\(leanPct)% · Duck \(dropPct)% · Tilt \(tiltDeg >= 0 ? "+" : "")\(tiltDeg)° → \(activeIssue.shortTag)",
                    at: sample.timestamp
                )
            case .confirming(let activeIssue, let since, _):
                let held = confirmingStartedMono.map { max(0.0, monoNow - $0) } ?? sample.timestamp.timeIntervalSince(since)
                appendTrace(
                    tag: "WARN",
                    tier: .warning,
                    message: String(format: "[%@] Lean %@%d%% · Duck %d%% · Hold %.1f/%.1fs (%@)", srcTag, leanPct >= 0 ? "+" : "", leanPct, dropPct, held, holdDuration.seconds, activeIssue.shortTag),
                    at: sample.timestamp
                )
            default:
                break
            }
            return next
        } else {
            // Clear band slightly inside trigger thresholds to prevent flickering right on the boundary.
            let clearDist = distProgress <= 0.80
            let clearDuck = duckProgress <= 0.78 && !clippedBottom
            let maxProg = max(distProgress, duckProgress)
            if clearDist && clearDuck {
                confirmingBelowTriggerMono = nil
                let next = advanceGoodPosture()
                let tier = SeverityTier.from(progress: maxProg)
                appendTrace(
                    tag: tier == .warning ? "WARN" : "GOOD",
                    tier: tier,
                    message: String(format: "[%@] Lean %@%d%% · Duck %d%% · Tilt %@%d° (%.1fms)", srcTag, leanPct >= 0 ? "+" : "", leanPct, dropPct, tiltDeg >= 0 ? "+" : "", tiltDeg, sample.inferenceMs),
                    at: sample.timestamp
                )
                return next
            }
            if case .confirming = state {
                if let belowMono = confirmingBelowTriggerMono {
                    if monoNow - belowMono >= 2.0 {
                        let next = advanceGoodPosture()
                        appendTrace(
                            tag: "GOOD",
                            tier: .good,
                            message: String(format: "[%@] Below trigger for 2.0s (Lean %@%d%% · Duck %d%%) — cleared confirming", srcTag, leanPct >= 0 ? "+" : "", leanPct, dropPct),
                            at: sample.timestamp
                        )
                        return next
                    }
                } else {
                    confirmingBelowTriggerMono = monoNow
                }
            } else {
                confirmingBelowTriggerMono = nil
            }
            appendTrace(
                tag: "HOLD",
                tier: .warning,
                message: "[\(srcTag)] Near boundary (Lean \(leanPct >= 0 ? "+" : "")\(leanPct)% · Duck \(dropPct)%) — holding hysteresis",
                at: sample.timestamp
            )
            return state
        }
    }

    /// Called when a burst or frame finds NO face while monitoring.
    /// If the user is actively typing/mousing and their face was already dropping low (or we were confirming slouch),
    /// treat ducking completely below the camera's bottom edge as sustained slouching instead of silently ignoring it!
    @discardableResult
    public mutating func ingestMissingFace(at timestamp: Date, userActivelyWorking: Bool, monotonicNow: TimeInterval? = nil) -> PostureState {
        guard case .paused = state else {
            if case .calibrating = state { return state }
            guard baseline?.camera != nil else { return state }

            let monoNow = monotonicNow ?? timestamp.timeIntervalSinceReferenceDate

            // Only preserve/escalate on missing face when we have genuine low-face evidence (ducked toward bottom edge).
            // Pitch-only slouch or too-close alerts fall through to the 4-second recovery timeout below.
            if userActivelyWorking && lastObservedLowFace {
                missingFaceSince = nil
                missingFaceStartedMono = nil
                latestMetrics = PostureMetricsSnapshot(
                    distanceChangePercent: latestMetrics?.distanceChangePercent ?? 0,
                    distanceProgress: latestMetrics?.distanceProgress ?? 0,
                    verticalDrop: max(latestMetrics?.verticalDrop ?? 0.12, sensitivity.verticalDropThreshold * 1.4),
                    duckProgress: 1.35,
                    pitchDeltaDeg: latestMetrics?.pitchDeltaDeg ?? 0,
                    pitchProgress: latestMetrics?.pitchProgress ?? 0,
                    yawDeg: latestMetrics?.yawDeg ?? 0,
                    clippedBottomEdge: true,
                    faceLostAfterDuck: true,
                    lidAngleDeg: latestMetrics?.lidAngleDeg,
                    lidDeltaDeg: latestMetrics?.lidDeltaDeg,
                    suggestRecalibration: false,
                    inferenceMs: latestMetrics?.inferenceMs ?? 0,
                    lastUpdated: timestamp
                )
                let next = advanceBadPosture(issue: .slouching, severity: 0.85, at: timestamp, monoNow: monoNow)
                let isAlert = next.isAlerting
                appendTrace(
                    tag: isAlert ? "ALERT" : "WARN",
                    tier: isAlert ? .critical : .warning,
                    message: "No face after low drop while active → \(isAlert ? "Sit tall (below frame)" : "confirming duck")",
                    at: timestamp
                )
                return next
            }

            // Bounded missing-face recovery: if a non-ducking confirmation/alert (e.g., .tooClose) loses sight
            // of the face for >= 4.0s, clear back to .good so alert & fast stream cannot stick indefinitely.
            if state.wantsFastTracking {
                if let sinceMono = missingFaceStartedMono {
                    if monoNow - sinceMono >= 4.0 {
                        resetSmoothing()
                        state = .good
                        appendTrace(tag: "MISS", tier: .good, message: "No face for 4s — cleared active alert", at: timestamp)
                        return state
                    }
                } else {
                    missingFaceSince = timestamp
                    missingFaceStartedMono = monoNow
                }
            }
            appendTrace(tag: "MISS", tier: .good, message: "No face detected (not ducked) — no alert", at: timestamp)
            return state
        }
        return state
    }

    @discardableResult
    public mutating func ingest(headphone sample: HeadphoneSample, monotonicNow: TimeInterval? = nil) -> PostureState {
        if case .paused = state { return state }

        if case .calibrating = state {
            airPodsCalibrationSamples.append(sample.pitchRad)
            if airPodsCalibrationSamples.count >= calibrationSampleTarget {
                let medianPitch = Self.median(airPodsCalibrationSamples)
                if let existing = baseline {
                    baseline = existing.updatingAirPodsPitch(medianPitch, at: sample.timestamp)
                } else {
                    baseline = CalibrationBaseline(
                        camera: nil,
                        airPodsPitchRad: medianPitch,
                        calibratedAt: sample.timestamp
                    )
                }
                airPodsCalibrationSamples.removeAll()
                resetSmoothing()
                state = .good
                appendTrace(tag: "CAL", tier: .good, message: String(format: "Saved AirPods baseline (pitch %.1f°)", medianPitch * 180.0 / .pi), at: sample.timestamp)
            } else {
                state = .calibrating(collected: airPodsCalibrationSamples.count, needed: calibrationSampleTarget)
            }
            return state
        }

        guard let basePitch = baseline?.airPodsPitchRad else {
            state = .uncalibrated
            return state
        }

        let rawDelta = sample.pitchRad - basePitch
        let pDelta = ema(previous: smoothedPitchDeltaRad, current: rawDelta, alpha: 0.40)
        smoothedPitchDeltaRad = pDelta
        let duckProgress = max(0.0, pDelta) / max(0.01, sensitivity.pitchDeltaThresholdRad)
        let tiltDeg = Int(round(pDelta * 180.0 / .pi))

        latestMetrics = PostureMetricsSnapshot(
            distanceChangePercent: 0,
            distanceProgress: 0,
            verticalDrop: 0,
            duckProgress: duckProgress,
            pitchDeltaDeg: pDelta * 180.0 / .pi,
            pitchProgress: duckProgress,
            yawDeg: 0,
            clippedBottomEdge: false,
            faceLostAfterDuck: false,
            lidAngleDeg: nil,
            lidDeltaDeg: nil,
            suggestRecalibration: false,
            inferenceMs: 0,
            lastUpdated: sample.timestamp
        )

        let monoNow = monotonicNow ?? sample.timestamp.timeIntervalSinceReferenceDate
        if pDelta >= sensitivity.pitchDeltaThresholdRad {
            let sev = min(1.0, max(0.30, duckProgress - 0.7))
            let next = advanceBadPosture(issue: .slouching, severity: sev, at: sample.timestamp, monoNow: monoNow)
            let isAlert = next.isAlerting
            appendTrace(
                tag: isAlert ? "ALERT" : "WARN",
                tier: isAlert ? .critical : .warning,
                message: "[airpods] Head tilt \(tiltDeg >= 0 ? "+" : "")\(tiltDeg)° → \(isAlert ? "Sit tall" : "confirming")",
                at: sample.timestamp
            )
            return next
        } else if duckProgress <= 0.75 {
            let next = advanceGoodPosture()
            let tier = SeverityTier.from(progress: duckProgress)
            appendTrace(tag: tier == .warning ? "WARN" : "GOOD", tier: tier, message: "[airpods] Head tilt \(tiltDeg >= 0 ? "+" : "")\(tiltDeg)°", at: sample.timestamp)
            return next
        }
        return state
    }

    // MARK: - Helpers

    private mutating func ingestCalibration(_ sample: VisionSample) -> PostureState {
        guard sample.hasValidPose,
              abs(sample.yawRad) <= Self.maxCalibrationYawRad,
              abs(sample.rollRad) <= Self.maxValidRollRad,
              sample.faceHeight > 0.05 else {
            return state
        }

        calibrationSamples.append(sample)
        if calibrationSamples.count < calibrationSampleTarget {
            state = .calibrating(collected: calibrationSamples.count, needed: calibrationSampleTarget)
            return state
        }

        let scales = calibrationSamples.map(\.faceScale)
        let heights = calibrationSamples.map(\.faceHeight)
        let midYs = calibrationSamples.map(\.faceMidY)
        let pitches = calibrationSamples.map(\.pitchRad)
        let lids = calibrationSamples.compactMap(\.lidAngleDeg)

        let cameraCal = CameraBaseline(
            faceScale: Self.median(scales),
            faceHeight: Self.median(heights),
            midY: Self.median(midYs),
            pitchRad: Self.median(pitches),
            lidAngleDeg: lids.isEmpty ? nil : Self.median(lids)
        )
        if let existing = baseline {
            baseline = existing.updatingCamera(cameraCal, at: sample.timestamp)
        } else {
            baseline = CalibrationBaseline(camera: cameraCal, airPodsPitchRad: nil, calibratedAt: sample.timestamp)
        }
        calibrationSamples.removeAll()
        resetSmoothing()
        state = .good
        let lidText = cameraCal.lidAngleDeg.map { String(format: " · lid %.0f°", $0) } ?? ""
        appendTrace(
            tag: "CAL",
            tier: .good,
            message: String(format: "Saved baseline (scale %.2f · midY %.2f%@)", cameraCal.effectiveScale, cameraCal.midY, lidText),
            at: sample.timestamp
        )
        return state
    }

    private struct RawEvaluation {
        let distanceRatio: Double
        let verticalDrop: Double
        let pitchDeltaRad: Double
        let lidDeltaDeg: Double?
        let suggestRecalibration: Bool
    }

    private func evaluateRaw(sample: VisionSample, baseline: CameraBaseline) -> RawEvaluation {
        // Match metric apples-to-apples so legacy v1 baselines (faceScale == nil) have zero scale bias.
        let distanceRatio: Double
        if let baseScale = baseline.faceScale {
            distanceRatio = sample.faceScale / max(0.05, baseScale)
        } else {
            distanceRatio = sample.faceHeight / max(0.05, baseline.faceHeight)
        }

        var lidDeltaDeg: Double?
        var suggestRecalibration = false
        var compensatedMidY = sample.faceMidY
        var compensatedPitch = sample.pitchRad

        if let curLid = sample.lidAngleDeg, let baseLid = baseline.lidAngleDeg {
            let deltaDeg = curLid - baseLid
            lidDeltaDeg = deltaDeg
            if abs(deltaDeg) > Self.maxLidCompensationDeg {
                suggestRecalibration = true
            }
            let clampedDeg = max(-Self.maxLidCompensationDeg, min(Self.maxLidCompensationDeg, deltaDeg))
            let deltaRad = clampedDeg * .pi / 180.0
            let halfTan = tan(Self.assumedVerticalFOVRad / 2.0)
            let expectedShiftY = tan(deltaRad) / (2.0 * halfTan)
            compensatedMidY = sample.faceMidY + expectedShiftY
            compensatedPitch = sample.pitchRad + deltaRad
        }

        let verticalDrop = baseline.midY - compensatedMidY // Positive when head drops lower
        let pitchDeltaRad = compensatedPitch - baseline.pitchRad // Positive when chin dips down

        return RawEvaluation(
            distanceRatio: distanceRatio,
            verticalDrop: verticalDrop,
            pitchDeltaRad: pitchDeltaRad,
            lidDeltaDeg: lidDeltaDeg,
            suggestRecalibration: suggestRecalibration
        )
    }

    private mutating func advanceBadPosture(issue: PostureIssue, severity: Double, at now: Date, monoNow: TimeInterval) -> PostureState {
        confirmingBelowTriggerMono = nil
        switch state {
        case .alerting:
            confirmingStartedMono = nil
            state = .alerting(issue: issue, severity: severity)
        case .confirming(_, let since, _):
            let startedMono = confirmingStartedMono ?? monoNow
            confirmingStartedMono = startedMono
            if monoNow - startedMono >= holdDuration.seconds {
                confirmingStartedMono = nil
                state = .alerting(issue: issue, severity: severity)
            } else {
                state = .confirming(issue: issue, since: since, severity: severity)
            }
        default:
            confirmingStartedMono = monoNow
            state = .confirming(issue: issue, since: now, severity: severity)
        }
        return state
    }

    private mutating func advanceGoodPosture() -> PostureState {
        lastObservedLowFace = false
        confirmingStartedMono = nil
        confirmingBelowTriggerMono = nil
        state = .good
        return state
    }

    private mutating func appendTrace(tag: String, tier: SeverityTier, message: String, at timestamp: Date) {
        let entry = DecisionTraceEntry(
            id: nextTraceID,
            timestamp: timestamp,
            tag: tag,
            tier: tier,
            message: message
        )
        nextTraceID &+= 1
        decisionTraces.append(entry)
        if decisionTraces.count > maxDecisionTraces {
            decisionTraces.removeFirst(decisionTraces.count - maxDecisionTraces)
        }
    }

    private mutating func resetSmoothing() {
        smoothedDistanceRatio = nil
        smoothedVerticalDrop = nil
        smoothedPitchDeltaRad = nil
        lastObservedLowFace = false
        missingFaceSince = nil
        missingFaceStartedMono = nil
        confirmingStartedMono = nil
        confirmingBelowTriggerMono = nil
    }

    private func ema(previous: Double?, current: Double, alpha: Double) -> Double {
        guard let previous else { return current }
        return alpha * current + (1.0 - alpha) * previous
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let mid = sorted.count / 2
        if sorted.count % 2 == 0 {
            return (sorted[mid - 1] + sorted[mid]) / 2.0
        }
        return sorted[mid]
    }
}
