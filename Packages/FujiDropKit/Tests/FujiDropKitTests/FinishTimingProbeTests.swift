import CoreImage
@testable import FujiDropKit
import XCTest

/// What the finish's parts cost (the sharp zoomed area redoes the finish on every edit): the
/// RAW decode, then the whole finish, then each part's share as the finish without it, on the
/// whole full-resolution frame and on a zoomed-sized area. Auto's edit on a film stock with high
/// Texture and Clarity. Needs FUJIDROP_TEST_RAF (or FUJIDROP_SAMPLES=1, FUJIDROP_ONLY=name).
final class FinishTimingProbeTests: XCTestCase {
    func testFinishParts() throws {
        var urls = AutoReference.rafs
        if let only = ProcessInfo.processInfo.environment["FUJIDROP_ONLY"] {
            let names = Set(only.split(separator: ",").map(String.init))
            urls = urls.filter { names.contains($0.deletingPathExtension().lastPathComponent) }
        }
        guard let url = urls.first else { throw XCTSkip("Set FUJIDROP_TEST_RAF.") }
        let source = try EditRenderer.Source(url: url)
        let opened = EditSettings.unedited(source)
        let masks = try EditMasks.measure(source, baseExposure: opened.baseExposure)
        var s = try AutoAdjust.solve(source, settings: opened).withRegions(masks).settings
        s.stock = ProcessInfo.processInfo.environment["FUJIDROP_STOCK"] ?? "gold200"
        if let stock = StockLibrary.stock(s.stock) { _ = stock }
        s.texture = 0.8
        s.clarity = 0.8
        s.sharpening = max(s.sharpening, 0.3)
        s.halation = max(s.halation, 0.1)
        s.grain = max(s.grain, 0.22)
        let analysis = try EditAnalysis.analyze(source, settings: s)
        let ctx = EditRenderer.context
        let clock = ContinuousClock()
        func ms(_ d: Duration) -> Double { Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15 }

        // The decode, made and held as the zoomed render holds it.
        var report = "\(url.lastPathComponent), stock \(s.stock), masks in use \(s.masksInUse.map { "\($0)" })\n"
        var held: CIImage!
        var decodeTimes: [Double] = []
        for _ in 0..<3 {
            let t = clock.measure {
                let full = try! EditRenderer.decode(source, settings: s, scale: 1)
                let cg = ctx.createCGImage(full, from: full.extent, format: .RGBAh, colorSpace: EditRenderer.linearSRGB)!
                held = CIImage(cgImage: cg).transformed(by: CGAffineTransform(translationX: full.extent.minX, y: full.extent.minY))
            }
            decodeTimes.append(ms(t))
        }
        let e = held.extent
        report += String(format: "frame %.0f×%.0f; RAW decode (to memory) %@ ms\n", e.width, e.height,
                         decodeTimes.map { String(format: "%.0f", $0) }.joined(separator: ", "))

        // A zoomed-sized area in the middle (the phone's 1250×1443 at ~1.8 MP).
        let area = CGRect(x: e.midX - 625, y: e.midY - 721, width: 1250, height: 1443).integral

        func time(_ settings: EditSettings, masks m: EditMasks?, rect: CGRect, interactive: Bool = false) -> Double {
            var times: [Double] = []
            var failed = 0
            var mean = 0.0
            for _ in 0..<6 {
                let t = clock.measure {
                    let build = { EditRenderer.finish(held, settings: settings, analysis: analysis, masks: m, noiseISO: source.noiseISO) }
                    let image = interactive ? EditRenderer.interactive(build) : build()
                    if let cg = ctx.createCGImage(image, from: rect, format: .RGBA8, colorSpace: SRGB.space) {
                        mean = RenderLogMean.mean(cg)
                    } else { failed += 1 }
                }
                times.append(ms(t))
            }
            if failed > 0 { failures.append("\(failed)/6 failed") }
            means.append(mean)
            // The first is a warm-up (kernels compiling); the median of the rest.
            let rest = times.dropFirst().sorted()
            return rest[rest.count / 2]
        }

        var failures: [String] = []
        var means: [Double] = []
        typealias Variant = (name: String, settings: EditSettings, masks: EditMasks?)
        func without(_ name: String, _ change: (inout EditSettings) -> Void) -> Variant {
            var v = s
            change(&v)
            return ("without " + name, v, masks)
        }
        var bare = s
        bare.texture = 0; bare.clarity = 0; bare.sharpening = 0; bare.halation = 0; bare.grain = 0
        bare.highlights = 0; bare.shadows = 0; bare.dehaze = 0; bare.vignette = 0
        bare.stock = StockLibrary.standardID
        let variants: [Variant] = [
            ("everything", s, masks),
            without("Texture + Clarity") { $0.texture = 0; $0.clarity = 0 },
            without("Clarity") { $0.clarity = 0 },
            without("Sharpening") { $0.sharpening = 0 },
            without("all detail") { $0.texture = 0; $0.clarity = 0; $0.sharpening = 0 },
            without("halation") { $0.halation = 0 },
            without("grain") { $0.grain = 0 },
            without("Highlights/Shadows") { $0.highlights = 0; $0.shadows = 0 },
            without("dehaze") { $0.dehaze = 0 },
            without("film stock (Standard)") { $0.stock = StockLibrary.standardID },
            ("without masks and faces", s, nil),
            ("bare (Standard, no effects, no masks)", bare, nil),
        ]
        report += String(format: "settings: texture %.2f clarity %.2f sharpening %.2f halation %.2f grain %.2f highlights %.2f shadows %.2f dehaze %.2f\n",
                         s.texture, s.clarity, s.sharpening, s.halation, s.grain, s.highlights, s.shadows, s.dehaze)
        for (label, rect) in [("whole frame", e), ("1250×1443 area", area)] {
            report += "\n\(label) (exact; ms, median of 3 after a warm-up):\n"
            let all = time(s, masks: masks, rect: rect)
            for v in variants {
                let t = v.name == "everything" ? all : time(v.settings, masks: v.masks, rect: rect)
                let share = v.name == "everything" ? "" : String(format: "   → part costs %.0f ms (%.0f%%)", all - t, 100 * (all - t) / all)
                report += String(format: "  %-40@ %7.0f  mean %.3f%@%@\n", v.name as NSString, t, means.last ?? -1,
                                 failures.isEmpty ? "" : "  " + failures.joined(), share)
                failures = []
            }
            report += String(format: "  %-40@ %7.0f\n", "everything, interactive quality" as NSString,
                             time(s, masks: masks, rect: rect, interactive: true))
        }
        print(report)
        let out = FilmPathProbeTests.repoRoot.appendingPathComponent("build/finish-timing.txt")
        try FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
        try report.write(to: out, atomically: true, encoding: .utf8)
    }
}

/// The picture's mean (0…1) from a 16 × 16 draw, as the app's render log measures it.
enum RenderLogMean {
    static func mean(_ image: CGImage) -> Double {
        var px = [UInt8](repeating: 0, count: 16 * 16 * 4)
        px.withUnsafeMutableBytes { b in
            let c = CGContext(data: b.baseAddress, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            c.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 16))
        }
        var sum = 0
        for i in stride(from: 0, to: px.count, by: 4) { sum += Int(px[i]) + Int(px[i + 1]) + Int(px[i + 2]) }
        return Double(sum) / Double(16 * 16 * 3 * 255)
    }
}

/// Does a zoomed area match the same area cut from the whole-frame render? Per part turned off,
/// the area's mean against the whole render's same area, several times each (nondeterminism).
final class AreaMatchProbeTests: XCTestCase {
    func testAreaMatchesWhole() throws {
        guard let path = ProcessInfo.processInfo.environment["FUJIDROP_TEST_RAF"] else { throw XCTSkip("Set FUJIDROP_TEST_RAF.") }
        let source = try EditRenderer.Source(url: URL(fileURLWithPath: path))
        let opened = EditSettings.unedited(source)
        let masks = try EditMasks.measure(source, baseExposure: opened.baseExposure)
        var s = try AutoAdjust.solve(source, settings: opened).withRegions(masks).settings
        s.stock = "gold200"; s.texture = 0.8; s.clarity = 0.8; s.sharpening = 0.3; s.halation = 0.1; s.grain = 0
        let analysis = try EditAnalysis.analyze(source, settings: s)
        let ctx = EditRenderer.context
        let full = try EditRenderer.decode(source, settings: s, scale: 1)
        let cg = ctx.createCGImage(full, from: full.extent, format: .RGBAh, colorSpace: EditRenderer.linearSRGB)!
        let held = CIImage(cgImage: cg).transformed(by: CGAffineTransform(translationX: full.extent.minX, y: full.extent.minY))
        let e = held.extent
        let area = CGRect(x: e.midX - 625, y: e.midY - 721, width: 1250, height: 1443).integral
        var report = ""
        func m(_ settings: EditSettings, _ mk: EditMasks?, _ rect: CGRect) -> String {
            let image = EditRenderer.finish(held, settings: settings, analysis: analysis, masks: mk, noiseISO: source.noiseISO)
            guard let out = ctx.createCGImage(image, from: rect, format: .RGBA8, colorSpace: SRGB.space) else { return "FAIL " }
            return String(format: "%.3f", RenderLogMean.mean(out))
        }
        func row(_ name: String, _ change: (inout EditSettings) -> Void, masks mk: EditMasks? = nil, noMasks: Bool = false) {
            var v = s
            change(&v)
            let use = noMasks ? nil : masks
            // The whole frame, then its area cut out by drawing only that rect from a whole render.
            let image = EditRenderer.finish(held, settings: v, analysis: analysis, masks: use, noiseISO: source.noiseISO)
            let whole = ctx.createCGImage(image, from: e, format: .RGBA8, colorSpace: SRGB.space)
            let cut = whole?.cropping(to: CGRect(x: area.minX - e.minX, y: e.maxY - area.maxY, width: area.width, height: area.height))
            let wholeArea = cut.map { String(format: "%.3f", RenderLogMean.mean($0)) } ?? "FAIL "
            let areas = (0..<4).map { _ in m(v, use, area) }.joined(separator: " ")
            report += "  \(name.padding(toLength: 28, withPad: " ", startingAt: 0)) whole's area \(wholeArea)  area alone \(areas)\n"
        }
        row("everything", { _ in })
        row("no Texture/Clarity/Sharp", { $0.texture = 0; $0.clarity = 0; $0.sharpening = 0 })
        row("no halation", { $0.halation = 0 })
        row("no Highlights/Shadows", { $0.highlights = 0; $0.shadows = 0 })
        row("no masks", { _ in }, noMasks: true)
        row("no masks, no detail", { $0.texture = 0; $0.clarity = 0; $0.sharpening = 0 }, noMasks: true)
        print("AREA MATCH\n" + report)
    }
}
