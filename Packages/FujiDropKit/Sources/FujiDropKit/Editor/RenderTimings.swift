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

        // The reading, cold: the reference decode and every model.
        out.emit("reading")
        let opened = EditSettings.unedited(source)
        let reading = PhotoReading(source, baseExposure: opened.baseExposure)
        let clock = ContinuousClock()
        var masks: EditMasks!
        let readingTime = try clock.measure { masks = try reading.masks }
        out.line(String(format: "reading, cold: masks ready in %.0f ms (pieces side by side: %@)", readingTime / .milliseconds(1),
                        reading.timings))
        let faces = masks.faces?.faces ?? []

        // The reference decode alone, as a fresh reading makes it (1500 px, held in memory).
        out.emit("reference decode")
        let referenceDecode = median(of: 3) { _ in _ = try? PhotoReading(reference: source).decoded }
        out.line(String(format: "reference decode, 1500 px, held in memory: %.0f ms", referenceDecode))

        out.emit("auto")
        // Auto takes the faces as measured, not widened to heads and necks as the masks' are.
        let s = try AutoAdjust.solve(source, settings: opened, faces: reading.faces).withRegions(masks).settings
        out.line("edit: Auto with its regions; masks in use \(s.masksInUse.map { "\($0)" }.sorted()), \(faces.count) faces"
                 + ", Face Enhance \(s.faceSkin > 0 ? "on" : "off")")

        // "No masks": the same edit with its regions and Face Enhance off, so nothing measures
        // masks (`EditRenderer.render` measures them for an edit that needs them and has none).
        var bare = s
        for r in MaskRegion.allCases { bare[r] = .init() }
        (bare.faceSkin, bare.faceEyes, bare.faceTeeth, bare.faceLips, bare.faceHair) = (0, 0, 0, 0, 0)
        precondition(!bare.needsMasks)

        // The preview, at the reference size (the phone's preview size).
        out.emit("preview")
        let engine = PhotoEngine(reading: reading, previewLongEdge: EditAnalysis.decodeLongEdge)
        func preview(_ v: EditSettings, quality: EditRenderer.Quality = .exact, decode: Bool = true, masks m: EditMasks?) {
            let r = engine.render(.init(settings: v, quality: quality, allowDecode: decode, masks: m, scopes: false))
            force(r?.image)
        }
        preview(s, masks: masks)  // decodes and holds the preview's masks
        out.section("preview, 1500 px, ms (median of 5 after a warm-up; scopes off)")
        // Each frame a new value (the run's number), as a drag gives: the picture cache never hits.
        typealias Change = (inout EditSettings, Double) -> Void
        let exposure: Change = { $0.exposure = s.exposure + 0.02 * $1 }
        let mireds = s.temperature.map(source.miredOffset(of:)) ?? 0
        let warmth: Change = { $0.temperature = source.kelvin(miredOffset: mireds + 3 * $1) }
        let contrast: Change = { $0.contrast = s.contrast + 0.01 * $1 }
        let drags: [(String, EditRenderer.Quality, Bool, Change)] = [
            ("Contrast drag frame (held decode, masks held)", .interactive, false, contrast),
            ("Exposure drag frame (masks in use)", .interactive, false, exposure),
            ("White balance drag frame (masks in use)", .interactive, false, warmth),
            ("Exposure drag ends (new decode, exact)", .exact, true, exposure),
        ]
        for (label, quality, decode, change) in drags {
            for m in [masks, nil] as [EditMasks?] {
                out.row(m == nil ? "… no masks" : label, median(of: 5) { i in
                    var v = m == nil ? bare : s
                    change(&v, Double(i))
                    preview(v, quality: quality, decode: decode, masks: m)
                })
            }
        }

        // The zoomed area over the faces (the phone's area: 1250 × 1443 full-resolution pixels).
        out.emit("zoomed")
        let full = s.finishedSize(of: source.size)
        let region = zoomedRegion(faces: faces, picture: reading, full: full)
        let analysis = engine.analysis(for: s)
        out.section(String(format: "zoomed area over %@, %.0f × %.0f px, ms", faces.isEmpty ? "the middle" : "the faces",
                           region.width * full.width, region.height * full.height))
        func zoomed(_ v: EditSettings, _ r: CGRect, masks m: EditMasks?) {
            force(engine.renderDetail(settings: v, region: r, analysis: analysis, masks: m, scopes: false)?.image)
        }
        for (label, m) in [("", masks), (", no masks", nil)] as [(String, EditMasks?)] {
            // First: a fresh decode of the area and its masks laid over it; then an edit on the same
            // decode; then panning a third of the area (a new decode).
            let base = m == nil ? bare : s
            let first = median(of: 3) { _ in
                engine.releaseMemory()
                zoomed(base, region, masks: m)
            }
            out.row("first render\(label)", first)
            out.row("later render, Contrast changed\(label)", median(of: 5) { i in
                var v = base
                contrast(&v, Double(i))
                zoomed(v, region, masks: m)
            })
            out.row("pan by a third (new decode)\(label)", median(of: 3) { i in
                zoomed(base, region.offsetBy(dx: region.width / 3 * (i % 2 == 0 ? 1 : -1), dy: 0).clamped, masks: m)
            })
        }
        engine.releaseMemory()

        // The whole full-resolution frame with detail in the smallest mask in use.
        out.emit("full frame")
        try autoreleasepool { try fullFrame(source, s, bare: bare, masks: masks, reading: reading, out: &out) }
        out.emit("export")
        try autoreleasepool { try export(source, s, bare: bare, masks: masks, out: &out) }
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
        let layers = EditRenderer.MaskResolver(masks: masks, guide: guide)
        let candidates = MaskRegion.allCases.filter { $0.sliders.contains(.texture) && masks.has($0) }
        let sized = candidates.compactMap { r in layers.mask(r).map { (r, mean($0)) } }.filter { $0.1 > 0.001 }
        guard let (region, coverage) = sized.min(by: { $0.1 < $1.1 }) else {
            out.section("whole frame: no mask that takes detail")
            return
        }
        let analysis = try EditAnalysis.analyze(source, settings: s)
        let held = AutoAdjust.Scene.held(try EditRenderer.decode(source, settings: s, scale: 1))
        var withDetail = s
        withDetail[region].texture = 0.3
        withDetail[region].clarity = 0.3
        let e = held.extent
        out.section(String(format: "whole frame %.0f × %.0f, detail (Texture, Clarity 0.3) in %@ (%.1f %% of the frame), ms (mean of 2 after a warm-up)",
                           e.width, e.height, "\(region)", 100 * coverage))
        // Slow on the phone (each render lays every mask at full size): one warm-up for all, then
        // two timed runs each, every run logged as it ends. One buffer for every draw.
        let clock = ContinuousClock()
        var buffer = [UInt8](repeating: 0, count: Int(e.width) * Int(e.height) * 4)
        func run(_ v: EditSettings, _ m: EditMasks?) -> Double {
            clock.measure { autoreleasepool {
                draw(EditRenderer.finish(held, settings: v, analysis: analysis, masks: m, noiseISO: source.noiseISO), e, into: &buffer)
            } } / .milliseconds(1)
        }
        out.emit(String(format: "whole frame warm-up %.0f ms", run(withDetail, masks)))
        func finish(_ v: EditSettings, masks m: EditMasks? = masks) -> Double {
            let times = (1...2).map { i -> Double in
                let t = run(v, m)
                out.emit(String(format: "whole frame run %d: %.0f ms", i, t))
                return t
            }
            return times.reduce(0, +) / 2
        }
        let with = finish(withDetail), without = finish(s)
        out.row("finish with the mask's detail", with)
        out.row("finish without it", without, String(format: "   → the detail costs %.0f ms", with - without))
        out.row("finish with no masks or Face Enhance", finish(bare, masks: nil))
    }

    // MARK: Export

    /// A full-size HEIC as export writes it (`EditRenderer.render` from the RAW), in three parts:
    /// the decode held in memory (with masks, as export does), the maps laid over it (each made
    /// in a render of its own as the picture's graph is built; with Face Enhance, the picture
    /// held before it, as export does), then the picture rendered and written; each run's memory. For the whole edit, its layers alone, its Face Enhance alone (with and without
    /// Hair), and with neither.
    private static func export(_ source: EditRenderer.Source, _ s: EditSettings, bare: EditSettings, masks: EditMasks,
                               out: inout Report) throws {
        let analysis = try EditAnalysis.analyze(source, settings: s)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("render-timings.heic")
        defer { try? FileManager.default.removeItem(at: file) }
        let clock = ContinuousClock()
        typealias Parts = (decode: Double, maps: Double, picture: Double, memory: MemoryMeter.Reading)
        func run(_ v: EditSettings, holdingPicture: Bool = true) throws -> Parts {
            let meter = MemoryMeter.start()
            return try EditRenderer.$holdsPictureForFaces.withValue(holdingPicture && v.needsMasks) { try autoreleasepool {
                var decoded: CIImage!, image: CIImage!
                let d = try clock.measure {
                    decoded = try EditRenderer.decode(source, settings: v, scale: 1)
                    if v.needsMasks { decoded = AutoAdjust.Scene.held(decoded) }
                }
                let m = try clock.measure {
                    image = try EditRenderer.render(source, decoded: decoded, settings: v, analysis: analysis, masks: masks)
                }
                let p = try clock.measure {
                    try EditRenderer.writeExport(image, metadataFrom: source.url, to: file, format: .heic, quality: 0.9)
                }
                return (d / .milliseconds(1), m / .milliseconds(1), p / .milliseconds(1), meter.stop())
            } }
        }
        func line(_ p: Parts) -> String {
            String(format: "%.0f ms (decode %.0f, maps %.0f, picture and HEIC %.0f); ", p.decode + p.maps + p.picture, p.decode, p.maps, p.picture)
                + "\(p.memory)"
        }
        var layersOnly = s
        (layersOnly.faceSkin, layersOnly.faceEyes, layersOnly.faceTeeth, layersOnly.faceLips, layersOnly.faceHair) = (0, 0, 0, 0, 0)
        var facesOnly = s
        for i in facesOnly.layers.indices { facesOnly.layers[i].adjustments = .init() }
        var facesNoHair = facesOnly
        facesNoHair.faceHair = 0

        out.section("export, full-size HEIC from the RAW, ms (mean of 2 after a warm-up): total, then decode held + maps + picture and HEIC")
        out.emit("export warm-up " + line(try run(s)))
        func mean(_ label: String, _ v: EditSettings, holdingPicture: Bool = true) throws {
            let runs = try (1...2).map { i -> Parts in
                let p = try run(v, holdingPicture: holdingPicture)
                out.emit("export \(label) run \(i): " + line(p))
                return p
            }
            let d = (runs[0].decode + runs[1].decode) / 2, m = (runs[0].maps + runs[1].maps) / 2
            let p = (runs[0].picture + runs[1].picture) / 2
            let peak = runs.map { $0.memory.peakFootprint - $0.memory.startFootprint }.max() ?? 0
            let least = runs.compactMap(\.memory.leastAvailable).min()
            out.row(label, d + m + p, String(format: " = %.0f + %.0f + %.0f", d, m, p)
                    + "; peak +\(MemoryMeter.mb(peak))" + (least.map { ", least left \(MemoryMeter.mb($0))" } ?? ""))
        }
        try mean("whole edit", s)
        try mean("whole edit, picture not held (before)", s, holdingPicture: false)
        try mean("layers only (no Face Enhance)", layersOnly)
        try mean("Face Enhance only (no layers)", facesOnly)
        try mean("Face Enhance without Hair", facesNoHair)
        try mean("no masks or Face Enhance", bare)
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

    /// Milliseconds `run` takes: the median of `n` after one warm-up run. `run` is given its
    /// number (0 for the warm-up).
    private static func median(of n: Int, _ run: (Int) -> Void) -> Double {
        let clock = ContinuousClock()
        // Each run's pictures let go as it ends: the whole probe runs in one block on a queue
        // whose pool would otherwise hold every one until the end.
        autoreleasepool { run(0) }
        let times = (1...n).map { i in clock.measure { autoreleasepool { run(i) } } / .milliseconds(1) }.sorted()
        return times[times.count / 2]
    }

    /// Makes sure a `CGImage` from Core Image has been drawn (`createCGImage` may return before
    /// drawing it).
    private static func force(_ image: CGImage?) {
        _ = image?.dataProvider?.data.map(CFDataGetLength)
    }

    /// `rect` of `image` drawn into `buffer` (`rect`'s size, 8-bit RGBA), sRGB.
    private static func draw(_ image: CIImage, _ rect: CGRect, into buffer: inout [UInt8]) {
        EditRenderer.context.render(image, toBitmap: &buffer, rowBytes: Int(rect.width) * 4, bounds: rect, format: .RGBA8,
                                    colorSpace: SRGB.space)
    }

    /// The picture's mean, 0…1, of red, green and blue (a one-channel map's value).
    static func mean(_ image: CIImage) -> Double {
        var px = [Float](repeating: 0, count: 4)
        let average = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: image.extent)])
        EditRenderer.context.render(average, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                                    format: .RGBAf, colorSpace: nil)
        return Double(px[0] + px[1] + px[2]) / 3
    }

    /// The hardware model ("iPhone17,3", "Mac16,1").
    static var machine: String {
        #if os(iOS)
        let key = "hw.machine"
        #else
        let key = "hw.model"
        #endif
        var size = 0
        sysctlbyname(key, nil, &size, nil, 0)
        var name = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname(key, &name, &size, nil, 0)
        return String(cString: name)
    }

    private struct Report {
        /// Hears every line as it's added, and the progress notes.
        let emit: (String) -> Void
        var text = ""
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
