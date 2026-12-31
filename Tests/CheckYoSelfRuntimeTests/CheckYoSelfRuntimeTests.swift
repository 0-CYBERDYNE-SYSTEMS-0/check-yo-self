import CoreMedia
import Foundation
import Testing
@testable import CheckYoSelfCore
@testable import CheckYoSelfRuntime

// MARK: - FrameDurationSelector Tests (IMP-004 / REL-006)

@Suite("FrameDurationSelector — Fractional FPS SIGABRT Prevention")
struct FrameDurationSelectorTests {
    @Test("Fixed 29.97 fps (1001/30000) returns exact hardware duration without 1/30 underflow")
    func fixedNTSC2997() {
        let d = CMTime(value: 1001, timescale: 30000)
        let range = FrameRateRangeSpec(minFrameRate: 29.97, maxFrameRate: 29.97, minFrameDuration: d, maxFrameDuration: d)
        let chosen = FrameDurationSelector.select(from: [range], targetFPS: 10.0)
        #expect(chosen == d)
        #expect(CMTimeCompare(chosen!, d) == 0)
    }

    @Test("Fixed 14.985 fps and 7.5 fps return exact clamped durations within hardware range")
    func fixedFractional14985And75() {
        let d15 = CMTime(value: 1001, timescale: 15000)
        let r15 = FrameRateRangeSpec(minFrameRate: 14.985, maxFrameRate: 14.985, minFrameDuration: d15, maxFrameDuration: d15)
        let c15 = FrameDurationSelector.select(from: [r15], targetFPS: 10.0)
        #expect(c15 == d15)

        let d75 = CMTime(value: 2, timescale: 15)
        let r75 = FrameRateRangeSpec(minFrameRate: 7.5, maxFrameRate: 7.5, minFrameDuration: d75, maxFrameDuration: d75)
        let c75 = FrameDurationSelector.select(from: [r75], targetFPS: 10.0)
        #expect(c75 == d75)
    }

    @Test("Variable 1..60 fps and 15..30 fps clamp strictly within [minFrameDuration, maxFrameDuration]")
    func variableRangesClamped() {
        let minDur = CMTime(value: 1, timescale: 60)
        let maxDur = CMTime(value: 1, timescale: 1)
        let r = FrameRateRangeSpec(minFrameRate: 1.0, maxFrameRate: 60.0, minFrameDuration: minDur, maxFrameDuration: maxDur)
        let chosen = FrameDurationSelector.select(from: [r], targetFPS: 10.0)
        #expect(chosen != nil)
        #expect(CMTimeCompare(chosen!, minDur) >= 0)
        #expect(CMTimeCompare(chosen!, maxDur) <= 0)
        #expect(abs(CMTimeGetSeconds(chosen!) - 0.1) < 0.005)

        let min30 = CMTime(value: 1001, timescale: 30000)
        let max15 = CMTime(value: 1001, timescale: 15000)
        let r2 = FrameRateRangeSpec(minFrameRate: 14.985, maxFrameRate: 29.97, minFrameDuration: min30, maxFrameDuration: max15)
        let chosen2 = FrameDurationSelector.select(from: [r2], targetFPS: 10.0)
        #expect(chosen2 != nil)
        #expect(CMTimeCompare(chosen2!, min30) >= 0)
        #expect(CMTimeCompare(chosen2!, max15) <= 0)
    }

    @Test("Empty, non-numeric, and inverted ranges return nil safely")
    func invalidRangesReturnNil() {
        #expect(FrameDurationSelector.select(from: []) == nil)

        let inverted = FrameRateRangeSpec(
            minFrameRate: 15,
            maxFrameRate: 30,
            minFrameDuration: CMTime(value: 1, timescale: 15),
            maxFrameDuration: CMTime(value: 1, timescale: 30)
        )
        #expect(FrameDurationSelector.select(from: [inverted]) == nil)

        let nonNumeric = FrameRateRangeSpec(
            minFrameRate: 15,
            maxFrameRate: 30,
            minFrameDuration: .invalid,
            maxFrameDuration: .indefinite
        )
        #expect(FrameDurationSelector.select(from: [nonNumeric]) == nil)
    }
}

// MARK: - LineAccumulator & ProbeProtocol Tests (IMP-004 / REL-008)

@Suite("ProbeProtocol & LineAccumulator — IPC Bounds & Validation")
struct ProbeProtocolAndAccumulatorTests {
    @Test("LineAccumulator caps single line at 64 KiB and emits ipc_overflow without unbounded growth")
    func lineAccumulator64KiBCap() {
        let acc = LineAccumulator(maxLineBytes: 65_536)
        let oversized = Data(repeating: UInt8(ascii: "A"), count: 70_000)
        let events = acc.append(oversized)
        #expect(acc.didOverflow == true)
        #expect(events.count == 1)
        #expect(events.first?.kind == .error)
        #expect(events.first?.message == WorkerErrorCode.ipcOverflow.rawValue)

        // Trailing bytes up to newline are discarded cleanly, then a subsequent valid event parses.
        let rest = Data("still-overflow\n{\"kind\":\"noFace\"}\n".utf8)
        let nextEvents = acc.append(rest)
        #expect(nextEvents.count == 1)
        #expect(nextEvents.first?.kind == .noFace)
    }

    @Test("LineAccumulator handles fragmented multi-chunk JSON lines and flushRemainingAll")
    func lineAccumulatorChunkedDelivery() {
        let acc = LineAccumulator()
        let full = "{\"kind\":\"noFace\"}\n{\"kind\":\"error\",\"message\":\"camera_in_use\"}"
        let bytes = Data(full.utf8)
        let mid = bytes.count / 2
        let e1 = acc.append(bytes.subdata(in: 0..<mid))
        let e2 = acc.append(bytes.subdata(in: mid..<bytes.count))
        let tail = acc.flushRemainingAll()
        let all = e1 + e2 + tail
        #expect(all.count == 2)
        #expect(all[0].kind == .noFace)
        #expect(all[1].kind == .error)
        #expect(all[1].message == "camera_in_use")
    }

    @Test("ProbeWireEvent.toVisionSample rejects NaN, Inf, out-of-range fields, and preserves hasValidPose")
    func probeProtocolBoundsValidation() {
        let valid = ProbeWireEvent(
            kind: .sample,
            faceScale: 0.42,
            faceHeight: 0.42,
            faceMidY: 0.53,
            faceMinY: 0.32,
            pitchRad: 0.05,
            yawRad: -0.1,
            rollRad: 0.02,
            hasValidPose: false,
            inferenceMs: 2.3,
            message: nil
        )
        let sample = valid.toVisionSample(lidAngleDeg: 100.0)
        #expect(sample != nil)
        #expect(sample?.hasValidPose == false)

        let nanEvent = ProbeWireEvent(
            kind: .sample,
            faceScale: .nan,
            faceHeight: 0.42,
            faceMidY: 0.53,
            faceMinY: 0.32,
            pitchRad: 0,
            yawRad: 0,
            rollRad: 0,
            inferenceMs: 1.0,
            message: nil
        )
        #expect(nanEvent.toVisionSample(lidAngleDeg: nil) == nil)

        let hugeEvent = ProbeWireEvent(
            kind: .sample,
            faceScale: 99.0,
            faceHeight: 0.42,
            faceMidY: 0.53,
            faceMinY: 0.32,
            pitchRad: 0,
            yawRad: 0,
            rollRad: 0,
            inferenceMs: 1.0,
            message: nil
        )
        #expect(hugeEvent.toVisionSample(lidAngleDeg: nil) == nil)

        let badRad = ProbeWireEvent(
            kind: .sample,
            faceScale: 0.42,
            faceHeight: 0.42,
            faceMidY: 0.53,
            faceMinY: 0.32,
            pitchRad: 5.0,
            yawRad: 0,
            rollRad: 0,
            inferenceMs: 1.0,
            message: nil
        )
        #expect(badRad.toVisionSample(lidAngleDeg: nil) == nil)

        let negInfMs = ProbeWireEvent(
            kind: .sample,
            faceScale: 0.42,
            faceHeight: 0.42,
            faceMidY: 0.53,
            faceMinY: 0.32,
            pitchRad: 0,
            yawRad: 0,
            rollRad: 0,
            inferenceMs: -1.0,
            message: nil
        )
        #expect(negInfMs.toVisionSample(lidAngleDeg: nil) == nil)
    }

    @Test("OrderedWireEventChannel delivers all chunks in exact FIFO order before EOF")
    func orderedStreamDelivery() async {
        let channel = OrderedWireEventChannel()
        let expected: [ProbeWireEvent] = (0..<50).map { i in
            ProbeWireEvent.error("ev_\(i)")
        }
        Task.detached {
            for ev in expected {
                channel.yield(ev)
            }
            channel.finish()
        }

        var received: [ProbeWireEvent] = []
        for await ev in channel.stream {
            received.append(ev)
        }
        #expect(received == expected)
    }
}

// MARK: - Worker Serialization, Circuit Breaker & Center Stage Breadcrumb Tests (IMP-004)

@MainActor
private final class FakeWorkerHandle: WorkerSubprocessHandle {
    let identifier: Int32
    var isRunning: Bool = true
    var terminatedCount: Int = 0
    var killedCount: Int = 0

    init(id: Int32) {
        self.identifier = id
    }

    func terminateGracefully() {
        terminatedCount += 1
    }

    func forceKill() {
        killedCount += 1
        isRunning = false
    }

    func finishExit() {
        isRunning = false
    }
}

@Suite("Worker Serialization, Retry Circuit Breaker & Center Stage Breadcrumb")
struct WorkerLifecycleAndRecoveryTests {
    @Test("50x probe <-> stream transitions keep max concurrent workers strictly == 1")
    @MainActor
    func serializedSpawnMaxOneWorker() {
        let coord = SerializedWorkerCoordinator()
        var nextPID: Int32 = 100
        var spawned: [FakeWorkerHandle] = []

        for _ in 0..<50 {
            let prev = coord.activeHandle as? FakeWorkerHandle
            coord.enqueueSerializedLaunch {
                nextPID += 1
                let h = FakeWorkerHandle(id: nextPID)
                spawned.append(h)
                coord.registerActive(h)
            }
            if let prev {
                #expect(prev.terminatedCount == 1)
                #expect(coord.totalLiveWorkers == 1)
                // New worker must NOT spawn while previous worker is still reaping.
                #expect(coord.activeHandle == nil)
                prev.finishExit()
                coord.markTerminated(prev)
            }
            #expect(coord.activeHandle != nil)
            #expect(coord.totalLiveWorkers == 1)
        }

        #expect(spawned.count == 50)
        #expect(coord.maxObservedConcurrentWorkers == 1)
    }

    @Test("signalAllForExit sends SIGTERM to reaping handles detached with terminate: false")
    @MainActor
    func signalAllForExitCoversNonTerminatedReaping() {
        let coord = SerializedWorkerCoordinator()
        let h1 = FakeWorkerHandle(id: 201)
        coord.registerActive(h1)
        coord.detachActive(h1, terminate: false)
        #expect(h1.terminatedCount == 0)

        let all = coord.signalAllForExit()
        #expect(all.count == 1)
        #expect(h1.terminatedCount == 1)
    }

    @Test("WorkerRetryCircuitBreaker backs off 2s->4s->8s->16s, trips at 5 failures in 60s, and resets cleanly")
    func retryCircuitBreaker() {
        var breaker = WorkerRetryCircuitBreaker()
        #expect(breaker.canStart(at: 100) == .allow)

        let d1 = breaker.recordFailure(at: 100)
        #expect(d1 == .backoff(until: 102))
        #expect(breaker.canStart(at: 101) == .backoff(until: 102))
        #expect(breaker.canStart(at: 102) == .allow)

        #expect(breaker.recordFailure(at: 103) == .backoff(until: 107))
        #expect(breaker.recordFailure(at: 108) == .backoff(until: 116))
        #expect(breaker.recordFailure(at: 117) == .backoff(until: 133))
        #expect(breaker.recordFailure(at: 134) == .tripped)
        #expect(breaker.isTripped == true)
        #expect(breaker.canStart(at: 200) == .tripped)

        breaker.reset()
        #expect(breaker.isTripped == false)
        #expect(breaker.canStart(at: 200) == .allow)
    }

    @Test("CenterStageBreadcrumbStore writes atomically, reads back, and clears cleanly")
    func centerStageBreadcrumbPersistence() {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("checkyoself-test-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("center-stage-override.json")
        defer { try? FileManager.default.removeItem(at: tmp.deletingLastPathComponent()) }

        let store = CenterStageBreadcrumbStore(fileURL: tmp)
        #expect(store.read() == nil)

        let crumb = CenterStageBreadcrumb(overrideActive: true, wasEnabled: true, updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
        #expect(store.write(crumb) == true)
        let loaded = store.read()
        #expect(loaded?.overrideActive == true)
        #expect(loaded?.wasEnabled == true)

        store.clear()
        #expect(store.read() == nil)
    }
}

// MARK: - CLI Validation, Env Scrubbing & Parent Auth Tests (IMP-003 / REL-016)

@Suite("WorkerCLIValidator & WorkerParentAuth")
struct WorkerSecurityBoundaryTests {
    @Test("Validates allowed flags and rejects non-finite, negative, out-of-range --interval and unknown flags")
    func cliFlagAndIntervalValidation() {
        #expect(WorkerCLIValidator.parse(arguments: ["check-yo-self"]) == .success(.gui))
        #expect(WorkerCLIValidator.parse(arguments: ["check-yo-self", "-psn_0_12345"]) == .success(.gui))
        #expect(WorkerCLIValidator.parse(arguments: ["check-yo-self", "--probe", "--parent-auth"]) == .success(.probe(requireParentAuth: true)))
        #expect(WorkerCLIValidator.parse(arguments: ["check-yo-self", "--stream", "--interval", "0.45"]) == .success(.stream(intervalSec: 0.45, requireParentAuth: false)))
        #expect(WorkerCLIValidator.parse(arguments: ["check-yo-self", "--restore-center-stage"]) == .success(.restoreCenterStage))
        #expect(WorkerCLIValidator.parse(arguments: ["check-yo-self", "--unregister-login-item"]) == .success(.unregisterLoginItem))

        for bad in ["NaN", "-1", "0", "0.1", "inf", "9999", "abc"] {
            let res = WorkerCLIValidator.parse(arguments: ["check-yo-self", "--stream", "--interval", bad])
            if case .failure(.invalidInterval) = res {
                // expected
            } else {
                Issue.record("Expected invalidInterval for \(bad), got \(res)")
            }
        }

        #expect(WorkerCLIValidator.parse(arguments: ["check-yo-self", "--bogus"]) == .failure(.unknownFlag("--bogus")))
        #expect(WorkerCLIValidator.parse(arguments: ["check-yo-self", "--probe", "--stream"]) == .failure(.conflictingModes))
    }

    @Test("scrubbedEnvironment allows minimal safe keys and strips DYLD_* and caller secrets")
    func envAllowlistStripsSecretsAndDyld() {
        let dirty = [
            "PATH": "/usr/bin:/bin",
            "HOME": "/tmp/fake",
            "TMPDIR": "/tmp",
            "LANG": "en_US.UTF-8",
            "DYLD_INSERT_LIBRARIES": "/tmp/evil.dylib",
            "DYLD_FRAMEWORK_PATH": "/tmp",
            "AWS_SECRET_ACCESS_KEY": "shh",
            "SECRET_TOKEN": "12345"
        ]
        let clean = WorkerCLIValidator.scrubbedEnvironment(from: dirty)
        #expect(clean["PATH"] == "/usr/bin:/bin")
        #expect(clean["LANG"] == "en_US.UTF-8")
        #expect(clean["DYLD_INSERT_LIBRARIES"] == nil)
        #expect(clean["DYLD_FRAMEWORK_PATH"] == nil)
        #expect(clean["AWS_SECRET_ACCESS_KEY"] == nil)
        #expect(clean["SECRET_TOKEN"] == nil)
    }

    @Test("WorkerParentAuth rejects LaunchServices ppid==1, non-FIFO stdin, wrong parent, and bad token")
    func parentAuthFourChecks() {
        let token = WorkerParentAuth.generateToken()
        let line = WorkerParentAuth.formatHandshakeLine(token: token)
        #expect(WorkerParentAuth.isValidHandshakeLine(line) == true)

        let reparented = WorkerParentAuth.Environment(
            getParentPID: { 1 },
            isStdinFIFO: { true },
            verifyParentCodeMatchesSelf: { _ in true },
            readHandshakeLine: { _ in line }
        )
        if case .failure(.reparentedToLaunchd) = WorkerParentAuth.verify(env: reparented) {
        } else {
            Issue.record("Expected reparentedToLaunchd failure")
        }

        let nonPipe = WorkerParentAuth.Environment(
            getParentPID: { 4242 },
            isStdinFIFO: { false },
            verifyParentCodeMatchesSelf: { _ in true },
            readHandshakeLine: { _ in line }
        )
        if case .failure(.stdinNotPipe) = WorkerParentAuth.verify(env: nonPipe) {
        } else {
            Issue.record("Expected stdinNotPipe failure")
        }

        let wrongParent = WorkerParentAuth.Environment(
            getParentPID: { 4242 },
            isStdinFIFO: { true },
            verifyParentCodeMatchesSelf: { _ in false },
            readHandshakeLine: { _ in line }
        )
        if case .failure(.parentIdentityMismatch) = WorkerParentAuth.verify(env: wrongParent) {
        } else {
            Issue.record("Expected parentIdentityMismatch failure")
        }

        let badToken = WorkerParentAuth.Environment(
            getParentPID: { 4242 },
            isStdinFIFO: { true },
            verifyParentCodeMatchesSelf: { _ in true },
            readHandshakeLine: { _ in "AUTH short" }
        )
        if case .failure(.handshakeTimeoutOrMalformed) = WorkerParentAuth.verify(env: badToken) {
        } else {
            Issue.record("Expected handshakeTimeoutOrMalformed failure")
        }

        let valid = WorkerParentAuth.Environment(
            getParentPID: { 4242 },
            isStdinFIFO: { true },
            verifyParentCodeMatchesSelf: { _ in true },
            readHandshakeLine: { _ in line }
        )
        if case .success = WorkerParentAuth.verify(env: valid) {
        } else {
            Issue.record("Expected valid parent auth success")
        }
    }
}

// MARK: - SettingsStore, TooClose Guard, AirPods Containment, Power Gates & Diagnostics Tests

@Suite("SettingsStore, Conflict Guards, AirPods Containment, Power Gates & Diagnostics")
struct RuntimeGuardsAndSettingsTests {
    @Test("SettingsStore preserves prior valid baseline when NaN/invalid baseline save is attempted")
    @MainActor
    func settingsStorePreservesBaselineOnEncodeOrBoundsError() {
        let suiteName = "com.checkyoself.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = SettingsStore(defaults: defaults)
        let good = CalibrationBaseline(
            camera: CameraBaseline(faceScale: 0.42, faceHeight: 0.42, midY: 0.53, pitchRad: 0.0, lidAngleDeg: 100),
            calibratedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        #expect(store.setBaseline(good) == true)
        #expect(store.baseline == good)

        let badNaN = CalibrationBaseline(
            camera: CameraBaseline(faceScale: .nan, faceHeight: 0.42, midY: 0.53, pitchRad: 0.0, lidAngleDeg: 100),
            calibratedAt: Date()
        )
        #expect(store.setBaseline(badNaN) == false)
        // Crucial: previous valid baseline MUST remain intact!
        #expect(store.baseline == good)

        let badBounds = CalibrationBaseline(
            camera: CameraBaseline(faceScale: 5.0, faceHeight: 0.42, midY: 1.5, pitchRad: 0.0, lidAngleDeg: 250),
            calibratedAt: Date()
        )
        #expect(store.setBaseline(badBounds) == false)
        #expect(store.baseline == good)

        store.clearBaseline()
        #expect(store.baseline == nil)
    }

    @Test("SettingsStore decodes partial AlertAppearance with unknown future preset string without losing intensity/hex")
    @MainActor
    func settingsStorePartialAlertAppearanceDecode() {
        let suiteName = "com.checkyoself.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let futureJSON = """
        {"preset":"futureColor","customHex":"#123456","intensity":0.42,"meterColorMode":"primaryTiers"}
        """
        defaults.set(Data(futureJSON.utf8), forKey: SettingsStore.Keys.alertAppearance)

        let store = SettingsStore(defaults: defaults)
        let app = store.alertAppearance
        #expect(app.preset == .amber)
        #expect(app.customHex == "#123456")
        #expect(abs(app.intensity - 0.42) < 0.001)
        #expect(app.meterColorMode == .primaryTiers)
    }

    @Test("TooCloseConflictGuard pauses when TooClose is running and stays clean otherwise")
    func tooCloseConflictGuard() {
        let running = TooCloseConflictGuard(isRunning: { true }, isInstalled: { true }).evaluate()
        #expect(running.shouldPauseMonitoring == true)
        #expect(running.guidanceMessage.contains("com.tooclose.app"))

        let installedOnly = TooCloseConflictGuard(isRunning: { false }, isInstalled: { true }).evaluate()
        #expect(installedOnly.shouldPauseMonitoring == false)
        #expect(installedOnly.isInstalled == true)

        let clean = TooCloseConflictGuard(isRunning: { false }, isInstalled: { false }).evaluate()
        #expect(clean.shouldPauseMonitoring == false)
        #expect(clean.isInstalled == false)
    }

    @Test("LegacyAirPodsContainment lands pre-seeded airPodsOnly safely paused with zero camera start")
    func legacyAirPodsContainment() {
        let res = LegacyAirPodsContainment.evaluate(schedule: .airPodsOnly)
        #expect(res.isContained == true)
        #expect(res.shouldPauseMonitoring == true)
        #expect(res.shouldStartCamera == false)
        #expect(res.shouldStartAirPods == false)
        #expect(res.noticeMessage != nil)

        let cam = LegacyAirPodsContainment.evaluate(schedule: .smartPulse)
        #expect(cam.isContained == false)
        #expect(cam.shouldPauseMonitoring == false)
        #expect(cam.shouldStartCamera == true)
    }

    @Test("PermissionTraceRateLimiter emits at most 1 GATE trace per 60s")
    func permissionTraceRateLimiter() {
        var limiter = PermissionTraceRateLimiter(minIntervalSec: 60.0)
        #expect(limiter.shouldEmit(at: 100.0) == true)
        #expect(limiter.shouldEmit(at: 102.0) == false)
        #expect(limiter.shouldEmit(at: 159.9) == false)
        #expect(limiter.shouldEmit(at: 160.0) == true)
    }

    @Test("StderrRingBuffer caps at 4 KiB and redacts home paths; DiagnosticsFormatter emits no home paths")
    func stderrRingBufferAndDiagnosticsRedaction() {
        let homeRoot = "/" + "Users/"
        let alicePath = homeRoot + "alice/secret/path.txt"
        let bobApp = homeRoot + "bob/app"
        let bobTest = homeRoot + "bob/test"

        let ring = StderrRingBuffer(capacity: 512)
        ring.append(String(repeating: "x", count: 800))
        ring.append("\nError reading \(alicePath)\n")
        #expect(ring.byteCount <= 512)
        let text = ring.redactedString()
        #expect(!text.contains(homeRoot))
        #expect(text.contains("<home>/secret/path.txt"))

        let snap = DiagnosticsSnapshot(
            appVersion: "0.4.0",
            appBuild: "4",
            osVersion: "macOS 15.3",
            hardwareModel: "Mac16,12",
            scheduleLabel: "Smart Pulse",
            sensitivityLabel: "Normal",
            holdLabel: "2.0s",
            alertStyleLabel: "Soft Edge Glow",
            stateSummary: "Posture looks good",
            cameraAuthSummary: "authorized",
            lastWorkerStderr: "Crash in \(bobApp)",
            traces: [DecisionTraceEntry(id: 1, timestamp: Date(timeIntervalSince1970: 1_700_000_000), tag: "ERR", tier: .warning, message: "Path \(bobTest)")]
        )
        let formatted = DiagnosticsFormatter.format(snap)
        #expect(formatted.contains("Check Yo Self 0.4.0 (4)"))
        #expect(!formatted.contains(homeRoot))
    }

    @Test("SystemPowerGateState ignores Dark Wake didWake and only clears sleep on screensDidWake, plus initial lock parse")
    func systemPowerGateDarkWakeAndInitialLock() {
        var gate = SystemPowerGateState(
            isScreenLocked: SystemPowerGateState.parseSessionLocked(from: ["CGSSessionScreenIsLocked": true])
        )
        #expect(gate.isScreenLocked == true)
        #expect(gate.isScreenUnavailable == true)

        gate.screenDidUnlock()
        #expect(gate.isScreenUnavailable == false)

        gate.screensDidSleep()
        #expect(gate.isDisplayAsleep == true)

        // Dark Wake fires didWakeNotification without waking screen -> MUST stay asleep!
        gate.systemDidWake()
        #expect(gate.isDisplayAsleep == true)
        #expect(gate.isScreenUnavailable == true)

        gate.screensDidWake()
        #expect(gate.isDisplayAsleep == false)
        #expect(gate.isScreenUnavailable == false)

        // Missing or invalid key safely falls back to false.
        #expect(SystemPowerGateState.parseSessionLocked(from: nil) == false)
        #expect(SystemPowerGateState.parseSessionLocked(from: [:]) == false)
    }

    @Test("LidSensorRetryPolicy backs off 30s on failed setup and respects AppleClamshellState")
    func lidSensorRetryAndClamshell() {
        var policy = LidSensorRetryPolicy(retryCooldownSec: 30.0)
        #expect(policy.shouldAttemptSetup(at: 10.0) == true)
        policy.recordSetupFailure(at: 10.0)
        #expect(policy.shouldAttemptSetup(at: 20.0) == false)
        #expect(policy.shouldAttemptSetup(at: 40.0) == true)
        policy.recordSetupSuccess()
        #expect(policy.shouldAttemptSetup(at: 41.0) == true)

        #expect(policy.isLidClosed(clamshellClosed: true, angleDegrees: nil) == true)
        #expect(policy.isLidClosed(clamshellClosed: false, angleDegrees: 20.0) == true)
        #expect(policy.isLidClosed(clamshellClosed: false, angleDegrees: 105.0) == false)
    }

    @Test("CallYieldCoordinator detects secondary CMIO camera during active stream and enforces 2s clear debounce")
    func callYieldActiveStreamAndDebounce() {
        var coord = CallYieldCoordinator(clearDebounceSec: 2.0)

        // Own worker running built-in camera -> NOT a conflict!
        #expect(coord.evaluate(workerActiveOrGrace: true, anyCameraRunning: true, otherCameraRunningExcludingBuiltIn: false, at: 10.0) == false)

        // Secondary/external camera starts while streaming -> immediate conflict!
        #expect(coord.evaluate(workerActiveOrGrace: true, anyCameraRunning: true, otherCameraRunningExcludingBuiltIn: true, at: 11.0) == true)

        // Call ends at t=12.0 -> must hold debounce until t=14.0!
        #expect(coord.evaluate(workerActiveOrGrace: false, anyCameraRunning: false, otherCameraRunningExcludingBuiltIn: false, at: 12.0) == true)
        #expect(coord.evaluate(workerActiveOrGrace: false, anyCameraRunning: false, otherCameraRunningExcludingBuiltIn: false, at: 13.5) == true)
        #expect(coord.evaluate(workerActiveOrGrace: false, anyCameraRunning: false, otherCameraRunningExcludingBuiltIn: false, at: 14.0) == false)
    }

    @Test("MeterBarMath keeps Duck/Drop independent of pitch and clamps HUD inside visibleFrame")
    func meterBarMathAndHudClamping() {
        // Pure pitch-only tilt has verticalDrop == 0 -> Duck/Drop bar MUST stay 0%!
        #expect(MeterBarMath.duckDropProgress(verticalDrop: 0.0, threshold: 0.06, clippedBottomEdge: false, faceLostAfterDuck: false) == 0.0)
        #expect(MeterBarMath.duckDropProgress(verticalDrop: 0.06, threshold: 0.06, clippedBottomEdge: false, faceLostAfterDuck: false) == 1.0)
        #expect(MeterBarMath.duckDropProgress(verticalDrop: 0.01, threshold: 0.06, clippedBottomEdge: true, faceLostAfterDuck: false) >= 1.2)

        let screen = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let offscreen = CGRect(x: 2200, y: -300, width: 386, height: 396)
        let clamped = MeterBarMath.clampPanelFrame(offscreen, within: screen)
        #expect(screen.contains(clamped))
    }
}
