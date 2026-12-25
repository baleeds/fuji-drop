import CoreGraphics
import CoreImage
import Foundation

/// The last step shared by DNG saves and merges: write the DNG with a BaselineExposure that
/// opens it as bright as its RAF (the reference frame's, for a merge), in Core Image and so in
/// the editor, then render its JPEG and preview the way an unedited RAF save is rendered
/// (`RAWRenderer.renderImage`: the editor's start on the default stock). So a DNG save or a
/// merge looks like the RAF saves around it (`MergeOutputProbeTests`, Dec 7, 2026: the
/// `LinearRenderer` JPEGs these replaced were 0.6–2.2 EV darker).
enum LinearOutput {
    struct Files {
        var dng: URL
        var jpeg: URL
        /// The DNG's BaselineExposure and where it came from, for the log.
        var report: String
    }

    /// - Parameters:
    ///   - stops: how far below the RAF's saturation the samples' saturation sits, in stops
    ///     (a merge's storage headroom, `MergedImage.stored`); 0 for a single frame. Also the
    ///     BaselineExposure when neither the RAF nor `camera` can be read.
    ///   - camera: the camera's JPEG of the (reference) frame, any size: matched instead when
    ///     Core Image can't read the RAF.
    ///   - metadataFrom: the (reference) RAF: its BaselineExposure, DR mode and EXIF.
    ///   - jpegLongEdge: the JPEG's long edge; nil for full size. Full size costs as much
    ///     memory as an unedited RAF save (~550 MB on the Mac), which a merge can't add to its own.
    static func write(_ image: LinearImage, stops: Double = 0, camera: CGImage?,
                      metadataFrom raw: URL, name: String, into directory: URL, jpegLongEdge: Double? = nil,
                      compression: DNGWriter.Compression) throws -> Files {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // The camera's own matrices, as the editor's RAF backing has them (`LibRawBacking`):
        // with LibRaw's single Adobe matrix, saturated reds render bluer and lighter than the RAF.
        let profile = DCPProfile(model: image.model)
        // A smaller DNG to render the preview from: half size when it also makes the JPEG.
        let small = downsample(image, factor: jpegLongEdge == nil ? 4 : 2)
        let probe = directory.appendingPathComponent("\(name)-probe.dng")
        defer { try? FileManager.default.removeItem(at: probe) }

        // The same linear data as the RAF, so the RAF's own BaselineExposure, read without
        // decoding it (a RAF decode, even a 256 px draft, keeps ~370 MB), plus the DR stops the
        // editor adds to a RAF (`EditRenderer.Source.exposurePushStops`) and can't read from a DNG.
        var baseline = stops, from = "fallback"
        if let rafBaseline = CIRAWFilter(imageURL: raw)?.baselineExposure {
            let dr = Cameras.profile(of: raw).makerNotes(of: raw)?.exposurePushStops ?? 0
            baseline = Double(rafBaseline) + dr + stops
            from = String(format: "RAF %+.2f%@%@", rafBaseline, dr > 0 ? String(format: ", DR +%.0f", dr) : "",
                          stops != 0 ? String(format: ", storage %+.0f", stops) : "")
        } else if let camera {
            // Its own file: the render below mustn't read Core Image's cache of this one.
            let unmatched = directory.appendingPathComponent("\(name)-unmatched.dng")
            defer { try? FileManager.default.removeItem(at: unmatched) }
            try DNGWriter.write(small, to: unmatched, baselineExposure: 0, preview: nil, profile: profile)
            if let filter = CIRAWFilter(imageURL: unmatched) {
                baseline = Double(RAWRenderer.matchExposure(filter, to: camera, passes: 3, range: -4...8, draft: false))
                from = "camera JPEG"
            }
        }

        // The preview (and a small JPEG) rendered from the smaller DNG as the JPEG is: one
        // editor render. A full-size JPEG is rendered from the DNG itself.
        try DNGWriter.write(small, to: probe, baselineExposure: baseline, preview: nil, profile: profile)
        var rendered: CGImage?, note = ""
        do { rendered = try RAWRenderer.renderImage(from: probe, longEdge: jpegLongEdge) } catch {
            note = "; preview render failed: \(error.localizedDescription)"
        }
        let preview = rendered.flatMap { Self.preview($0, maxSide: 1024) }
        let dng = directory.appendingPathComponent("\(name).DNG")
        try DNGWriter.write(image, to: dng, baselineExposure: baseline, preview: preview, compression: compression,
                            profile: profile)
        let jpeg = directory.appendingPathComponent("\(name).JPG")
        // The probe's render when it's the JPEG's size, else from the DNG (at the asked size).
        let shown = try (jpegLongEdge == nil ? nil : rendered) ?? RAWRenderer.renderImage(from: dng, longEdge: jpegLongEdge)
        try RAWRenderer.writeJPEG(shown, metadataFrom: raw, to: jpeg)
        return Files(dng: dng, jpeg: jpeg, report: String(format: "BaselineExposure %+.2f (%@)", baseline, from) + note)
    }

    /// Box-downsampled copy, rows in parallel.
    static func downsample(_ image: LinearImage, factor f: Int) -> LinearImage {
        let w = image.width / f, h = image.height / f
        func shrink<T>(_ px: [T], _ toFloat: (T) -> Float, _ fromFloat: (Float) -> T, zero: T) -> [T] {
            var out = [T](repeating: zero, count: w * h * 3)
            out.withUnsafeMutableBufferPointer { dst in
                px.withUnsafeBufferPointer { src in
                    let dst = SendableBox(dst), src = SendableBox(src)
                    DispatchQueue.concurrentPerform(iterations: h) { y in
                        for x in 0..<w {
                            for c in 0..<3 {
                                var s: Float = 0
                                for dy in 0..<f {
                                    for dx in 0..<f { s += toFloat(src.value[((y * f + dy) * image.width + x * f + dx) * 3 + c]) }
                                }
                                dst.value[(y * w + x) * 3 + c] = fromFloat(s / Float(f * f))
                            }
                        }
                    }
                }
            }
            return out
        }
        var small = image
        small.width = w
        small.height = h
        switch image.samples {
        case .half(let px): small.samples = .half(shrink(px, { Float($0) }, { Float16($0) }, zero: 0))
        case .integer(let px): small.samples = .integer(shrink(px, { Float($0) }, { UInt16($0.rounded()) }, zero: 0))
        }
        let c = image.crop
        small.crop = (c.x / f, c.y / f, min(c.width / f, w - c.x / f), min(c.height / f, h - c.y / f))
        return small
    }

    /// The DNG's IFD0 preview: `image` scaled to fit `maxSide`, as 8-bit RGB.
    static func preview(_ image: CGImage, maxSide: Int) -> DNGWriter.Preview? {
        let scale = min(1, Double(maxSide) / Double(max(image.width, image.height)))
        let w = max(1, Int(Double(image.width) * scale)), h = max(1, Int(Double(image.height) * scale))
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &rgba, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var rgb = [UInt8](repeating: 0, count: w * h * 3)
        for i in 0..<w * h {
            rgb[i * 3] = rgba[i * 4]; rgb[i * 3 + 1] = rgba[i * 4 + 1]; rgb[i * 3 + 2] = rgba[i * 4 + 2]
        }
        return DNGWriter.Preview(width: w, height: h, rgb: rgb)
    }
}

/// Times the steps of a pipeline for its log ("Decoded in 2.31 s").
struct Laps {
    private(set) var lines: [String] = []
    private var started = Date()

    mutating func lap(_ what: String) {
        lines.append(String(format: "%@ in %.2f s", what, Date().timeIntervalSince(started)))
        started = Date()
    }
}
