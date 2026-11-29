import Foundation

/// The whole burst stack: decode each RAF (LibRaw, one at a time), stack (`BurstStacker`),
/// clean colour and write a 16-bit linear DNG and JPEG exactly like a single DNG save
/// (`DNGConverter`), so the editor renders it the same way. Blocking and heavy (several
/// seconds, about 100 MB per frame): run it on a background queue.
public enum StackPipeline {
    /// Frames beyond this are left out: each decoded X-T1 frame holds ~96 MB until the stack
    /// is done, and √5 is already over 2× less noise.
    public static let maxFrames = 5

    public struct Output: Sendable {
        public var dng: URL
        public var jpeg: URL
        public var framesUsed: Int
        /// Average frames behind each pixel; √ of it is the noise reduction.
        public var averageFrames: Float
        public var report: [String]
    }

    /// - Parameters:
    ///   - raws: the burst's RAFs, `reference` among them.
    ///   - reference: the frame being edited: the others are aligned to it and only fill in
    ///     where they agree with it.
    ///   - preview: the reference's embedded camera JPEG, for brightness (as `DNGConverter`).
    ///   - name: file name without extension, e.g. `DSCF1234-stack`.
    public static func run(raws: [URL], reference: Int, preview: URL?, name: String, into directory: URL,
                           progress: (String) -> Void = { _ in }) throws -> Output {
        guard raws.count >= 2, raws.indices.contains(reference) else { throw BurstStacker.StackError.notEnoughFrames }
        var laps = Laps()
        var frames: [XTransImage] = []
        for (i, raw) in raws.enumerated() {
            progress("Decoding \(i + 1) of \(raws.count)")
            frames.append(try XTransDecoder.decode(raw))
            laps.lap("Decoded \(raw.lastPathComponent)")
        }

        progress("Stacking")
        let stacked = try BurstStacker.stack(frames, reference: reference)
        frames = [] // free the decoded frames before cleaning and writing
        laps.lap("Stacked \(raws.count) frames (reference \(raws[reference].lastPathComponent))")

        progress("Writing")
        let frame = stacked.image
        let native = ColorCleanup.clean(frame)
        laps.lap("Cleaned colour")
        let image = LinearImage(width: frame.width, height: frame.height, samples: .integer(native),
                                crop: stacked.crop, wb: frame.wb, camXYZ: frame.camXYZ,
                                make: frame.make, model: frame.model, properties: frame.properties)
        let files = try LinearOutput.write(image, unit: 1 / 65535,
                                           camera: preview.flatMap { ImageLoading.thumbnail(at: $0, maxPixelSize: 512) },
                                           metadataFrom: raws[reference], name: name, into: directory,
                                           compression: .losslessJPEG)
        laps.lap("Wrote JPEG and DNG (\(files.report))")
        return Output(dng: files.dng, jpeg: files.jpeg, framesUsed: stacked.framesUsed,
                      averageFrames: stacked.averageFrames, report: stacked.report + laps.lines)
    }
}
