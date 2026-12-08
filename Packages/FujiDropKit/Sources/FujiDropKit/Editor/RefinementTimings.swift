import CoreImage
import Foundation

/// The masks plan's M4b measurement 1 (`docs/MASKS-PLAN.md`): what the edge refinements cost when
/// a photo's matted masks are made, once per photo and region, at the reference size (1500 px).
/// Gated guided matting for the linearly blended regions, Edge blend for Sky and Windows, with the
/// settings from `docs/MASK-REFINEMENT-RESEARCH.md`. Each mask is made and read back at 8 bits, as
/// it would be saved. Measured the same way on the Mac (`RefinementTimingsTests`) and the phone
/// (the editor's ⋯ menu, Time Refinements).
public enum RefinementTimings {
    /// Regions matted by gated guided matting (their edits blend linearly).
    static let matted: [MaskRegion] = [.person, .subject, .greenery, .buildings, .water, .ground, .mountains, .walls,
                                       .flowers, .vehicles, .animals]
    /// Regions refined by Edge blend (their edits blend in stops).
    static let blended: [MaskRegion] = [.sky, .windows]

    /// The research's final gated matting (`gmg:0.03:32:1e-3`).
    static var matting: GuidedMatte.Settings {
        var g = GuidedMatte.Settings(band: 0.03, radius: 32, eps: 1e-3, linear: true)
        g.gate = .either
        return g
    }

    public static func measure(_ source: EditRenderer.Source, progress: @escaping (String) -> Void = { _ in }) throws -> String {
        var text = ""
        func line(_ s: String) { text += s + "\n"; progress(s) }
        line("REFINEMENT TIMINGS \(source.url.lastPathComponent), \(RenderTimings.machine)")
        ModelGate.resetStats()

        let opened = EditSettings.unedited(source)
        let reading = PhotoReading(source, baseExposure: opened.baseExposure)
        let clock = ContinuousClock()
        var masks: EditMasks!
        let readingTime = try clock.measure { masks = try reading.masks }
        line(String(format: "reading, cold: masks ready in %.0f ms", readingTime / .milliseconds(1)))
        let decoded = try PhotoReading(reference: source).decoded.insertingIntermediate()
        let guide = EditRenderer.maskGuide(decoded)
        let size = decoded.extent.size
        line(String(format: "reference decode %.0f × %.0f", size.width, size.height))

        // Each found region's mask as the renderer lays it, made once (not timed): Sky and Windows
        // as baked, not matted (that's what's timed).
        var unmatted = masks!
        (unmatted.matted, unmatted.mattedSubject, unmatted.mattedPerson) = ([:], nil, nil)
        let found = EditRenderer.maskImages(blended + matted, masks: unmatted, guide: guide)
            .map { ($0.0, EditRenderer.eightBit($0.1)!.insertingIntermediate()) }
        for (_, m) in found { readBack(m) }
        line("found: " + found.map { String(format: "%@ %.0f%%", $0.0.rawValue, RenderTimings.mean($0.1) * 100) }.joined(separator: ", "))

        func refined(_ region: MaskRegion, _ mask: CIImage) -> CIImage {
            if blended.contains(region) {
                let s = EdgeBlend.settings(region, classes: masks.classes)
                    ?? .init(reach: 0.006, grow: false, depth: region == .sky ? 3 : 0.5, contrast: 0.03...0.08, measure: .colour,
                             brighterInside: true)
                return EdgeBlend.refine(mask, guide: guide, s)
            }
            return GuidedMatte.refine(mask, guide: guide, matting)
        }
        func label(_ region: MaskRegion) -> String {
            (region.rawValue + (blended.contains(region) ? ", edge blend" : ", matting")).padding(toLength: 24, withPad: " ", startingAt: 0)
        }
        func time(_ region: MaskRegion, _ mask: CIImage) -> Double {
            clock.measure { autoreleasepool { readBack(EditRenderer.eightBit(refined(region, mask))!) } } / .milliseconds(1)
        }

        // Every found region once, in a row, cold: what the first Auto on a photo would pay
        // (kernels compiled on the first of each method).
        line("\nfirst use, each region once in a row (cold), ms:")
        var total = 0.0
        for (region, mask) in found {
            let ms = time(region, mask)
            total += ms
            line("  " + label(region) + String(format: "%7.0f", ms))
        }
        line(String(format: "  total %.0f ms for %d regions", total, found.count))

        // Warm: the median of 5 per region.
        line("\nwarm, median of 5, ms:")
        for (region, mask) in found {
            let times = (0..<5).map { _ in time(region, mask) }.sorted()
            line("  " + label(region) + String(format: "%7.0f  (%.0f–%.0f)", times[2], times[0], times[4]))
        }

        // M4b1, as the app bakes: the half-size decode, then the scene fitted at 1500 px and the
        // bright areas matted at half size by Edge blend, each read back at 8 bits.
        line("\nbake (M4b2), ms: decode at half size, fit the scene, matte the bright areas and the Subject; then median of 3")
        var plain = masks!
        (plain.baked, plain.matted, plain.mattedSubject, plain.mattedPerson) = ([:], [:], nil, nil)
        var bakes: [(decode: Double, bake: Double)] = []
        for _ in 0..<4 {
            autoreleasepool {
                var half: CIImage?
                let d = (try? clock.measure { half = try ReferenceDecode.mattingDecode(source) }) ?? .zero
                var baked = plain
                let b = clock.measure { baked = plain.baking(reference: decoded, half: { half }) }
                bakes.append((d / .milliseconds(1), b / .milliseconds(1)))
                if bakes.count == 1, let half {
                    line(String(format: "  half-size decode %.0f × %.0f; matted: %@", half.extent.width, half.extent.height,
                                (baked.matted.keys.map(\.rawValue).sorted() + (baked.mattedSubject == nil ? [] : ["subject"]))
                                    .joined(separator: ", ")))
                }
            }
        }
        line(String(format: "  first: decode %.0f, bake %.0f", bakes[0].decode, bakes[0].bake))
        let warm = bakes.dropFirst()
        line(String(format: "  warm: decode %.0f, bake %.0f", warm.map(\.decode).sorted()[1], warm.map(\.bake).sorted()[1]))
        subjectMatting(source, masks: masks, line: line)
        models(line)
        return text
    }

    /// M4b2: the Subject matted by learned matting over the half-size decode, as the bake does it
    /// (the model loaded for each matte and let go after): the first and the median of 3 more, and
    /// the memory it takes.
    private static func subjectMatting(_ source: EditRenderer.Source, masks: EditMasks, line: (String) -> Void) {
        guard let subject = masks.subject?.subject, let half = try? ReferenceDecode.mattingDecode(source) else {
            return line("\nsubject matting (M4b2): no subject")
        }
        let clock = ContinuousClock()
        let guide = EditRenderer.maskGuide(half).insertingIntermediate()
        let laid = EditRenderer.$quality.withValue(.exact) { EditRenderer.upsample(subject, guide: guide).cropped(to: guide.extent) }
        line(String(format: "\nsubject matting (M4b2) at %.0f × %.0f, GPU, model loaded each time, ms:", guide.extent.width, guide.extent.height))
        let meter = MemoryMeter.start()
        var times: [Double] = []
        do {
            for _ in 0..<4 {
                times.append(try clock.measure { _ = try autoreleasepool { try SubjectMatting().matte(laid, over: guide) } } / .milliseconds(1))
            }
        } catch {
            _ = meter.stop()
            return line("  \(error.localizedDescription)")
        }
        let memory = meter.stop()
        let warm = times.dropFirst().sorted()
        line(String(format: "  first %.0f, then %.0f (%.0f–%.0f); %@", times[0], warm[1], warm[0], warm[2], memory.description))
    }

    /// M4bM: each model's calls during the timings (`ModelGate`), loads included: how often, how
    /// long, and the most one call added to the app's memory.
    private static func models(_ line: (String) -> Void) {
        line("\nmodel calls (M4bM), during these timings:")
        let stats = ModelGate.stats
        if stats.isEmpty { return line("  none") }
        for (model, s) in stats.sorted(by: { $0.key < $1.key }) {
            line("  " + model.padding(toLength: 30, withPad: " ", startingAt: 0) + s.description)
        }
    }

    private static func readBack(_ image: CIImage) {
        let e = image.extent.integral
        var px = [UInt8](repeating: 0, count: Int(e.width) * Int(e.height) * 4)
        EditRenderer.context.render(image, toBitmap: &px, rowBytes: Int(e.width) * 4, bounds: e, format: .RGBA8, colorSpace: nil)
    }
}
