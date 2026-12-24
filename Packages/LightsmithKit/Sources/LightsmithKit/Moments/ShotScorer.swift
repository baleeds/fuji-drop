#if canImport(Vision)
import CoreGraphics
import CoreImage
import Vision

/// Measures one frame for best-shot ranking. Pass the oriented 1920 px preview: sharpness needs
/// the full preview resolution (downscaling hides missed focus).
public enum ShotScorer {
    public enum ScoreError: Error { case noBitmap }

    /// Faces, subject region and focus. Synchronous and CPU/ANE heavy: run it off the
    /// cooperative thread pool.
    public static func measure(_ image: CGImage) throws -> ShotScore {
        let faces = VNDetectFaceCaptureQualityRequest()
        let saliency = VNGenerateAttentionBasedSaliencyImageRequest()
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([faces, saliency])

        let faceObservations = faces.results ?? []
        let quality = faceObservations.compactMap(\.faceCaptureQuality).max()

        // Where to measure focus: faces (with some margin for hair and eyes at the edge of the
        // box), else the salient subject, else the middle of the frame.
        let region: CGRect
        if let box = union(faceObservations.map(\.boundingBox)) {
            region = box.insetBy(dx: -box.width * 0.25, dy: -box.height * 0.25)
        } else if let box = union(saliency.results?.first?.salientObjects?.map(\.boundingBox) ?? []) {
            region = box
        } else {
            region = CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6)
        }
        let focus = topLeft(region).intersection(unit)

        // Eyes from the face models' blink scores (FaceParts.eyeOpenness); nil if they can't load.
        let models = try? FaceModels.shared()
        let picture = CIImage(cgImage: image)
        let faceBoxes: [FaceBox] = faceObservations
            .filter { $0.boundingBox.width >= minCloseUpWidth }
            .map { face in
                let eyes = models.flatMap { try? FaceParts.eyeOpenness(face, in: picture, models: $0) }
                return FaceBox(rect: topLeft(face.boundingBox), eyeOpenness: eyes) // unclipped
            }

        guard let gray = GrayImage(image) else { throw ScoreError.noBitmap }
        return ShotScore(sharpness: Sharpness.score(gray, region: focus.isNull ? unit : focus),
                         faceQuality: quality, faces: faceBoxes)
    }

    /// Faces narrower than this fraction of the frame (under ~75 px in the 1920 px preview)
    /// aren't worth a close-up.
    static let minCloseUpWidth: CGFloat = 0.04

    private static let unit = CGRect(x: 0, y: 0, width: 1, height: 1)

    /// A Vision rect (bottom-left origin) in the bitmap's top-left coordinates.
    static func topLeft(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: 1 - r.maxY, width: r.width, height: r.height)
    }

    /// Vision's overall aesthetics score (-1…1) and whether it's a utility shot (a receipt, a
    /// screenshot, a document), or nil where it isn't supported.
    public static func aesthetics(of image: CGImage) async -> (score: Float, isUtility: Bool)? {
        guard let result = try? await CalculateImageAestheticsScoresRequest().perform(on: image) else { return nil }
        return (result.overallScore, result.isUtility)
    }

    private static func union(_ rects: [CGRect]) -> CGRect? {
        guard var result = rects.first else { return nil }
        for r in rects.dropFirst() { result = result.union(r) }
        return result
    }
}
#endif
