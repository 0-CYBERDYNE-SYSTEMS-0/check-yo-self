import Foundation
import CheckYoSelfCore

/// Typed error codes emitted by camera workers or host IPC handling.
public enum WorkerErrorCode: String, Codable, Equatable, Sendable {
    case cameraUnavailable = "camera_unavailable"
    case cameraInUse = "camera_in_use"
    case cameraStartFailed = "camera_start_failed"
    case workerTimeout = "worker_timeout"
    case workerCrashed = "worker_crashed"
    case ipcOverflow = "ipc_overflow"
    case invalidPayload = "invalid_payload"
    case unauthorizedParent = "unauthorized_parent"
}

/// Typed outcome for a single camera capture burst inside `CaptureController`.
public enum BurstOutcome: Sendable, Equatable {
    case sample(VisionSample)
    case noFace
    case error(WorkerErrorCode)
}

/// Newline-delimited JSON event emitted by `check-yo-self --probe` / `check-yo-self --stream`
/// and parsed by the menu-bar host process.
public struct ProbeWireEvent: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case sample
        case noFace
        case error
    }

    public let kind: Kind
    public let faceScale: Double?
    public let faceHeight: Double?
    public let faceMidY: Double?
    public let faceMinY: Double?
    public let pitchRad: Double?
    public let yawRad: Double?
    public let rollRad: Double?
    public let hasValidPose: Bool?
    public let inferenceMs: Double?
    public let message: String?

    public init(
        kind: Kind,
        faceScale: Double?,
        faceHeight: Double?,
        faceMidY: Double?,
        faceMinY: Double?,
        pitchRad: Double?,
        yawRad: Double?,
        rollRad: Double?,
        hasValidPose: Bool? = nil,
        inferenceMs: Double?,
        message: String?
    ) {
        self.kind = kind
        self.faceScale = faceScale
        self.faceHeight = faceHeight
        self.faceMidY = faceMidY
        self.faceMinY = faceMinY
        self.pitchRad = pitchRad
        self.yawRad = yawRad
        self.rollRad = rollRad
        self.hasValidPose = hasValidPose
        self.inferenceMs = inferenceMs
        self.message = message
    }

    public static func sample(_ s: VisionSample) -> ProbeWireEvent {
        ProbeWireEvent(
            kind: .sample,
            faceScale: s.faceScale,
            faceHeight: s.faceHeight,
            faceMidY: s.faceMidY,
            faceMinY: s.faceMinY,
            pitchRad: s.pitchRad,
            yawRad: s.yawRad,
            rollRad: s.rollRad,
            hasValidPose: s.hasValidPose,
            inferenceMs: s.inferenceMs,
            message: nil
        )
    }

    public static var noFace: ProbeWireEvent {
        ProbeWireEvent(
            kind: .noFace,
            faceScale: nil,
            faceHeight: nil,
            faceMidY: nil,
            faceMinY: nil,
            pitchRad: nil,
            yawRad: nil,
            rollRad: nil,
            hasValidPose: nil,
            inferenceMs: nil,
            message: nil
        )
    }

    public static func error(_ code: WorkerErrorCode) -> ProbeWireEvent {
        error(code.rawValue)
    }

    public static func error(_ msg: String) -> ProbeWireEvent {
        ProbeWireEvent(
            kind: .error,
            faceScale: nil,
            faceHeight: nil,
            faceMidY: nil,
            faceMinY: nil,
            pitchRad: nil,
            yawRad: nil,
            rollRad: nil,
            hasValidPose: nil,
            inferenceMs: nil,
            message: msg
        )
    }

    /// Validates all numeric fields for finiteness and sane geometric bounds before constructing `VisionSample`.
    /// Rejects `NaN`, `Inf`, out-of-range coordinates (`0.0...1.5`), out-of-range radians (`-.pi... .pi`), and negative inference times.
    public func toVisionSample(lidAngleDeg: Double?, timestamp: Date = Date()) -> VisionSample? {
        guard kind == .sample,
              let faceHeight,
              let faceMidY,
              let pitchRad,
              let yawRad,
              let rollRad else {
            return nil
        }

        let resolvedScale = faceScale ?? faceHeight
        let resolvedMinY = faceMinY ?? max(0.0, faceMidY - faceHeight / 2.0)
        let resolvedInference = inferenceMs ?? 0.0

        guard resolvedScale.isFinite, (0.0...1.5).contains(resolvedScale),
              faceHeight.isFinite, (0.0...1.5).contains(faceHeight),
              faceMidY.isFinite, (0.0...1.5).contains(faceMidY),
              resolvedMinY.isFinite, (0.0...1.5).contains(resolvedMinY),
              pitchRad.isFinite, (-.pi ... .pi).contains(pitchRad),
              yawRad.isFinite, (-.pi ... .pi).contains(yawRad),
              rollRad.isFinite, (-.pi ... .pi).contains(rollRad),
              resolvedInference.isFinite, resolvedInference >= 0.0 else {
            return nil
        }

        if let lidAngleDeg, (!lidAngleDeg.isFinite || !(0.0...185.0).contains(lidAngleDeg)) {
            return nil
        }

        return VisionSample(
            timestamp: timestamp,
            faceScale: resolvedScale,
            faceHeight: faceHeight,
            faceMidY: faceMidY,
            faceMinY: resolvedMinY,
            pitchRad: pitchRad,
            yawRad: yawRad,
            rollRad: rollRad,
            lidAngleDeg: lidAngleDeg,
            inferenceMs: resolvedInference,
            hasValidPose: hasValidPose ?? true
        )
    }
}

/// Thread-safe incremental NDJSON decoder with strict per-line byte ceiling (`maxLineBytes = 65_536`).
/// If a line exceeds `maxLineBytes` without a newline, drops the oversized payload, emits `.error(.ipcOverflow)`,
/// and sets `didOverflow = true` so the caller terminates the misbehaving worker cleanly.
public final class LineAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private let maxLineBytes: Int
    private var buffer = Data()
    private var firstEvent: ProbeWireEvent?
    private var discardingUntilNewline = false
    private var overflowed = false
    private let decoder = JSONDecoder()

    public init(maxLineBytes: Int = WorkerBudgets.maxIpcLineBytes) {
        self.maxLineBytes = max(64, maxLineBytes)
    }

    public var didOverflow: Bool {
        lock.lock()
        defer { lock.unlock() }
        return overflowed
    }

    public func append(_ data: Data) -> [ProbeWireEvent] {
        lock.lock()
        defer { lock.unlock() }
        guard !data.isEmpty else { return [] }

        var events: [ProbeWireEvent] = []
        let newline = UInt8(ascii: "\n")
        var cursor = data.startIndex

        while cursor < data.endIndex {
            if discardingUntilNewline {
                if let nl = data[cursor...].firstIndex(of: newline) {
                    discardingUntilNewline = false
                    cursor = data.index(after: nl)
                    continue
                } else {
                    return events
                }
            }

            if let nl = data[cursor...].firstIndex(of: newline) {
                let chunkLen = data.distance(from: cursor, to: nl)
                if buffer.count + chunkLen > maxLineBytes {
                    buffer.removeAll(keepingCapacity: false)
                    overflowed = true
                    let err = ProbeWireEvent.error(.ipcOverflow)
                    events.append(err)
                    if firstEvent == nil { firstEvent = err }
                } else {
                    buffer.append(data[cursor..<nl])
                    if !buffer.isEmpty {
                        if let ev = try? decoder.decode(ProbeWireEvent.self, from: buffer) {
                            events.append(ev)
                            if firstEvent == nil { firstEvent = ev }
                        }
                        buffer.removeAll(keepingCapacity: true)
                    }
                }
                cursor = data.index(after: nl)
            } else {
                let remaining = data.distance(from: cursor, to: data.endIndex)
                if buffer.count + remaining > maxLineBytes {
                    buffer.removeAll(keepingCapacity: false)
                    discardingUntilNewline = true
                    overflowed = true
                    let err = ProbeWireEvent.error(.ipcOverflow)
                    events.append(err)
                    if firstEvent == nil { firstEvent = err }
                } else {
                    buffer.append(data[cursor..<data.endIndex])
                }
                break
            }
        }

        return events
    }

    public func takeFirstOrFlush() -> ProbeWireEvent? {
        lock.lock()
        defer { lock.unlock() }
        if let firstEvent {
            return firstEvent
        }
        let tail = flushLocked()
        if let first = tail.first {
            firstEvent = first
            return first
        }
        return nil
    }

    public func flushRemainingAll() -> [ProbeWireEvent] {
        lock.lock()
        defer { lock.unlock() }
        return flushLocked()
    }

    private func flushLocked() -> [ProbeWireEvent] {
        guard !discardingUntilNewline, !buffer.isEmpty else {
            buffer.removeAll(keepingCapacity: false)
            return []
        }
        let tail = buffer
        buffer.removeAll(keepingCapacity: false)
        if let ev = try? decoder.decode(ProbeWireEvent.self, from: tail) {
            return [ev]
        }
        return []
    }
}
