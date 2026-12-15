import CoreImage
@testable import LightsmithKit
import XCTest

/// Probe: what the Mac's sharp zoomed render (100 %, a Retina window's area) costs, stage by
/// stage and as the editor sees it, on a RAF on LibRaw with the owner's newest edit, against the
/// owner's targets (memory: zoom-render-targets). LIGHTSMITH_ONLY=name picks the photo (else the
/// first sample RAF with an edit). Skipped without LIGHTSMITH_ZOOM_PROBE=1.
final class ZoomStagesProbeTests: XCTestCase {
    func testZoomStages() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["LIGHTSMITH_ZOOM_PROBE"] == "1" else { throw XCTSkip("Set LIGHTSMITH_ZOOM_PROBE=1.") }
        let only = env["LIGHTSMITH_ONLY"]
        let edits = try AutoReference.newestEdits().sorted { $0.key < $1.key }
        guard let (name, pick) = edits.first(where: { only == nil ? $0.value.raf.pathExtension.uppercased() == "RAF" : $0.key == only })
        else { throw XCTSkip("No sample edit.") }
        if LibRawBacking.needsPreparing(pick.raf) { _ = try LibRawBacking.prepare(pick.raf) }
        let source = try EditRenderer.Source(url: pick.raf)
        XCTAssertTrue(LibRawBacking.uses(source.url) && LibRawBacking.backing(for: source.url) != nil, "not on LibRaw")
        let s = pick.edit
        let masks = try EditMasks.measure(source)
        var analyses = [try EditAnalysis.analyze(source, settings: s)]
        func analysis(_ settings: EditSettings) throws -> EditAnalysis? {
            guard EditAnalysis.isNeeded(for: settings) else { return nil }
            if let a = analyses.first(where: { $0.matches(settings) }) { return a }
            analyses.append(try EditAnalysis.analyze(source, settings: settings))
            return analyses.last
        }
        let clock = ContinuousClock()
        func ms(_ body: () throws -> Void) rethrows -> Double { try clock.measure { try body() } / .milliseconds(1) }
        /// `image`'s `rect` drawn, as the screen will (`createCGImage` alone may not draw yet).
        func draw(_ image: CIImage, _ rect: CGRect) { _ = RenderCostProbeTests.draw(image, rect) }

        // A 16" MacBook Pro's editor area at 100 %: ~3000 × 2000 px.
        let full = s.finishedSize(of: source.size)
        let w = min(1, 3000 / full.width), h = min(1, 2000 / full.height)
        let centre = CGRect(x: 0.5 - w / 2, y: 0.5 - h / 2, width: w, height: h)
        let panned = centre.offsetBy(dx: min(0.5 - w / 2, 0.25), dy: 0)
        var report = "ZOOM STAGES \(name) \(Int(source.size.width))×\(Int(source.size.height)), masks \(s.masksInUse)\n"
            + "area \(Int(w * full.width))×\(Int(h * full.height)) px\n"

        // A cold render's stages, as ZoomedRender does them.
        for run in 0..<3 {
            var light: EditRenderer.DecodedLight!
            var rect = CGRect.zero, extent = CGRect.zero
            var held: CIImage!
            let tLight = try ms {
                light = try EditRenderer.decodeLight(source, settings: s, scale: 1)
                extent = light.image.extent
                rect = ZoomedRender.needed(centre, settings: s, extent: extent)
                held = try ZoomedRender.inMemory(light.image, rect: rect, extent: extent, source: source)
            }
            let kept = EditRenderer.DecodedLight(image: held, scale: light.scale)
            var developed: CIImage!
            let tDevelop = try ms {
                developed = try ZoomedRender.inMemory(EditRenderer.developed(kept, source: source, settings: s),
                                                      rect: rect, extent: extent, source: source)
            }
            let maps = HeldMaps(rect: rect)
            func finish() throws {
                let f = try EditRenderer.$heldMaps.withValue(maps) {
                    try EditRenderer.render(source, decoded: developed, settings: s, analysis: analysis(s), masks: masks)
                }
                draw(f, centre.denormalized(in: f.extent).integral.intersection(f.extent))
            }
            let tFinish = try ms(finish), tHeld = try ms(finish)
            report += String(format: "stages %d: decode light %.0f | develop %.0f | masks + finish + draw %.0f | finish + draw %.0f\n",
                             run, tLight, tDevelop, tFinish, tHeld)
        }

        // ZoomedRender end to end, holding the area, then widened after the first zoom.
        let zoomed = ZoomedRender()
        func shown(_ settings: EditSettings, _ region: CGRect) throws -> Double {
            let a = try analysis(settings)
            return try ms {
                let (f, px) = try zoomed.render(source, settings: settings, scale: 1, region: region, analysis: a, masks: masks)
                draw(f, px)
            }
        }
        var rawSharper = s
        rawSharper.noise = (s.noise ?? source.tunedNoise).map { var n = $0; n.sharpness = min(1, n.sharpness + 0.1); return n }
        var finishSharper = s
        finishSharper.sharpening += 0.1
        var other = s
        other.saturation += 0.05
        for run in 0..<4 {
            let widens = run >= 2
            zoomed.release()
            let cold = try shown(s, centre)
            let widen = widens ? try ms { try zoomed.holdWhole(source, settings: s, scale: 1, analysis: analysis(s), masks: masks) } : 0
            let again = try shown(s, centre), slider = try shown(other, centre), fin = try shown(finishSharper, centre)
            let raw = try shown(rawSharper, centre), pan = try shown(s, panned), back = try shown(s, centre)
            report += String(format: "%@ %d: first zoom %.0f (widen %.0f) | same again %.0f | Saturation %.0f | Sharpening %.0f | RAW Sharpening %.0f | pan %.0f | back %.0f | held %@\n",
                             widens ? "widened" : "area", run, cold, widen, again, slider, fin, raw, pan, back,
                             MemoryMeter.mb(zoomed.heldBytes))
        }

        // The Mac editor's order: the preview render (its analysis), then the sharp area, then
        // the widen.
        let engine = PhotoEngine(source: source, baseExposure: s.baseExposure, previewLongEdge: 3072)
        func step(_ label: String, _ settings: EditSettings, _ region: CGRect) {
            var result: PhotoEngine.RenderResult?
            let preview = ms { result = engine.render(.init(settings: settings, masks: masks)) }
            let a = result?.analysis
            let fits = a?.matches(settings) ?? !EditAnalysis.isNeeded(for: settings)
            var detail: PhotoEngine.DetailResult?
            let area = ms { detail = engine.renderDetail(settings: settings, region: region, longEdge: 3000, analysis: a, masks: masks) }
            let widen = ms { detail?.widening.run(isCurrent: { true }) }
            report += String(format: "%@: preview %.0f + area %.0f = %.0f%@ (then widen %.0f)\n", label, preview, area, preview + area,
                             fits ? "" : " (analysis stale)", widen)
        }
        report += "\nEDITOR SEQUENCE (preview 3072 px, then the area; serial):\n"
        step("open+zoom", s, centre)
        step("same again", s, centre)
        step("Saturation", other, centre)
        step("Sharpening", finishSharper, centre)
        step("RAW Sharpening", rawSharper, centre)
        step("pan", rawSharper, panned)

        // Zooming in on an open photo, its full size prepared once its picture was shown.
        for run in 0..<2 {
            let opened = PhotoEngine(source: source, baseExposure: s.baseExposure, previewLongEdge: 3072)
            let result = opened.render(.init(settings: s, masks: masks))
            let prepare = ms { opened.prepareFullSize(settings: s, analysis: result?.analysis, masks: masks, isCurrent: { true }) }
            let area = ms { _ = opened.renderDetail(settings: s, region: centre, longEdge: 3000, analysis: result?.analysis, masks: masks) }
            let pan = ms { _ = opened.renderDetail(settings: s, region: panned, longEdge: 3000, analysis: result?.analysis, masks: masks) }
            report += String(format: "prepared %d (prepare %.0f): zoom %.0f, pan %.0f\n", run, prepare, area, pan)
        }

        // Holding Exposure still mid-drag, zoomed in: a drag frame (approximated, no decode),
        // then the zoomed render measuring its own analysis.
        for (run, stops) in [0.3, 0.6].enumerated() {
            var exposed = s
            exposed.exposure += stops
            let frame = ms { _ = engine.render(.init(settings: exposed, quality: .interactive, allowDecode: false, masks: masks)) }
            var a: EditAnalysis?
            let measure = ms { a = engine.analysis(for: exposed) }
            let area = ms { _ = engine.renderDetail(settings: exposed, region: centre, longEdge: 3000, analysis: a, masks: masks) }
            let next = ms { _ = engine.render(.init(settings: exposed, quality: .interactive, allowDecode: false, masks: masks)) }
            report += String(format: "Exposure hold %d: drag frame %.0f | analysis %.0f + area %.0f = %.0f | next drag frame %.0f\n",
                             run, frame, measure, area, measure + area, next)
        }

        // The scopes' share: a pan's preview render (the picture held: scopes only) and the sharp
        // area, with them and without.
        for run in 0..<3 {
            let region = run == 0 ? centre : centre.offsetBy(dx: 0.01 * Double(run), dy: 0)
            let previewScopes = ms { _ = engine.render(.init(settings: s, masks: masks, scopeRegion: region)) }
            let previewNone = ms { _ = engine.render(.init(settings: s, masks: masks, scopeRegion: region, scopes: false)) }
            let warm = ms { _ = engine.renderDetail(settings: s, region: region, longEdge: 3000, analysis: analyses[0], masks: masks, scopes: false) }
            let areaScopes = ms { _ = engine.renderDetail(settings: s, region: region, longEdge: 3000, analysis: analyses[0], masks: masks) }
            let areaNone = ms { _ = engine.renderDetail(settings: s, region: region, longEdge: 3000, analysis: analyses[0], masks: masks, scopes: false) }
            var measured: Scopes?
            let measure = ms { measured = Scopes.measure(CIImage(cgImage: engine.renderDetail(settings: s, region: region, longEdge: 3000, analysis: analyses[0], masks: masks, scopes: false)!.image)) }
            let traces = ms { _ = (measured?.vectorImage(), measured?.waveformImage()) }
            report += String(format: "scopes %d: preview render %.0f (without scopes %.0f) | sharp area: first %.0f, with scopes %.0f, without %.0f | render + measure %.0f, traces %.0f\n",
                             run, previewScopes, previewNone, warm, areaScopes, areaNone, measure, traces)
        }

        // Paging while zoomed in: the next photo's engine preloaded (`preload`: its preview
        // rendered), then opened at the same zoom.
        for run in 0..<2 {
            let next = PhotoEngine(source: source, baseExposure: s.baseExposure, previewLongEdge: 3072)
            let preload = ms { next.preload(settings: s) }
            var result: PhotoEngine.RenderResult?
            let preview = ms { result = next.render(.init(settings: s, masks: masks)) }
            let area = ms { _ = next.renderDetail(settings: s, region: centre, longEdge: 3000, analysis: result?.analysis, masks: masks) }
            report += String(format: "preloaded %d (preload %.0f): preview %.0f + area %.0f = %.0f\n", run, preload, preview, area, preview + area)
        }
        print(report)
    }
}
