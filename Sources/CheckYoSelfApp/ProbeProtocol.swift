import Foundation
import CheckYoSelfCore

/// Newline-delimited JSON event emitted by `check-yo-self --probe` / `check-yo-self --stream`
/// and parsed by the 13 MB menu-bar host process.
struct ProbeWireEvent: Codable, Sendable {
    enum Kind: String, Codable, Sendable {
        case sample
        case noFace
        case error
    }

    let kind: Kind
    let faceScale: Double?
    let faceHeight: Double?
    let faceMidY: Double?
    let faceMinY: Double?
    let pitchRad: Double?
    let yawRad: Double?
    let rollRad: Double?
    let inferenceMs: Double?
    let message: String?

    static func sample(_ s: VisionSample) -> ProbeWireEvent {
        ProbeWireEvent(
            kind: .sample,
            faceScale: s.faceScale,
            faceHeight: s.faceHeight,
            faceMidY: s.faceMidY,
            faceMinY: s.faceMinY,
            pitchRad: s.pitchRad,
            yawRad: s.yawRad,
            rollRad: s.rollRad,
            inferenceMs: s.inferenceMs,
            message: nil
        )
    }

    static var noFace: ProbeWireEvent {
        ProbeWireEvent(
            kind: .noFace,
            faceScale: nil,
            faceHeight: nil,
            faceMidY: nil,
            faceMinY: nil,
            pitchRad: nil,
            yawRad: nil,
            rollRad: nil,
            inferenceMs: nil,
            message: nil
        )
    }

    static func error(_ msg: String) -> ProbeWireEvent {
        ProbeWireEvent(
            kind: .error,
            faceScale: nil,
            faceHeight: nil,
            faceMidY: nil,
            faceMinY: nil,
            pitchRad: nil,
            yawRad: nil,
            rollRad: nil,
            inferenceMs: nil,
            message: msg
        )
    }

    func toVisionSample(lidAngleDeg: Double?) -> VisionSample? {
        guard kind == .sample,
              let faceHeight,
              let faceMidY,
              let pitchRad,
              let yawRad,
              let rollRad else {
            return nil
        }
        return VisionSample(
            timestamp: Date(),
            faceScale: faceScale ?? faceHeight,
            faceHeight: faceHeight,
            faceMidY: faceMidY,
            faceMinY: faceMinY ?? max(0.0, faceMidY - faceHeight / 2.0),
            pitchRad: pitchRad,
            yawRad: yawRad,
            rollRad: rollRad,
            lidAngleDeg: lidAngleDeg,
            inferenceMs: inferenceMs ?? 0
        )
    }
}
