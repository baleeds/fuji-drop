import CoreImage
@testable import LightsmithKit
import XCTest

/// Under Eyes' creases (`EyeShadows.measureCreases`) on the owner's faces, through the renderer at
/// full size: writes `build/eye-creases/` (index.html): before | Under Eyes 25 (Auto) | Under
/// Eyes 100 | the creases' lift at 100 (white = 1 stop), and how long measuring them takes at full size
/// and at a 2048-px preview. Needs LIGHTSMITH_SAMPLES=1 (LIGHTSMITH_ONLY=DSCF1234,… for some).
final class EyeCreaseProbeTests: XCTestCase {
    /// Faces at least this wide at full size (pixels) are shown: smaller ones show no creases.
    static let minFaceWidth = 350.0

    func testCreases() throws {
        let env = ProcessInfo.processInfo.environment
        let only = env["LIGHTSMITH_ONLY"].map { Set($0.split(separator: ",").map(String.init)) }
        let urls = AutoReference.rafs.filter { only?.contains($0.deletingPathExtension().lastPathComponent) ?? true }
        guard !urls.isEmpty else { throw XCTSkip("Set LIGHTSMITH_SAMPLES=1.") }
        let out = FilmPathProbeTests.repoRoot.appendingPathComponent("build/eye-creases", isDirectory: true)
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var html = """
        <!doctype html><meta charset=utf-8><title>Under-eye creases</title>
        <style>body{font:13px system-ui;background:#111;color:#ddd;margin:16px}h2{font-size:14px;margin:28px 0 6px}
        .row{display:flex;gap:6px;overflow-x:auto}figure{margin:0}img{display:block;height:420px}
        figcaption{padding:4px 0}</style>
        <p>Under Eyes as the app now renders it, creases included. Columns: before · Under Eyes 25 (Auto) ·
        Under Eyes 100 · the creases' lift at 100 (white = 1 stop: the face's own share of each crease's depth).</p>
        """
        var timings: [(full: Double, preview: Double)] = []
        for url in urls {
            let name = url.deletingPathExtension().lastPathComponent
            let source = try EditRenderer.Source(url: url)
            let s = EditSettings.unedited(source)
            let masks = try EditMasks.measure(source, scene: false, faces: true, subject: false)
            guard let faces = masks.faces, let skin = faces.mask(.skin) else { continue }
            let picture = skin.extent
            let full = try EditRenderer.decode(source, settings: s, scale: 1).extent
            let f = full.width / picture.width
            let big = faces.faces.enumerated().filter { $0.element.width * f >= Self.minFaceWidth && $0.element.eyesOpen > 0.15 }
            guard !big.isEmpty else { continue }
            var auto = s, strong = s
            auto.faceUnderEyes = AutoRegionTuning.faceUnderEyes
            strong.faceUnderEyes = 1
            let renders = try [s, auto, strong].map { try EditRenderer.render(source, settings: $0, scale: 1, masks: masks) }
            // Each face's strength, as the renderer measures it, then the creases at full size and
            // at a preview's, timed.
            let guideSmall = EditRenderer.maskGuide(try EditRenderer.decodeLinear(
                source, settings: s, scale: source.scale(forLongEdge: EditAnalysis.decodeLongEdge)))
            let grids = EyeShadows.measure(faces, guide: guideSmall, picture: picture)
            let guideFull = EditRenderer.maskGuide(try EditRenderer.decodeLinear(source, settings: s, scale: 1))
            var t0 = Date()
            _ = EyeShadows.measureCreases(faces, guide: guideFull, picture: picture, grids: grids)
            let tFull = Date().timeIntervalSince(t0)
            let guidePreview = EditRenderer.maskGuide(try EditRenderer.decodeLinear(
                source, settings: s, scale: source.scale(forLongEdge: 2048)))
            t0 = Date()
            _ = EyeShadows.measureCreases(faces, guide: guidePreview, picture: picture, grids: grids)
            let tPreview = Date().timeIntervalSince(t0)
            timings.append((tFull, tPreview))
            print(String(format: "%@: full size %.0f ms, 2048 preview %.0f ms", name, tFull * 1000, tPreview * 1000))
            for (index, face) in big {
                guard let grid = grids.first(where: { $0.face == index }),
                      let c = EyeShadows.measureCreases(faces, guide: guideFull, picture: picture, grids: [grid]).first else { continue }
                let id = "\(name)-\(index)"
                let place = EyeShadows.placement(origin: c.origin, scale: c.scale, width: c.width, height: c.height,
                                                 picture: picture, render: full)
                // Shown: the creases' box and a little above it.
                let show = CGRect(x: place.rect.minX, y: place.rect.minY, width: place.rect.width,
                                  height: place.rect.height + 0.1 * face.width * f).intersection(full).integral
                let depthImage = EditRenderer.lumaImage(c.lift.map { min($0, 1) }, width: c.width, height: c.height)
                    .transformed(by: place.transform)
                    .composited(over: CIImage(color: .black).cropped(to: show))
                let labels = ["before", "Under Eyes 25 (Auto)", "Under Eyes 100", "crease lift at 100"]
                html += "<h2>\(id) · face \(Int(face.width * f)) px</h2><div class=row>"
                for (k, image) in (renders + [depthImage]).enumerated() {
                    let cg = try XCTUnwrap(EditRenderer.context.createCGImage(image.cropped(to: show), from: show,
                                                                               format: .RGBA8, colorSpace: SRGB.space))
                    let file = "\(id)-\(k).jpg"
                    try XCTUnwrap(LocalFiles.jpegData(cg, quality: 0.9)).write(to: out.appendingPathComponent(file))
                    html += "<figure><a href=\"\(file)\"><img src=\"\(file)\"></a><figcaption>\(labels[k])</figcaption></figure>"
                }
                html += "</div>"
            }
            try html.write(to: out.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        }
        let n = Double(max(timings.count, 1))
        print(String(format: "measuring creases (Mac): full size %.0f ms, preview %.0f ms on average, %.0f / %.0f at most",
                     timings.map(\.full).reduce(0, +) / n * 1000, timings.map(\.preview).reduce(0, +) / n * 1000,
                     (timings.map(\.full).max() ?? 0) * 1000, (timings.map(\.preview).max() ?? 0) * 1000))
        print("→ \(out.path)/index.html")
    }
}
