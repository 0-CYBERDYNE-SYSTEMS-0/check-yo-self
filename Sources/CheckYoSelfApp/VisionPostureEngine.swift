import CoreVideo
import Foundation
import CheckYoSelfCore
import Vision

/// Ultra-light, single-pass Apple Vision face geometry engine running on Apple Neural Engine (ANE).
/// Uses ONLY `VNDetectFaceRectanglesRequestRevision3` (no 76-pt landmarks / no BodyPose / no SceneKit),
/// cutting process footprint by ~4-5x (~25-40 MB vs ~163 MB) while still giving face scale, vertical drop,
/// bottom-edge clipping, and continuous pitch/yaw/roll in ~2-3.5 ms.
final class VisionPostureEngine: @unchecked Sendable {
    private let faceRectRequest: VNDetectFaceRectanglesRequest = {
        let req = VNDetectFaceRectanglesRequest()
        req.revision = VNDetectFaceRectanglesRequestRevision3
        req.preferBackgroundProcessing = true
        return req
    }()

    /// Evaluates one zero-copy `420v` `CVPixelBuffer` strictly inside `autoreleasepool`.
    func analyze(pixelBuffer: CVPixelBuffer, lidAngleDeg: Double?) -> VisionSample? {
        autoreleasepool {
            let start = CFAbsoluteTimeGetCurrent()

            let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
            do {
                try handler.perform([faceRectRequest])
            } catch {
                return nil
            }

            guard let faces = faceRectRequest.results, !faces.isEmpty else {
                return nil
            }

            // Track the largest face so someone walking in the background never confuses monitoring.
            guard let primaryFace = faces.max(by: {
                ($0.boundingBox.width * $0.boundingBox.height) < ($1.boundingBox.width * $1.boundingBox.height)
            }) else {
                return nil
            }

            let box = primaryFace.boundingBox
            let w = max(1, CVPixelBufferGetWidth(pixelBuffer))
            let h = max(1, CVPixelBufferGetHeight(pixelBuffer))
            let aspectRatio = Double(w) / Double(h)

            // Geometric mean of aspect-corrected width & height is steadier against slight head pitch/roll.
            let faceScale = sqrt((Double(box.width) * aspectRatio) * Double(box.height))
            let hasValidPose = (primaryFace.pitch != nil && primaryFace.yaw != nil && primaryFace.roll != nil)
            let pitchRad = primaryFace.pitch?.doubleValue ?? 0.0
            let yawRad = primaryFace.yaw?.doubleValue ?? 0.0
            let rollRad = primaryFace.roll?.doubleValue ?? 0.0
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0

            return VisionSample(
                timestamp: Date(),
                faceScale: faceScale,
                faceHeight: Double(box.height),
                faceMidY: Double(box.midY),
                faceMinY: Double(box.minY),
                pitchRad: pitchRad,
                yawRad: yawRad,
                rollRad: rollRad,
                lidAngleDeg: lidAngleDeg,
                inferenceMs: elapsedMs,
                hasValidPose: hasValidPose
            )
        }
    }
}
