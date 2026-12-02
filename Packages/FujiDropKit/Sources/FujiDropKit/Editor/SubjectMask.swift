import CoreImage
import CoreVideo
import Foundation
import Vision

/// The photo's subject, and so its background, for the Masks tool's Subject and Background.
///
/// From Vision's foreground instance mask (what "lift subject" picks: people, animals, the
/// main objects), all instances together. Measured from `EditMasks`' fixed decode and kept at
/// its size, laid over the picture along its edges like the people masks.
public struct SubjectMask: @unchecked Sendable {
    /// 0…1 per pixel, one-channel, at the decode's size. The background is its inverse.
    public let subject: CIImage
    /// Share of the picture that's the subject.
    public let coverage: Double
    /// The subject's and the background's tones (in the fixed decode), for their Contrast.
    public let subjectTones: RegionTones
    public let backgroundTones: RegionTones

    /// A subject smaller than this, or one filling nearly the whole frame, isn't offered: there's
    /// no useful split.
    static let coverageRange = 0.01...0.95

    /// Measures an RGBA8 sRGB picture. Nil when Vision finds no subject (or fails).
    static func measure(_ cg: CGImage) throws -> SubjectMask? {
        guard let bytes = EditRenderer.rgba8Bytes(cg) else { return nil }
        let w = cg.width, h = cg.height, row = cg.bytesPerRow
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        try VisionGate.perform([request], on: handler)
        guard let observation = request.results?.first, !observation.allInstances.isEmpty else { return nil }
        let buffer = try observation.generateScaledMaskForImage(forInstances: observation.allInstances, from: handler)
        guard let values = Self.floats(buffer, width: w, height: h) else { return nil }

        var subjectLumas: [Float] = [], backgroundLumas: [Float] = []
        var sum: Float = 0
        // Tones from every other pixel each way: plenty for a median.
        for y in 0..<h {
            for x in 0..<w {
                let p = values[y * w + x]
                sum += p
                guard (x | y) & 1 == 0 else { continue }
                let o = y * row + x * 4
                let luma = Float(SRGB.luma(Double(bytes[o]) / 255, Double(bytes[o + 1]) / 255, Double(bytes[o + 2]) / 255))
                if p > 0.5 { subjectLumas.append(luma) } else { backgroundLumas.append(luma) }
            }
        }
        let coverage = Double(sum) / Double(w * h)
        guard coverageRange.contains(coverage) else { return nil }
        return SubjectMask(subject: EditRenderer.lumaImage(values, width: w, height: h), coverage: coverage,
                           subjectTones: RegionTones(lumas: subjectLumas, weights: []),
                           backgroundTones: RegionTones(lumas: backgroundLumas, weights: []))
    }

    /// A one-channel float mask buffer as 0…1 values, rows top-down, at `width`×`height`.
    private static func floats(_ buffer: CVPixelBuffer, width: Int, height: Int) -> [Float]? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_OneComponent32Float,
              CVPixelBufferGetWidth(buffer) == width, CVPixelBufferGetHeight(buffer) == height else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        var out = [Float](repeating: 0, count: width * height)
        for y in 0..<height {
            let line = base.advanced(by: y * stride).assumingMemoryBound(to: Float.self)
            for x in 0..<width { out[y * width + x] = min(max(line[x], 0), 1) }
        }
        return out
    }
}
