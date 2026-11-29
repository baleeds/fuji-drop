import Foundation

/// Converts one RAF to a linear DNG and a JPEG from the same decode (docs/HDR-PLAN.md, step 3,
/// "Save RAW as DNG"): LibRaw's Markesteijn demosaic plus the false-colour cleanup, written as
/// 16-bit integer LinearRaw with lossless JPEG compression, and a JPEG rendered with
/// `LinearRenderer` instead of Apple's RAW filter. Blocking and heavy: run it on a background
/// queue.
public enum DNGConverter {
    public struct Output: Sendable {
        public var dng: URL
        public var jpeg: URL
        public var report: [String]
    }

    /// - Parameters:
    ///   - preview: the RAF's embedded camera JPEG (the cached preview). The JPEG and the DNG's
    ///     BaselineExposure are matched to its brightness, which also covers DR200/DR400.
    ///   - name: file name without extension, e.g. `DSCF1234`.
    public static func convert(raw: URL, preview: URL?, name: String, into directory: URL) throws -> Output {
        var laps = Laps()
        let frame = try XTransDecoder.decode(raw)
        laps.lap("Decoded")
        let files = try write(frame, crop: (0, 0, frame.width, frame.height), preview: preview, metadataFrom: raw,
                              name: name, into: directory, laps: &laps)
        return Output(dng: files.dng, jpeg: files.jpeg, report: laps.lines)
    }

    /// Cleans colour and writes one decoded (or stacked) frame as a 16-bit linear DNG and a
    /// JPEG. Burst stacks use this too, so they render like a single DNG save.
    static func write(_ frame: consuming XTransImage, crop: (x: Int, y: Int, width: Int, height: Int), preview: URL?,
                      metadataFrom raw: URL, name: String, into directory: URL, laps: inout Laps) throws -> LinearOutput.Files {
        var frame = frame
        let native = ColorCleanup.clean(frame)
        frame.pixels = [] // done with the white-balanced copy
        laps.lap("Cleaned colour")
        let image = LinearImage(width: frame.width, height: frame.height, samples: .integer(native),
                                crop: crop, wb: frame.wb, camXYZ: frame.camXYZ,
                                make: frame.make, model: frame.model, properties: frame.properties)
        let files = try LinearOutput.write(image, unit: 1 / 65535,
                                           camera: preview.flatMap { ImageLoading.thumbnail(at: $0, maxPixelSize: 512) },
                                           metadataFrom: raw, name: name, into: directory, compression: .losslessJPEG)
        laps.lap("Wrote JPEG and DNG (\(files.report))")
        return files
    }
}
