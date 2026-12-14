import CoreImage
@testable import LightsmithKit
import XCTest

/// SPIKE probe for `LibRawBacking`: for each RAF in LIGHTSMITH_RAFS (colon-separated paths),
/// prepares its LibRaw DNG and compares the editor's decode of it with Core Image's decode of
/// the RAF at as-shot settings: frame size, pixel offset (should be 0,0), brightness and colour
/// (per-channel ratio of means), and the timings. Skipped without LIGHTSMITH_RAFS.
final class LibRawBackingProbeTests: XCTestCase {
    func testBackedDecodeMatchesApple() throws {
        guard let list = ProcessInfo.processInfo.environment["LIGHTSMITH_RAFS"] else {
            throw XCTSkip("Set LIGHTSMITH_RAFS to RAF paths.")
        }
        for path in list.split(separator: ":") {
            let raw = URL(fileURLWithPath: String(path))
            if let cached = LibRawBacking.cacheURL(for: raw) { try? FileManager.default.removeItem(at: cached) }
            let (_, report) = try LibRawBacking.prepare(raw)
            print(report)
            let source = try EditRenderer.Source(url: raw)
            var settings = EditSettings()
            settings.noise = nil
            let backed = try EditRenderer.decodeLinear(source, settings: settings)
            let apple = try LibRawBacking.onApple { try EditRenderer.decodeLinear(source, settings: settings) }
            print("  extents: Apple \(apple.extent.size), backed \(backed.extent.size), source \(source.size)")
            XCTAssertEqual(apple.extent.size, backed.extent.size)

            // Offset: luma of a central 256 px patch, searched ±4 px.
            let p = 256, r = 4
            let cx = Int(apple.extent.midX) - p / 2, cy = Int(apple.extent.midY) - p / 2
            let a = luma(apple, CGRect(x: cx, y: cy, width: p, height: p))
            let b = luma(backed, CGRect(x: cx - r, y: cy - r, width: p + 2 * r, height: p + 2 * r))
            var best = (err: Float.infinity, dx: 0, dy: 0)
            for dy in -r...r {
                for dx in -r...r {
                    var err: Float = 0
                    for y in 0..<p { for x in 0..<p {
                        let d = a[y * p + x] - b[(y + dy + r) * (p + 2 * r) + x + dx + r]; err += d * d
                    } }
                    if err < best.err { best = (err, dx, dy) }
                }
            }
            print("  offset (bitmap x, y; 0,0 = aligned): \(best.dx), \(best.dy)")
            XCTAssertEqual(best.dx, 0); XCTAssertEqual(best.dy, 0)

            let ma = mean(apple), mb = mean(backed)
            print(String(format: "  as shot, backed/Apple: R %.3f G %.3f B %.3f (%+.2f stops in G); R/G %.3f, B/G %.3f",
                         mb[0] / ma[0], mb[1] / ma[1], mb[2] / ma[2], log2(mb[1] / ma[1]),
                         (mb[0] / mb[1]) / (ma[0] / ma[1]), (mb[2] / mb[1]) / (ma[2] / ma[1])))
            // White balance moved: does the backed decode follow Apple's?
            for (label, mireds, tint) in [("warmer 60 mired", 60.0, 0.0), ("cooler 60 mired", -60.0, 0.0), ("tint +20", 0.0, 20.0)] {
                var moved = settings
                moved.temperature = source.kelvin(miredOffset: mireds)
                moved.tint = source.asShotTint + tint
                let mbm = mean(try EditRenderer.decodeLinear(source, settings: moved, scale: 0.25))
                let mam = mean(try LibRawBacking.onApple { try EditRenderer.decodeLinear(source, settings: moved, scale: 0.25) })
                print(String(format: "  %@, backed/Apple: R/G %.3f, B/G %.3f", label,
                             (mbm[0] / mbm[1]) / (mam[0] / mam[1]), (mbm[2] / mbm[1]) / (mam[2] / mam[1])))
            }
        }
    }

    private let ctx = CIContext(options: [.cacheIntermediates: false, .workingFormat: CIFormat.RGBAh])
    private let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!

    private func luma(_ image: CIImage, _ rect: CGRect) -> [Float] {
        var buf = [Float](repeating: 0, count: Int(rect.width * rect.height) * 4)
        ctx.render(image, toBitmap: &buf, rowBytes: Int(rect.width) * 16, bounds: rect, format: .RGBAf, colorSpace: linear)
        return stride(from: 0, to: buf.count, by: 4).map {
            log(1 + 50 * max(0, 0.2126 * buf[$0] + 0.7152 * buf[$0 + 1] + 0.0722 * buf[$0 + 2]))
        }
    }

    private func mean(_ image: CIImage) -> [Float] {
        var px = [Float](repeating: 0, count: 4)
        let avg = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: image.extent)])
        ctx.render(avg, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: linear)
        return px
    }
}

/// SPIKE memory probe: one phase per process (LIGHTSMITH_MEM_PHASE = prepare | apple | backed),
/// on LIGHTSMITH_RAF, printing the process's peak physical footprint after each step. `prepare`
/// makes the backing; `apple` and `backed` decode and render at preview size (1500 px) and then
/// full size, as a save does, from the RAF or its backing. Run `prepare` first for `backed`.
final class LibRawBackingMemoryProbeTests: XCTestCase {
    func testMemory() throws {
        let env = ProcessInfo.processInfo.environment
        guard let phase = env["LIGHTSMITH_MEM_PHASE"], let path = env["LIGHTSMITH_RAF"] else {
            throw XCTSkip("Set LIGHTSMITH_MEM_PHASE and LIGHTSMITH_RAF.")
        }
        let raw = URL(fileURLWithPath: path)
        report("\(phase): start")
        switch phase {
        case "steps":
            let apple = CIRAWFilter(imageURL: raw)
            _ = apple?.outputImage?.extent
            report("steps: after Core Image's size and baseline (CIRAWFilter, extent only)")
            var frame = try XTransDecoder.decode(raw)
            report("steps: after LibRaw decode")
            let native = ColorCleanup.clean(frame)
            frame.pixels = []
            report("steps: after colour cleanup (decode's pixels released)")
            let image = LinearImage(width: frame.width, height: frame.height, samples: .integer(native),
                                    crop: (0, 0, frame.width, frame.height), wb: frame.wb, camXYZ: frame.camXYZ,
                                    make: frame.make, model: frame.model, properties: frame.properties)
            let out = FileManager.default.temporaryDirectory.appendingPathComponent("mem-probe.dng")
            try DNGWriter.write(image, to: out, baselineExposure: 0, preview: nil, compression: .none)
            report("steps: after DNG write")
            try? FileManager.default.removeItem(at: out)
            _ = image
            report("steps: still holding the cleaned frame")
        case "release":
            for round in 1...3 { do {
                var frame = try XTransDecoder.decode(raw)
                frame.pixels = []
                report("release: round \(round) after LibRaw decode (pixels dropped)")
                let again = try XTransDecoder.decode(raw)
                let native = ColorCleanup.clean(again)
                _ = native.count
                report("release: round \(round) after decode + cleanup")
            } }
            do {
                var frame = try XTransDecoder.decode(raw)
                report("release: after LibRaw decode")
                let native = ColorCleanup.clean(frame)
                frame.pixels = []
                report("release: after colour cleanup")
                _ = native.count
            }
            report("release: everything out of scope")
            let freed = malloc_zone_pressure_relief(nil, 0)
            report("release: after malloc_zone_pressure_relief (\(freed / 1_048_576) MB handed back)")
        case "prepare":
            if let cached = LibRawBacking.cacheURL(for: raw) { try? FileManager.default.removeItem(at: cached) }
            try LibRawBacking.prepare(raw)
            report("\(phase): after prepare")
        default:
            var settings = EditSettings()
            LibRawBacking.forcesApple = phase != "backed"
            defer { LibRawBacking.forcesApple = false }
            XCTAssertEqual(LibRawBacking.backing(for: raw) != nil, phase == "backed")
            let source = try EditRenderer.Source(url: raw)
            settings.noise = EditSettings.Noise(luminance: 0, color: 0.6, sharpness: 0.85)
            let ctx = EditRenderer.context
            for (label, scale) in [("preview 1500 px", source.scale(forLongEdge: 1500)), ("full size", 1.0)] {
                let image = try EditRenderer.decodeLinear(source, settings: settings, scale: scale)
                let cg = ctx.createCGImage(image, from: image.extent, format: .RGBAh, colorSpace: EditRenderer.displayP3)
                XCTAssertNotNil(cg)
                report("\(phase): after \(label) decode + render (\(Int(image.extent.width))×\(Int(image.extent.height)))")
            }
        }
    }

    private func report(_ step: String) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let ok = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        guard ok == KERN_SUCCESS else { return print("MEM \(step): unavailable") }
        print(String(format: "MEM %@: now %.0f MB, peak %.0f MB", step,
                     Double(info.phys_footprint) / 1_048_576, Double(info.ledger_phys_footprint_peak) / 1_048_576))
    }
}

/// SPIKE: lossless JPEG vs uncompressed backings on LIGHTSMITH_RAF: size, prepare time, and the
/// editor's decode time at preview and full size (3 runs each), and whether the pixels match.
final class LibRawBackingCompressionProbeTests: XCTestCase {
    func testCompression() throws {
        guard let path = ProcessInfo.processInfo.environment["LIGHTSMITH_RAF"] else { throw XCTSkip("Set LIGHTSMITH_RAF.") }
        let raw = URL(fileURLWithPath: path)
        let was = LibRawBacking.compression
        defer { LibRawBacking.compression = was }
        let source = try EditRenderer.Source(url: raw)
        var settings = EditSettings()
        settings.noise = EditSettings.Noise(luminance: 0, color: 0.6, sharpness: 0.85)
        let ctx = CIContext(options: [.cacheIntermediates: false, .workingFormat: CIFormat.RGBAh])
        var renders: [String: [Float]] = [:]
        for (name, compression) in [("uncompressed", DNGWriter.Compression.none), ("lossless JPEG", .losslessJPEG)] {
            LibRawBacking.compression = compression
            let url = try XCTUnwrap(LibRawBacking.cacheURL(for: raw))
            try? FileManager.default.removeItem(at: url)
            let t0 = Date()
            try LibRawBacking.prepare(raw)
            let prepare = Date().timeIntervalSince(t0)
            let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            var line = String(format: "%@: %.1f MB, prepare %.2f s", name, Double(size) / 1_048_576, prepare)
            for (label, scale) in [("preview", source.scale(forLongEdge: 1500)), ("full", 1.0)] {
                var times: [Double] = []
                for _ in 0..<3 {
                    let t = Date()
                    let image = try EditRenderer.decodeLinear(source, settings: settings, scale: scale)
                    var buf = [Float](repeating: 0, count: Int(image.extent.width * image.extent.height) * 4)
                    ctx.render(image, toBitmap: &buf, rowBytes: Int(image.extent.width) * 16, bounds: image.extent,
                               format: .RGBAf, colorSpace: EditRenderer.linearSRGB)
                    times.append(Date().timeIntervalSince(t))
                    if label == "full" { renders[name] = buf }
                }
                line += ", \(label) decode " + times.map { String(format: "%.2f", $0) }.joined(separator: "/") + " s"
            }
            print("COMPRESSION " + line)
            try? FileManager.default.removeItem(at: url)
        }
        if let a = renders["uncompressed"], let b = renders["lossless JPEG"] {
            var maxDiff: Float = 0
            for i in stride(from: 0, to: min(a.count, b.count), by: 1) { maxDiff = max(maxDiff, abs(a[i] - b[i])) }
            print("COMPRESSION full-size render max difference: \(maxDiff)")
        }
    }
}

/// SPIKE: the backed decode of LIGHTSMITH_RAF with the detail controls varied, as 8-bit crops of
/// LIGHTSMITH_CROP ("x,y,size", top-left origin) into LIGHTSMITH_OUT, and full-size timings.
final class LibRawBackingDetailProbeTests: XCTestCase {
    func testDetailVariants() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["LIGHTSMITH_RAF"], let out = env["LIGHTSMITH_OUT"], let crop = env["LIGHTSMITH_CROP"] else {
            throw XCTSkip("Set LIGHTSMITH_RAF, LIGHTSMITH_OUT and LIGHTSMITH_CROP.")
        }
        let c = crop.split(separator: ",").compactMap { Double($0) }
        let raw = URL(fileURLWithPath: path)
        try LibRawBacking.prepare(raw)
        let source = try EditRenderer.Source(url: raw)
        var s = EditSettings()
        s.exposure = 3.2
        let base = EditSettings.Noise(luminance: 0, color: 0.6, sharpness: 0.85)
        var variants: [(String, EditSettings.Noise)] = []
        func add(_ name: String, _ change: (inout EditSettings.Noise) -> Void) { var n = base; change(&n); variants.append((name, n)) }
        add("a-base") { _ in }
        add("b-lnr30") { $0.luminance = 0.3 }
        add("c-lnr60") { $0.luminance = 0.6 }
        add("d-lnr100") { $0.luminance = 1 }
        add("e-sharp-off") { $0.sharpness = 0 }
        add("f-radius1.5") { $0.radius = 1.5 }
        add("g-threshold6") { $0.threshold = 6 }
        add("h-halo100") { $0.halo = 1 }
        let ctx = EditRenderer.context
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        for (name, n) in variants {
            s.noise = n
            let t = Date()
            let image = try EditRenderer.decodeLinear(source, settings: s, scale: 1)
            _ = ctx.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: srgb)
            let seconds = Date().timeIntervalSince(t)
            let r = CGRect(x: c[0], y: image.extent.height - c[1] - c[2], width: c[2], height: c[2])
            try ctx.writePNGRepresentation(of: image.cropped(to: r), to: URL(fileURLWithPath: "\(out)/\(name).png"),
                                           format: .RGBA8, colorSpace: srgb)
            print(String(format: "DETAIL %@: full-size decode + render %.2f s", name, seconds))
        }
    }
}

/// SPIKE: on LIGHTSMITH_RAF's backing, at 1500 px, 4000 px (a Mac preview) and full size, the
/// time (median of 5, into memory as the engine holds it) of the decode alone, our detail alone
/// on that held decode, and both together as `EditRenderer.decode` makes them today.
final class LibRawDetailSplitTimingProbeTests: XCTestCase {
    func testDecodeAgainstDetail() throws {
        guard let path = ProcessInfo.processInfo.environment["LIGHTSMITH_RAF"] else { throw XCTSkip("Set LIGHTSMITH_RAF.") }
        let raw = URL(fileURLWithPath: path)
        try LibRawBacking.prepare(raw)
        let source = try EditRenderer.Source(url: raw)
        var settings = EditSettings()
        let noise = source.tunedNoise ?? EditSettings.Noise(luminance: 0.15, color: 0.5, sharpness: 0.5)
        settings.noise = noise
        func median(_ body: () throws -> Void) rethrows -> Double {
            var times: [Double] = []
            for _ in 0..<5 {
                let t = Date()
                try body()
                times.append(Date().timeIntervalSince(t))
            }
            return times.sorted()[2]
        }
        for (label, scale) in [("1500 px", source.scale(forLongEdge: 1500)), ("4000 px", source.scale(forLongEdge: 4000)), ("full", 1.0)] {
            let decodeOnly = try median {
                let f = try EditRenderer.rawFilter(source, settings: settings, scale: scale)
                f.boostAmount = 0; f.localToneMapAmount = 0; f.shadowBias = 0
                _ = AutoAdjust.Scene.held(try XCTUnwrap(f.outputImage))
            }
            let f = try EditRenderer.rawFilter(source, settings: settings, scale: scale)
            f.boostAmount = 0; f.localToneMapAmount = 0; f.shadowBias = 0
            let held = AutoAdjust.Scene.held(try XCTUnwrap(f.outputImage))
            let detailOnly = median {
                _ = AutoAdjust.Scene.held(LibRawBacking.detail(held, noise: noise, scale: Double(f.scaleFactor)))
            }
            let both = try median { _ = AutoAdjust.Scene.held(try EditRenderer.decode(source, settings: settings, scale: scale)) }
            print(String(format: "SPLIT %@ (%.0f×%.0f): decode %.0f ms, detail %.0f ms, both today %.0f ms",
                         label, held.extent.width, held.extent.height, decodeOnly * 1000, detailOnly * 1000, both * 1000))
        }
    }
}

/// The engine on LIGHTSMITH_RAF's backing: a change to the noise controls (or Exposure above
/// the decoder's) develops again from the held light without reading the file, a noise drag shows
/// the exact picture, and what's developed matches a decode made from scratch. Prints timings.
final class LibRawEngineLightTests: XCTestCase {
    func testNoiseChangesDevelopFromTheHeldLight() throws {
        guard let path = ProcessInfo.processInfo.environment["LIGHTSMITH_RAF"] else { throw XCTSkip("Set LIGHTSMITH_RAF.") }
        let raw = URL(fileURLWithPath: path)
        try LibRawBacking.prepare(raw)
        let source = try EditRenderer.Source(url: raw)
        var s = EditSettings.unedited(source)
        s.noise = EditSettings.Noise(luminance: 0.15, color: 0.5, sharpness: 0.5)
        let engine = PhotoEngine(source: source, baseExposure: s.baseExposure, previewLongEdge: 4000)
        func timed(_ label: String, _ request: PhotoEngine.RenderRequest) throws -> CGImage {
            let t = Date()
            let image = try XCTUnwrap(engine.render(request)?.image)
            print(String(format: "LIGHT %@: %.0f ms (file reads %d)", label, Date().timeIntervalSince(t) * 1000, engine.lightDecodeCount))
            return image
        }
        _ = try timed("first", .init(settings: s, scopes: false))
        XCTAssertEqual(engine.lightDecodeCount, 1)
        var sharper = s
        sharper.noise?.sharpness = 0.9
        let dragged = try timed("sharpening drag", .init(settings: sharper, allowDecode: false, scopes: false))
        XCTAssertEqual(engine.lightDecodeCount, 1, "a noise drag develops from the held light")
        _ = try timed("sharpening map", .init(settings: sharper, scopes: false, sharpeningMap: true))
        XCTAssertEqual(engine.lightDecodeCount, 1, "the map's plain picture develops from the held light")
        var brighter = sharper
        brighter.exposure += 0.5
        _ = try timed("exposure", .init(settings: brighter, scopes: false))
        XCTAssertEqual(engine.lightDecodeCount, 1, "Exposure above the decoder's doesn't read the file")
        var warmer = sharper
        warmer.temperature = (warmer.temperature ?? source.asShotTemperature) + 500
        _ = try timed("white balance", .init(settings: warmer, scopes: false))
        XCTAssertEqual(engine.lightDecodeCount, 2, "white balance does")

        // What a fresh engine decodes from scratch for the dragged settings.
        let fresh = PhotoEngine(source: source, baseExposure: s.baseExposure, previewLongEdge: 4000)
        let scratch = try XCTUnwrap(fresh.render(.init(settings: sharper, scopes: false))?.image)
        XCTAssertEqual(dragged.width, scratch.width)
        let a = EditRenderer.rgbaFloats(CIImage(cgImage: dragged), bounds: CGRect(x: 0, y: 0, width: dragged.width, height: dragged.height), colorSpace: nil)
        let b = EditRenderer.rgbaFloats(CIImage(cgImage: scratch), bounds: CGRect(x: 0, y: 0, width: scratch.width, height: scratch.height), colorSpace: nil)
        let worst = zip(a, b).map { abs($0 - $1) }.max() ?? 1
        print(String(format: "LIGHT developed vs from scratch: max difference %.4f", worst))
        XCTAssertLessThanOrEqual(worst, 2.0 / 255)
    }
}
