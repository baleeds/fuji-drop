import CoreImage
@testable import FujiDropKit
import XCTest

/// What the masks cost in the finish: each region's mask alone (made at the guide's size, as the
/// finish makes it), the analysis' base layer, Face Enhance, on the whole frame and a zoomed-sized
/// area. Needs FUJIDROP_TEST_RAF.
final class MaskCostProbeTests: XCTestCase {
    func testMaskCosts() throws {
        guard let path = ProcessInfo.processInfo.environment["FUJIDROP_TEST_RAF"] else { throw XCTSkip("Set FUJIDROP_TEST_RAF.") }
        let source = try EditRenderer.Source(url: URL(fileURLWithPath: path))
        let opened = EditSettings.unedited(source)
        let masks = try EditMasks.measure(source, baseExposure: opened.baseExposure)
        var s = try AutoAdjust.solve(source, settings: opened).withRegions(masks).settings
        s.stock = "gold200"; s.texture = 0.8; s.clarity = 0.8
        let analysis = try EditAnalysis.analyze(source, settings: s)
        let ctx = EditRenderer.context
        let full = try EditRenderer.decode(source, settings: s, scale: 1)
        let cg = ctx.createCGImage(full, from: full.extent, format: .RGBAh, colorSpace: EditRenderer.linearSRGB)!
        let held = CIImage(cgImage: cg).transformed(by: CGAffineTransform(translationX: full.extent.minX, y: full.extent.minY))
        let e = held.extent
        let area = CGRect(x: e.midX - 625, y: e.midY - 721, width: 1250, height: 1443).integral
        let guide = EditRenderer.finishWithGuide(held, settings: s, analysis: analysis, masks: masks, keepGuide: true).guide
        let clock = ContinuousClock()
        let fails = 0
        var buffer = [UInt8](repeating: 0, count: Int(e.width) * Int(e.height) * 4)
        func draw(_ image: CIImage, _ rect: CGRect) {
            buffer.withUnsafeMutableBytes { b in
                ctx.render(image, toBitmap: b.baseAddress!, rowBytes: Int(rect.width) * 4, bounds: rect, format: .RGBA8, colorSpace: SRGB.space)
            }
        }
        func ms(_ d: Duration) -> Double { Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15 }
        func time(_ rect: CGRect, _ make: () -> CIImage?) -> String {
            var t: [Double] = []
            for _ in 0..<4 {
                t.append(ms(clock.measure {
                    if let image = make() { draw(image, rect) }
                }))
            }
            let rest = t.dropFirst().sorted()
            return String(format: "%6.0f", rest[rest.count / 2])
        }
        func finish(_ v: EditSettings, _ m: EditMasks?, _ rect: CGRect) -> String {
            var t: [Double] = []
            for _ in 0..<4 {
                t.append(ms(clock.measure {
                    let image = EditRenderer.finish(held, settings: v, analysis: analysis, masks: m, noiseISO: source.noiseISO)
                    draw(image, rect)
                }))
            }
            let rest = t.dropFirst().sorted()
            return String(format: "%6.0f", rest[rest.count / 2])
        }
        var report = "MASK COST \(source.url.lastPathComponent), regions \(s.masksInUse.map { "\($0)" }), faces \(s.usesFaces) skin \(s.faceSkin) eyes \(s.faceEyes) teeth \(s.faceTeeth) lips \(s.faceLips) hair \(s.faceHair), \(masks.faces?.faces.count ?? 0) faces\n"
        for region in s.masksInUse {
            let a = s[region]
            report += "  \(region): tone \(a.usesTone) dehaze \(a.usesDehaze) colour \(a.usesColour) detail \(s.bandDetail(region).usesDetail)\n"
        }
        var noFaces = s
        (noFaces.faceSkin, noFaces.faceEyes, noFaces.faceTeeth, noFaces.faceLips, noFaces.faceHair) = (0, 0, 0, 0, 0)
        for (label, rect) in [("whole frame", e), ("area", area)] {
            report += "\n\(label), ms:\n"
            report += "  finish, everything            \(finish(s, masks, rect))\n"
            report += "  finish, no Face Enhance       \(finish(noFaces, masks, rect))\n"
            report += "  finish, no masks or faces     \(finish(noFaces, nil, rect))\n"
            for part in ["skin", "eyes", "teeth", "lips", "hair"] {
                var only = noFaces
                switch part {
                case "skin": only.faceSkin = s.faceSkin
                case "eyes": only.faceEyes = s.faceEyes
                case "teeth": only.faceTeeth = s.faceTeeth
                case "lips": only.faceLips = s.faceLips
                default: only.faceHair = s.faceHair
                }
                report += "  finish, Face Enhance \(part.padding(toLength: 8, withPad: " ", startingAt: 0)) only \(finish(only, masks, rect))\n"
            }
            report += "  guide alone                   \(time(rect) { guide })\n"
            report += "  analysis base upsampled       \(time(rect) { EditRenderer.upsample(analysis.base, guide: guide) })\n"
            for region in s.masksInUse {
                report += "  mask \(String(describing: region).padding(toLength: 24, withPad: " ", startingAt: 0)) \(time(rect) { EditRenderer.MaskLayers(masks: masks, guide: guide).mask(region) })\n"
            }
        }
        // The masks held over the area (made once), then the finish again.
        let store = HeldMaps(rect: area.insetBy(dx: -245, dy: -245).intersection(e))
        let firstTime = EditRenderer.$heldMaps.withValue(store) {
            clock.measure { draw(EditRenderer.finish(held, settings: s, analysis: analysis, masks: masks, noiseISO: source.noiseISO), area) }
        }
        report += String(format: "\nmasks held over the area: making them (first render) %.0f ms, %d held, %.1f MB\n",
                         ms(firstTime), store.made, Double(store.bytes) / 1e6)
        let heldPixels: [UInt8] = EditRenderer.$heldMaps.withValue(store) {
            report += "  area, everything, masks held   \(finish(s, masks, area))\n"
            report += "  area, no Face Enhance, held    \(finish(noFaces, masks, area))\n"
            draw(EditRenderer.finish(held, settings: s, analysis: analysis, masks: masks, noiseISO: source.noiseISO), area)
            return Array(buffer.prefix(Int(area.width * area.height) * 4))
        }
        let plainPixels: [UInt8] = { draw(EditRenderer.finish(held, settings: s, analysis: analysis, masks: masks, noiseISO: source.noiseISO), area); return Array(buffer.prefix(Int(area.width * area.height) * 4)) }()
        var d = 0, mx = 0
        for i in heldPixels.indices where heldPixels[i] != plainPixels[i] { d += 1; mx = max(mx, abs(Int(heldPixels[i]) - Int(plainPixels[i]))) }
        report += "  held vs made each time: \(d) of \(heldPixels.count) differ, most by \(mx)/255\n"
        report += "\nrenders that failed (nil): \(fails)\n"
        print(report)
    }
}
