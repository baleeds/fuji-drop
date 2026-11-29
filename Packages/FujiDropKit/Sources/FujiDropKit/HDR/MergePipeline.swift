import Foundation

/// The whole merge for a group of frames (bracket, burst, or both): decode each RAF (LibRaw,
/// one at a time), merge (`FrameMerger`), write a linear DNG and a JPEG rendered from the merged
/// data. Blocking and heavy (several seconds, about 100 MB per frame): run it on a background
/// queue.
public enum MergePipeline {
    /// Frames beyond this aren't merged: each decoded X-T1 frame holds ~96 MB until the merge
    /// is done. Six covers a burst of two three-frame brackets.
    public static let maxFrames = 6

    public enum MergeError: LocalizedError {
        case tooManyFrames(Int)

        public var errorDescription: String? {
            if case .tooManyFrames(let n) = self { return "\(n) frames is more than the \(maxFrames) a merge can hold" }
            return nil
        }
    }

    public struct Output: Sendable {
        public var dng: URL
        public var jpeg: URL
        public var framesUsed: Int
        /// Light behind each pixel, in reference frames: √ of it is the noise reduction.
        public var averageLight: Float
        /// Range gained over one frame, in stops.
        public var rangeStops: Float
        /// Log lines: timings and per-frame alignment, exposure and agreement.
        public var report: [String]

        /// "3 frames · noise ÷ 1.9 · +2 stops", for the merged frame's label.
        public var summary: String {
            var parts = ["\(framesUsed) frames", String(format: "noise ÷ %.1f", Double(averageLight).squareRoot())]
            if rangeStops >= 0.5 { parts.append(String(format: "+%.0f stops", rangeStops.rounded())) }
            return parts.joined(separator: " · ")
        }
    }

    /// - Parameters:
    ///   - raws: the group's RAFs, any order, at most `maxFrames`.
    ///   - reference: index of the frame the others are aligned to and checked against: it
    ///     decides what moving things look like (`BracketFinder.referenceIndex` for the middle
    ///     exposure).
    ///   - previews: each RAF's embedded camera JPEG (same order), if available. The reference
    ///     frame's sets the JPEG's brightness and the DNG's BaselineExposure, so the merge opens
    ///     as bright as the camera showed that frame (this also covers DR200/DR400).
    ///   - name: file name without extension, e.g. `DSCF2729-merged`.
    public static func run(raws: [URL], reference: Int, previews: [URL?], name: String, into directory: URL,
                           progress: (String) -> Void = { _ in }) throws -> Output {
        guard raws.count >= 2, raws.indices.contains(reference) else { throw FrameMerger.MergeError.notEnoughFrames }
        guard raws.count <= maxFrames else { throw MergeError.tooManyFrames(raws.count) }
        var laps = Laps()
        // Decode one after another: each needs a few hundred MB while running.
        var frames: [XTransImage] = []
        for (i, raw) in raws.enumerated() {
            progress("Decoding \(i + 1) of \(raws.count)")
            frames.append(try XTransDecoder.decode(raw))
            laps.lap("Decoded \(raw.lastPathComponent)")
        }

        progress("Merging")
        let merged = try FrameMerger.merge(&frames, reference: reference) // empties `frames`
        laps.lap("Merged \(merged.framesUsed) of \(raws.count) frames (reference \(raws[reference].lastPathComponent))")

        progress("Writing DNG and JPEG")
        let camera = previews.indices.contains(reference)
            ? previews[reference].flatMap { ImageLoading.thumbnail(at: $0, maxPixelSize: 512) } : nil
        // Merged values are in units of `scale` × the reference's saturation, so the tone
        // curve's shoulder rolls off the highlights the merge recovered.
        let files = try LinearOutput.write(merged.image, unit: merged.scale, camera: camera,
                                           fallbackBaseline: Double(log2(merged.scale)), metadataFrom: raws[reference],
                                           name: name, into: directory, compression: .none)
        laps.lap("Wrote JPEG and DNG (\(files.report))")
        return Output(dng: files.dng, jpeg: files.jpeg, framesUsed: merged.framesUsed, averageLight: merged.averageLight,
                      rangeStops: merged.rangeStops, report: merged.report + laps.lines)
    }
}
