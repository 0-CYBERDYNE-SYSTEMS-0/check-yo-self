import Foundation
import Testing
@testable import CheckYoSelfCore

@Suite("PostureStateMachine v2")
struct PostureStateMachineTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeSample(
        offset: TimeInterval = 0,
        faceScale: Double = 0.42,
        faceHeight: Double = 0.42,
        faceMidY: Double = 0.53,
        faceMinY: Double? = nil,
        pitchRad: Double = 0.0,
        yawRad: Double = 0.0,
        rollRad: Double = 0.0,
        lidAngleDeg: Double? = 98.0
    ) -> VisionSample {
        VisionSample(
            timestamp: t0.addingTimeInterval(offset),
            faceScale: faceScale,
            faceHeight: faceHeight,
            faceMidY: faceMidY,
            faceMinY: faceMinY ?? max(0.0, faceMidY - faceHeight / 2.0),
            pitchRad: pitchRad,
            yawRad: yawRad,
            rollRad: rollRad,
            lidAngleDeg: lidAngleDeg,
            inferenceMs: 2.5
        )
    }

    private func calibratedMachine(
        sensitivity: SensitivityPreset = .normal,
        holdDuration: HoldDuration = .balanced
    ) -> PostureStateMachine {
        var machine = PostureStateMachine(sensitivity: sensitivity, holdDuration: holdDuration)
        machine.beginCalibration()
        for i in 0..<4 {
            machine.ingest(vision: makeSample(offset: Double(i) * 0.4), isBurstSample: false)
        }
        return machine
    }

    @Test("Calibration averages 4 front-facing samples and rejects turned head")
    func calibrationFlow() {
        var machine = PostureStateMachine()
        #expect(machine.state == .uncalibrated)

        machine.beginCalibration()
        #expect(machine.state == .calibrating(collected: 0, needed: 4))

        // Turned head ignored during calibration
        machine.ingest(vision: makeSample(offset: 0.2, yawRad: 0.6), isBurstSample: false)
        #expect(machine.state == .calibrating(collected: 0, needed: 4))

        for i in 0..<4 {
            machine.ingest(vision: makeSample(offset: Double(i) * 0.4), isBurstSample: false)
        }
        #expect(machine.state == .good)
        #expect(machine.baseline?.camera?.lidAngleDeg == 98.0)
        #expect(machine.baseline?.camera?.effectiveScale == 0.42)
    }

    @Test("Leaning too close confirms over 2.0s hold and clears immediately on pull-back")
    func tooCloseHysteresisAndInstantRecovery() {
        var machine = calibratedMachine(sensitivity: .normal, holdDuration: .balanced) // +16%, hold 2.0s

        let s1 = machine.ingest(vision: makeSample(offset: 10.0, faceScale: 0.50, faceHeight: 0.50), isBurstSample: true)
        if case .confirming(let issue, _, _) = s1 {
            #expect(issue == .tooClose)
        } else {
            Issue.record("Expected confirming(.tooClose), got \(s1)")
        }
        #expect(s1.wantsFastTracking == true)

        // Still confirming at +1.2s
        let s2 = machine.ingest(vision: makeSample(offset: 11.2, faceScale: 0.50, faceHeight: 0.50), isBurstSample: false)
        if case .confirming = s2 {
            // expected
        } else {
            Issue.record("Expected confirming at +1.2s, got \(s2)")
        }

        // Crosses 2.0s -> alerting!
        let s3 = machine.ingest(vision: makeSample(offset: 12.1, faceScale: 0.50, faceHeight: 0.50), isBurstSample: false)
        if case .alerting(let issue, _) = s3 {
            #expect(issue == .tooClose)
        } else {
            Issue.record("Expected alerting(.tooClose), got \(s3)")
        }

        // User leans back -> clears immediately
        machine.ingest(vision: makeSample(offset: 12.5, faceScale: 0.41, faceHeight: 0.41), isBurstSample: false)
        let s5 = machine.ingest(vision: makeSample(offset: 13.0, faceScale: 0.41, faceHeight: 0.41), isBurstSample: false)
        #expect(s5 == .good)
        #expect(s5.wantsFastTracking == false)
    }

    @Test("Ducking down while still looking UP at screen triggers slouching cleanly")
    func duckingWhileLookingUpTriggersSlouch() {
        var machine = calibratedMachine(sensitivity: .normal, holdDuration: .balanced)

        // Head drops 8% (0.53 -> 0.45) while chin tilts UP (negative pitch = -0.15 rad) to keep reading screen
        let ducked = makeSample(offset: 10.0, faceMidY: 0.45, pitchRad: -0.15)
        let s1 = machine.ingest(vision: ducked, isBurstSample: true)
        if case .confirming(let issue, _, _) = s1 {
            #expect(issue == .slouching)
        } else {
            Issue.record("Expected confirming(.slouching) when ducking while looking up, got \(s1)")
        }

        let s2 = machine.ingest(vision: makeSample(offset: 12.2, faceMidY: 0.45, pitchRad: -0.15), isBurstSample: false)
        if case .alerting(let issue, _) = s2 {
            #expect(issue == .slouching)
        } else {
            Issue.record("Expected alerting(.slouching), got \(s2)")
        }
    }

    @Test("Ducking past bottom frame edge while typing still triggers slouching")
    func duckingBelowFrameWhileTypingStillCatches() {
        var machine = calibratedMachine(sensitivity: .normal, holdDuration: .snappy) // 1.5s hold

        // Face drops near bottom edge first
        machine.ingest(vision: makeSample(offset: 10.0, faceMidY: 0.45, faceMinY: 0.02), isBurstSample: true)
        // Then face disappears completely below the bottom edge while user is still typing
        let alerted = machine.ingestMissingFace(at: t0.addingTimeInterval(11.7), userActivelyWorking: true)
        if case .alerting(let issue, _) = alerted {
            #expect(issue == .slouching)
        } else {
            Issue.record("Expected alerting(.slouching) on face lost after ducking, got \(alerted)")
        }
        #expect(machine.latestMetrics?.faceLostAfterDuck == true)
    }

    @Test("Missing face when upright (stepped away) does NOT false-alert")
    func walkingAwayDoesNotFalseAlert() {
        var machine = calibratedMachine(sensitivity: .strict, holdDuration: .snappy)
        machine.ingest(vision: makeSample(offset: 5.0), isBurstSample: true)
        let s = machine.ingestMissingFace(at: t0.addingTimeInterval(10.0), userActivelyWorking: true)
        #expect(s == .good)
    }

    @Test("Tilting MacBook lid backward compensates midY and pitch without false slouch alert")
    func lidAngleCompensationPreventsFalseSlouch() {
        var machine = calibratedMachine(sensitivity: .normal)

        let deltaRad = 10.0 * .pi / 180.0
        let halfTan = tan((50.0 * .pi / 180.0) / 2.0)
        let opticalDrop = tan(deltaRad) / (2.0 * halfTan)

        let tiltedSample = makeSample(
            offset: 20.0,
            faceMidY: 0.53 - opticalDrop,
            faceMinY: 0.02, // Even if optical lid shift pushes minY near bottom edge, lid compensation prevents false clip!
            pitchRad: -deltaRad,
            lidAngleDeg: 108.0
        )
        let state = machine.ingest(vision: tiltedSample, isBurstSample: true)
        #expect(state == .good)
        #expect(machine.latestMetrics?.clippedBottomEdge == false)
        #expect(abs((machine.latestMetrics?.verticalDrop ?? 1.0)) < 0.005)
        #expect(abs((machine.latestMetrics?.pitchDeltaDeg ?? 10.0)) < 0.5)
    }

    @Test("Smart Pulse adapts cadence between active typing (8s) and reading (18s) and Low Power Mode")
    func smartPulseIntervals() {
        #expect(CheckSchedule.smartPulse.burstIntervalSeconds(hidIdleSec: 2.0, lowPowerOrWarm: false) == 8.0)
        #expect(CheckSchedule.smartPulse.burstIntervalSeconds(hidIdleSec: 20.0, lowPowerOrWarm: false) == 18.0)
        #expect(CheckSchedule.smartPulse.burstIntervalSeconds(hidIdleSec: 2.0, lowPowerOrWarm: true) == 14.0)
        #expect(CheckSchedule.every5s.burstIntervalSeconds(hidIdleSec: 20.0, lowPowerOrWarm: false) == 5.0)
        #expect(CheckSchedule.every20s.burstIntervalSeconds(hidIdleSec: 2.0, lowPowerOrWarm: false) == 20.0)
    }

    @Test("Backward-compatible v1 baseline compares apples-to-apples faceHeight without scale bias")
    func backwardCompatibleBaselineDecode() throws {
        let v1JSON = """
        {
          "camera": {
            "ipd": 0.16,
            "faceHeight": 0.424,
            "lidAngleDeg": 98,
            "pitchRad": -0.01,
            "midY": 0.532
          },
          "calibratedAt": 819412424.4
        }
        """
        let decoded = try JSONDecoder().decode(CalibrationBaseline.self, from: Data(v1JSON.utf8))
        #expect(decoded.camera?.faceScale == nil)
        #expect(decoded.camera?.effectiveScale == 0.424)

        var machine = PostureStateMachine(baseline: decoded, schedule: .smartPulse, sensitivity: .normal)
        // Even if v2 faceScale differs (0.37 vs 0.424 height), evaluating against v1 baseline uses faceHeight -> 0% bias!
        let s = machine.ingest(
            vision: makeSample(offset: 10.0, faceScale: 0.37, faceHeight: 0.424, faceMidY: 0.532, pitchRad: -0.01),
            isBurstSample: true
        )
        #expect(s == .good)
        #expect(abs((machine.latestMetrics?.distanceChangePercent ?? 99.0)) < 0.1)
    }

    @Test("Switching camera -> uncalibrated AirPods -> camera restores calibrated good state")
    func modeRoundTripPreservesCameraBaseline() {
        var machine = calibratedMachine(sensitivity: .normal)
        #expect(machine.state == .good)

        machine.reconcileSchedule(.airPodsOnly)
        #expect(machine.state == .uncalibrated)

        machine.reconcileSchedule(.smartPulse)
        #expect(machine.state == .good)
    }

    @Test("Burst promotion prediction matches real ingest including EMA history")
    func burstPromotionConsistency() {
        var machine = calibratedMachine(sensitivity: .normal)
        machine.ingest(vision: makeSample(offset: 5.0), isBurstSample: true)

        let closeSample = makeSample(offset: 14.0, faceScale: 0.50, faceHeight: 0.50)
        let predictedPromote = machine.wouldPromoteBurstToFastTracking(sample: closeSample)
        let actualNext = machine.ingest(vision: closeSample, isBurstSample: true)
        #expect(predictedPromote == actualNext.wantsFastTracking)
        #expect(predictedPromote == true)
    }

    @Test("AirPods zero-camera mode calibrates pitch and does not fake camera baseline")
    func airPodsMode() {
        var machine = PostureStateMachine(schedule: .airPodsOnly, sensitivity: .normal, holdDuration: .balanced)
        machine.beginCalibration()
        for i in 0..<4 {
            machine.ingest(headphone: HeadphoneSample(timestamp: t0.addingTimeInterval(Double(i) * 0.2), pitchRad: 0.05, rollRad: 0.0))
        }
        #expect(machine.state == .good)
        #expect(machine.baseline?.camera == nil)

        machine.ingest(headphone: HeadphoneSample(timestamp: t0.addingTimeInterval(10.0), pitchRad: 0.35, rollRad: 0.0))
        machine.ingest(headphone: HeadphoneSample(timestamp: t0.addingTimeInterval(11.0), pitchRad: 0.35, rollRad: 0.0))
        let alerted = machine.ingest(headphone: HeadphoneSample(timestamp: t0.addingTimeInterval(12.2), pitchRad: 0.35, rollRad: 0.0))
        if case .alerting(let issue, _) = alerted {
            #expect(issue == .slouching)
        } else {
            Issue.record("Expected alerting(.slouching) in AirPods mode, got \(alerted)")
        }

        machine.reconcileSchedule(.smartPulse)
        #expect(machine.state == .uncalibrated)
    }

    @Test("AlertAppearance resolves preset and custom hex colors and clamps strength")
    func alertAppearanceColorAndIntensity() {
        let amber = AlertAppearance(preset: .amber, intensity: 0.75)
        #expect(amber.resolvedRGB.hexString == "#FF8C1E")
        #expect(amber.intensity == 0.75)

        let custom = AlertAppearance(preset: .custom, customHex: "#00D4FF", intensity: 2.0)
        #expect(custom.resolvedRGB.hexString == "#00D4FF")
        #expect(custom.intensity == 1.0)

        let badHex = AlertAppearance(preset: .custom, customHex: "not-a-color", intensity: 0.05)
        #expect(badHex.resolvedRGB.hexString == "#FF8C1F")
        #expect(badHex.intensity == 0.25)
    }

    @Test("ThreeTierPalette produces distinct good/warning/critical colors for traffic light and all primary presets")
    func threeTierPalettesDistinct() {
        let traffic = ThreeTierPalette.resolve(mode: .trafficLight, primary: AlertRGB(r: 0, g: 0.8, b: 1))
        #expect(traffic.good != traffic.warning)
        #expect(traffic.warning != traffic.critical)
        #expect(traffic.good != traffic.critical)

        for preset in AlertColorPreset.swatches {
            let rgb = AlertRGB.fromHex(preset.defaultHex)!
            let derived = ThreeTierPalette.resolve(mode: .primaryTiers, primary: rgb)
            #expect(derived.good != derived.warning)
            #expect(derived.warning != derived.critical)
            #expect(derived.good != derived.critical)
        }
    }

    @Test("Decision trace ring buffer records decisions and caps at 80 entries")
    func decisionTraceRingBuffer() {
        var machine = calibratedMachine(sensitivity: .normal, holdDuration: .balanced)
        #expect(!machine.decisionTraces.isEmpty)
        #expect(machine.decisionTraces.last?.tag == "CAL")

        for i in 0..<100 {
            machine.ingest(vision: makeSample(offset: Double(i + 10)), isBurstSample: false)
        }
        #expect(machine.decisionTraces.count == 80)
        #expect(machine.decisionTraces.last?.tag == "GOOD")

        machine.clearDecisionTraces()
        #expect(machine.decisionTraces.isEmpty)
    }

    @Test("Non-ducking too-close alert clears cleanly after 4s of missing face instead of sticking")
    func missingFaceClearsTooCloseAlertAfterTimeout() {
        var machine = calibratedMachine(sensitivity: .normal, holdDuration: .snappy) // 1.5s hold
        // Trigger a .tooClose alert (face upright, not low)
        machine.ingest(vision: makeSample(offset: 10.0, faceScale: 0.52, faceHeight: 0.52, faceMidY: 0.54), isBurstSample: true)
        let alerted = machine.ingest(vision: makeSample(offset: 12.0, faceScale: 0.52, faceHeight: 0.52, faceMidY: 0.54), isBurstSample: false)
        #expect(alerted.isAlerting == true)

        // Face leaves frame (e.g., user turns away / blocks camera) — holds briefly then clears at +4s
        let s1 = machine.ingestMissingFace(at: t0.addingTimeInterval(13.0), userActivelyWorking: true)
        #expect(s1.isAlerting == true)
        let s2 = machine.ingestMissingFace(at: t0.addingTimeInterval(17.1), userActivelyWorking: true)
        #expect(s2 == .good)
    }

    @Test("Pitch-only slouch without low-face evidence clears cleanly after 4s of missing face")
    func missingFaceClearsPitchOnlySlouchAfterTimeout() {
        var machine = calibratedMachine(sensitivity: .normal, holdDuration: .snappy)
        // Trigger pitch-only slouch while face remains centered (not low)
        machine.ingest(vision: makeSample(offset: 10.0, faceMidY: 0.53, pitchRad: 0.25), isBurstSample: true)
        let alerted = machine.ingest(vision: makeSample(offset: 12.0, faceMidY: 0.53, pitchRad: 0.25), isBurstSample: false)
        #expect(alerted.isAlerting == true)

        _ = machine.ingestMissingFace(at: t0.addingTimeInterval(13.0), userActivelyWorking: true)
        let cleared = machine.ingestMissingFace(at: t0.addingTimeInterval(17.1), userActivelyWorking: true)
        #expect(cleared == .good)
    }

    @Test("Canceling calibration after timeout restores previous baseline cleanly")
    func cancelCalibrationRestoresBaseline() {
        var machine = calibratedMachine(sensitivity: .normal)
        let original = machine.baseline
        machine.beginCalibration()
        if case .calibrating = machine.state {} else {
            Issue.record("Expected calibrating")
        }
        machine.cancelCalibration(for: .smartPulse, reason: "Timeout", at: t0.addingTimeInterval(20.0))
        #expect(machine.state == .good)
        #expect(machine.baseline == original)
    }
}
