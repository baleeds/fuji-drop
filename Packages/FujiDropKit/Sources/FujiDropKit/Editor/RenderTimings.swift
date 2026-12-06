import CoreGraphics
import CoreImage
import Foundation

/// The masks plan's baseline timings (`docs/MASKS-PLAN.md`, step P0): what the editor's mask work
/// costs today, measured the same way on the Mac (`RenderTimingsTests`) and the phone (the
/// editor's ⋯ menu, Time Renders). Every number comes from the real paths: `PhotoReading`,
/// `PhotoEngine`'s preview and zoomed renders, `EditRenderer.finish`.
///
/// The edit is made here, not taken from the editor, so both machines time the same thing: Auto
/// on the opened photo with its region recipe (the masks it sets), as Auto would give it.
/// Blocking, about a minute on the phone; renders nothing else meanwhile.
public enum RenderTimings {
    /// The report, a line per measurement. `progress` hears each section's name as it starts,
    /// and each line of the report as it's measured (so a run that never ends still leaves them).
    public static func measure(_ source: EditRenderer.Source, progress: @escaping (String) -> Void = { _ in }) throws -> String {
        var out = Report(emit: progress)
        out.line("RENDER TIMINGS \(source.url.lastPathComponent), \(Self.machine)")

        // The reading, cold: today's fixed decode (what the reference decode replaces) and every
        // model.
        progress("reading")
        let opened = EditSettings.unedited(source)
        let reading = PhotoReading(source, baseExposure: opened.baseExposure)
        let clock = ContinuousClock()
        var masks: EditMasks!
        let readingTime = try clock.measure { masks = try reading.masks }
        out.line(String(format: "reading, cold: masks ready in %.0f ms (pieces side by side: %@)", ms(readingTime), reading.timings))
        let faces = masks.faces?.faces ?? []

        // The reference decode's cost: the reading's decode made again, at 1500 px, held in memory.
        progress("reference decode")
        let referenceDecode = median(of: 3) {
            if let d = try? EditRenderer.decode(source, settings: opened, scale: source.scale(forLongEdge: EditAnalysis.decodeLongEdge)) {
                _ = AutoAdjust.Scene.held(d)
            }
        }
        out.line(String(format: "1500 px decode, held in memory (as the reference decode would be): %.0f ms", referenceDecode))

        progress("auto")
        let s = try AutoAdjust.solve(source, settings: opened, faces: masks.faces).withRegions(masks).settings
        out.line("edit: Auto with its regions; masks in use \(s.masksInUse.map { "\($0)" }.sorted()), \(faces.count) faces"
                 + ", Face Enhance \(s.faceSkin > 0 ? "on" : "off")")

        // "No masks": the same edit with its regions and Face Enhance off, so nothing measures
        // masks (`EditRenderer.render` measures them for an edit that needs them and has none).
        var bare = s
        for r in MaskRegion.allCases { bare[r] = .init() }
        (bare.faceSkin, bare.faceEyes, bare.faceTeeth, bare.faceLips, bare.faceHair) = (0, 0, 0, 0, 0)
        precondition(!bare.needsMasks)

        // The preview, at the reference size (the phone's preview size).
        progress("preview")
        let engine = PhotoEngine(reading: reading, previewLongEdge: EditAnalysis.decodeLongEdge)
        func preview(_ v: EditSettings, quality: EditRenderer.Quality = .exact, decode: Bool = true, masks m: EditMasks?) {
            let r = engine.render(.init(settings: v, quality: quality, allowDecode: decode, masks: m, scopes: false))
            force(r?.image)
        }
        preview(s, masks: masks)  // decodes and holds the preview's masks
        out.section("preview, 1500 px, ms (median of 5 after a warm-up; scopes off)")
        // Each frame a new value, as a drag gives: the picture cache never hits.
        func frames(_ label: String, quality: EditRenderer.Quality, decode: Bool, masks m: EditMasks?,
                    _ change: (inout EditSettings, Double) -> Void) {
            var i = 0.0
            let t = median(of: 5) {
                i += 1
                var v = m == nil ? bare : s
                change(&v, i)
                preview(v, quality: quality, decode: decode, masks: m)
            }
            out.row(label, t)
        }
        let exposure: (inout EditSettings, Double) -> Void = { $0.exposure = s.exposure + 0.02 * $1 }
        let mireds = s.temperature.map(source.miredOffset(of:)) ?? 0
        let warmth: (inout EditSettings, Double) -> Void = { $0.temperature = source.kelvin(miredOffset: mireds + 3 * $1) }
        let contrast: (inout EditSettings, Double) -> Void = { $0.contrast = s.contrast + 0.01 * $1 }
        frames("Contrast drag frame (held decode, masks held)", quality: .interactive, decode: false, masks: masks, contrast)
        frames("Contrast drag frame, no masks", quality: .interactive, decode: false, masks: nil, contrast)
        frames("Exposure drag frame (masks fitted each frame)", quality: .interactive, decode: false, masks: masks, exposure)
        frames("Exposure drag frame, no masks", quality: .interactive, decode: false, masks: nil, exposure)
        frames("White balance drag frame (masks fitted)", quality: .interactive, decode: false, masks: masks, warmth)
        frames("White balance drag frame, no masks", quality: .interactive, decode: false, masks: nil, warmth)
        frames("Exposure drag ends (decode, masks fitted, exact)", quality: .exact, decode: true, masks: masks, exposure)
        frames("Exposure drag ends, no masks", quality: .exact, decode: true, masks: nil, exposure)

        // The zoomed area over the faces (the phone's area: 1250 × 1443 full-resolution pixels).
        progress("zoomed")
        let full = s.finishedSize(of: source.size)
        let region = zoomedRegion(faces: faces, picture: reading, full: full)
        let analysis = engine.analysis(for: s)
        out.section(String(format: "zoomed area over %@, %.0f × %.0f px, ms", faces.isEmpty ? "the middle" : "the faces",
                           region.width * full.width, region.height * full.height))
        func zoomed(_ v: EditSettings, _ r: CGRect, masks m: EditMasks?) {
            force(engine.renderDetail(settings: v, region: r, analysis: analysis, masks: m, scopes: false)?.image)
        }
        for (label, m) in [("", masks), (", no masks", nil)] as [(String, EditMasks?)] {
            // First: a fresh decode of the area and its masks fitted; then an edit on the same
            // decode; then panning a third of the area (a new decode).
            let base = m == nil ? bare : s
            let first = median(of: 3) {
                engine.releaseMemory()
                zoomed(base, region, masks: m)
            }
            out.row("first render\(label)", first)
            var i = 0.0
            out.row("later render, Contrast changed\(label)", median(of: 5) {
                i += 1
                var v = base
                contrast(&v, i)
                zoomed(v, region, masks: m)
            })
            var step = 0.0
            out.row("pan by a third (new decode)\(label)", median(of: 3) {
                step += 1
                let dx = region.width / 3 * (step.truncatingRemainder(dividingBy: 2) == 0 ? 1 : -1)
                zoomed(base, region.offsetBy(dx: dx, dy: 0).clamped, masks: m)
            })
        }
        engine.releaseMemory()

        // The whole full-resolution frame with detail in the smallest mask in use.
        progress("full frame")
        try autoreleasepool { try fullFrame(source, s, bare: bare, masks: masks, reading: reading, out: &out) }
        progress("done")
        return out.text
    }

    // MARK: Full frame

    private static func fullFrame(_ source: EditRenderer.Source, _ s: EditSettings, bare: EditSettings, masks: EditMasks,
                                  reading: PhotoReading, out: inout Report) throws {
        // The smallest of the masks that take detail, by its mean over the 1500 px decode's guide
        // (at full size each mask would be fitted once more just to be measured).
        let small = try reading.decoded
        let smallAnalysis = EditAnalysis.analyze(decoded: small, settings: s)
        let guide = EditRenderer.finishWithGuide(small, settings: s, analysis: smallAnalysis, masks: masks, keepGuide: true).guide
        let layers = EditRenderer.MaskLayers(masks: masks, guide: guide)
        let candidates = MaskRegion.allCases.filter { $0.sliders.contains(.texture) && masks.has($0) }
        let sized = candidates.compactMap { r in layers.mask(r).map { (r, mean($0)) } }.filter { $0.1 > 0.001 }
        let analysis = try EditAnalysis.analyze(source, settings: s)
        let decoded = try EditRenderer.decode(source, settings: s, scale: 1)
        let held = AutoAdjust.Scene.held(decoded)
        guard let (region, coverage) = sized.min(by: { $0.1 < $1.1 }) else {
            out.section("whole frame: no mask that takes detail")
            return
        }
        var withDetail = s
        withDetail[region].texture = 0.3
        withDetail[region].clarity = 0.3
        let e = held.extent
        out.section(String(format: "whole frame %.0f × %.0f, detail (Texture, Clarity 0.3) in %@ (%.1f %% of the frame), ms (mean of 2 after a warm-up)",
                           e.width, e.height, "\(region)", 100 * coverage))
        // Slow on the phone (each render fits every mask at full size): one warm-up for all, then
        // two timed runs each, every run logged as it ends.
        let clock = ContinuousClock()
        func run(_ v: EditSettings, _ m: EditMasks?) -> Double {
            ms(clock.measure { autoreleasepool {
                draw(EditRenderer.finish(held, settings: v, analysis: analysis, masks: m, noiseISO: source.noiseISO), e)
            } })
        }
        out.progress(String(format: "whole frame warm-up %.0f ms", run(withDetail, masks)))
        func finish(_ v: EditSettings, masks m: EditMasks? = masks) -> Double {
            let times = (0..<2).map { i -> Double in
                let t = run(v, m)
                out.progress(String(format: "whole frame run %d: %.0f ms", i + 1, t))
                return t
            }
            return times.reduce(0, +) / 2
        }
        let with = finish(withDetail), without = finish(s)
        out.row("finish with the mask's detail", with)
        out.row("finish without it", without, String(format: "   → the detail costs %.0f ms", with - without))
        out.row("finish with no masks or Face Enhance", finish(bare, masks: nil))
    }

    // MARK: Helpers

    /// A box the phone's zoomed size (1250 × 1443 of the full-resolution picture) around the
    /// faces' middle (the middle of the picture without faces), normalized, top-left origin.
    private static func zoomedRegion(faces: [FaceParts.Face], picture reading: PhotoReading, full: CGSize) -> CGRect {
        let size = CGSize(width: min(1, 1250 / full.width), height: min(1, 1443 / full.height))
        var centre = CGPoint(x: 0.5, y: 0.5)
        if !faces.isEmpty, let cg = try? reading.picture {
            let union = faces.map(\.bounds).reduce(faces[0].bounds) { $0.union($1) }
            centre = CGPoint(x: union.midX / Double(cg.width), y: union.midY / Double(cg.height))
        }
        return CGRect(x: centre.x - size.width / 2, y: centre.y - size.height / 2, width: size.width, height: size.height).clamped
    }

    /// Milliseconds `run` takes: the median of `n` after one warm-up run.
    private static func median(of n: Int, _ run: () -> Void) -> Double {
        let clock = ContinuousClock()
        // Each run's pictures let go as it ends: the whole probe runs in one block on a queue
        // whose pool would otherwise hold every one until the end.
        autoreleasepool { run() }
        let times = (0..<n).map { _ in ms(clock.measure { autoreleasepool { run() } }) }.sorted()
        return times[times.count / 2]
    }

    private static func ms(_ d: Duration) -> Double {
        Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }

    /// Makes sure a `CGImage` from Core Image has been drawn (`createCGImage` may return before
    /// drawing it).
    private static func force(_ image: CGImage?) {
        _ = image?.dataProvider?.data.map(CFDataGetLength)
    }

    /// `rect` of `image` drawn into memory, 8-bit sRGB.
    private static func draw(_ image: CIImage, _ rect: CGRect) {
        var px = [UInt8](repeating: 0, count: Int(rect.width) * Int(rect.height) * 4)
        EditRenderer.context.render(image, toBitmap: &px, rowBytes: Int(rect.width) * 4, bounds: rect, format: .RGBA8,
                                    colorSpace: SRGB.space)
    }

    /// A one-channel map's mean, 0…1.
    private static func mean(_ map: CIImage) -> Double {
        var px = [Float](repeating: 0, count: 4)
        let average = map.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: map.extent)])
        EditRenderer.context.render(average, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                                    format: .RGBAf, colorSpace: nil)
        return Double(px[0])
    }

    /// The hardware model ("iPhone17,3", "Mac16,1").
    static var machine: String {
        var size = 0
        let key = ProcessInfo.processInfo.isiOSAppOnMac ? "hw.model" : {
            #if os(iOS)
            return "hw.machine"
            #else
            return "hw.model"
            #endif
        }()
        sysctlbyname(key, nil, &size, nil, 0)
        var name = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname(key, &name, &size, nil, 0)
        return String(cString: name)
    }

    private struct Report {
        let emit: (String) -> Void
        var text = ""
        func progress(_ s: String) { emit(s) }
        mutating func line(_ s: String) {
            text += s + "\n"
            emit(s)
        }
        mutating func section(_ s: String) {
            text += "\n" + s + ":\n"
            emit(s)
        }
        mutating func row(_ label: String, _ ms: Double, _ extra: String = "") {
            let row = "  " + label.padding(toLength: 50, withPad: " ", startingAt: 0) + String(format: "%7.0f", ms) + extra
            text += row + "\n"
            emit(row)
        }
    }
}

private extension CGRect {
    /// Moved (not shrunk) to lie inside the unit square.
    var clamped: CGRect {
        CGRect(x: min(max(0, minX), 1 - width), y: min(max(0, minY), 1 - height), width: width, height: height)
    }
}
