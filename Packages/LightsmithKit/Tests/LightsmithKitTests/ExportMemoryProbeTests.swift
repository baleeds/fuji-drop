import CoreImage
import Darwin
@testable import LightsmithKit
import XCTest

/// Export memory with masks held (docs/MASKS-PLAN.md M3, review item 8): a full-size export of a
/// heavy layered edit, what `HeldMaps` holds (each map and its bytes), and the process's peak
/// footprint while rendering, held against direct (the masks blended straight, as before M3).
/// On the Mac: the held bytes are exact; the footprint is a guide, not the iPhone's.
/// Needs LIGHTSMITH_TEST_RAF (or LIGHTSMITH_SAMPLES=1).
final class ExportMemoryProbeTests: XCTestCase {
    func testExportMemoryWithHeldMasks() throws {
        let urls = AutoReference.selectedRAFs
        guard !urls.isEmpty else { throw XCTSkip("Set LIGHTSMITH_TEST_RAF or LIGHTSMITH_SAMPLES=1.") }
        var report = "EXPORT MEMORY (full size; MB = 2^20 bytes)\n"
        for url in urls {
            let source = try EditRenderer.Source(url: url)
            let masks = try PhotoReading(reference: source).masks
            let (measurements, files) = try XCTUnwrap(PhotoMeasurements.make(masks, of: source, device: "probe"))
            let saved = try XCTUnwrap(measurements.masks(files: { files[$0] }))

            // Heavy: People (person and skin) with Face Enhance, Subject, Background with
            // Clarity, Sky twice, an inverted Sky with Texture, greenery with Highlights.
            var heavy = EditSettings.unedited(source)
            heavy[.person].exposure = 0.3
            heavy[.skin] = .init(highlights: -0.4, tint: 0.1)
            heavy.faceSkin = 0.4
            heavy[.subject] = .init(exposure: 0.2, clarity: 0.2)
            heavy[.background] = .init(exposure: -0.4, clarity: -0.3)
            heavy[.sky] = .init(exposure: -0.5, highlights: -0.3, saturation: 0.2)
            heavy.layers.append(Mask(id: UUID(), mask: AutoMaskRef(.sky), adjustments: .init(temperature: 0.3)))
            heavy.layers.append(Mask(id: UUID(), mask: AutoMaskRef(.sky), inverted: true, adjustments: .init(texture: 0.3)))
            heavy[.greenery] = .init(highlights: -0.3, saturation: 0.1)
            // Light: one Sky exposure.
            var light = EditSettings.unedited(source)
            light[.sky].exposure = -0.5

            let decoded = try EditRenderer.decode(source, settings: heavy, scale: 1)
            let e = decoded.extent.integral
            let mp = Double(e.width * e.height) / 1e6
            report += String(format: "%@ %.0f×%.0f (%.1f MP); masks in this photo: %@\n", url.lastPathComponent,
                             e.width, e.height, mp, saved.addableRegions.map(\.rawValue).joined(separator: ", "))
            for (label, s) in [("light", light), ("heavy", heavy)] {
                let analysis = try EditAnalysis.analyze(source, settings: s)
                let decoded = try EditRenderer.decode(source, settings: s, scale: 1)
                // One path per process (LIGHTSMITH_PROBE_PATH=direct or held, default held): Core
                // Image keeps the memory of its first full-size render as a pool, so whichever
                // ran first would pay for it. The pixels are read: `createCGImage` renders only then.
                let direct = ProcessInfo.processInfo.environment["LIGHTSMITH_PROBE_PATH"] == "direct"
                let maps = HeldMaps(rect: decoded.extent)
                let start = Self.footprint()
                let (peakNow, _) = try Self.peak {
                    let image = direct
                        ? EditRenderer.finish(decoded, settings: s, analysis: analysis, masks: saved, noise: source.frameNoise)
                        : try EditRenderer.$heldMaps.withValue(maps) {
                            try EditRenderer.render(source, decoded: decoded, settings: s, analysis: analysis, masks: saved)
                        }
                    let cg = try XCTUnwrap(EditRenderer.cgImage(image))
                    XCTAssertGreaterThan(cg.dataProvider?.data.map { CFDataGetLength($0) } ?? 0, 0)
                }
                let (directPeak, directBase, heldPeak, heldBase) = direct ? (peakNow, start, 0, 0) : (0, 0, peakNow, start)
                let mb = { (b: Int) in Double(b) / 1_048_576 }
                report += String(format: "  %@: %d layers in use; held %d maps, %.0f MB; %@ path, peak footprint over the start of this edit: %.0f MB\n",
                                 label, s.activeLayers.count, maps.held.count, mb(maps.bytes),
                                 direct ? "direct" : "held", mb(direct ? directPeak - directBase : heldPeak - heldBase))
                for (name, bytes) in maps.held {
                    report += String(format: "    %@: %.1f MB (%@)\n", name, mb(bytes), bytes >= Int(e.width * e.height) * 2 ? "half float" : "8-bit")
                }
            }
        }
        print(report)
    }

    /// Where the held path's memory goes: the footprint (and peak) after each step, one map at a
    /// time, against rendering the decode alone and a direct mask render.
    func testWhereHeldMemoryGoes() throws {
        guard let url = AutoReference.selectedRAFs.first else { throw XCTSkip("Set LIGHTSMITH_TEST_RAF.") }
        let source = try EditRenderer.Source(url: url)
        let masks = try PhotoReading(reference: source).masks
        let (measurements, files) = try XCTUnwrap(PhotoMeasurements.make(masks, of: source, device: "probe"))
        let saved = try XCTUnwrap(measurements.masks(files: { files[$0] }))
        let s = EditSettings.unedited(source)
        let decoded = try EditRenderer.decode(source, settings: s, scale: 1)
        let rect = decoded.extent.integral
        let (w, h) = (Int(rect.width), Int(rect.height))
        let mb = { (b: Int) in String(format: "%.0f MB", Double(b) / 1_048_576) }
        var report = "WHERE HELD MEMORY GOES (\(w)×\(h)); footprint now, peak during, over the start\n"
        let start = Self.footprint()
        func step(_ label: String, _ body: () throws -> Void) throws {
            let (peak, _) = try Self.peak(body)
            report += "  \(label): now \(mb(Self.footprint() - start)), peak \(mb(peak - start))\n"
        }
        func bitmap(_ image: CIImage, _ format: CIFormat = .L8, bpp: Int = 1) {
            var data = Data(count: w * h * bpp)
            data.withUnsafeMutableBytes { EditRenderer.context.render(image, toBitmap: $0.baseAddress!, rowBytes: w * bpp, bounds: rect, format: format, colorSpace: nil) }
        }
        try step("the decode to a CGImage (RGBA8)") { _ = try XCTUnwrap(EditRenderer.context.createCGImage(decoded, from: rect, format: .RGBA8, colorSpace: EditRenderer.displayP3)) }
        try step("again") { _ = try XCTUnwrap(EditRenderer.context.createCGImage(decoded, from: rect, format: .RGBA8, colorSpace: EditRenderer.displayP3)) }
        try step("the decode to a CGImage, its pixels read") {
            let cg = try XCTUnwrap(EditRenderer.context.createCGImage(decoded, from: rect, format: .RGBA8, colorSpace: EditRenderer.displayP3))
            let bytes = cg.dataProvider?.data.map { CFDataGetLength($0) } ?? 0
            report += "    (CGImage \(bytes / 1_048_576) MB of pixels)\n"
        }
        try step("the decode to an RGBA8 bitmap") { bitmap(decoded, .RGBA8, bpp: 4) }
        try step("the decode to an L8 bitmap") { bitmap(decoded) }
        let sky = try XCTUnwrap(saved.scene?.maps[.sky])
        try step("sky grid upsampled over the decode, to an L8 bitmap") { bitmap(EditRenderer.upsample(sky, guide: decoded)) }
        try step("again") { bitmap(EditRenderer.upsample(sky, guide: decoded)) }
        if let person = saved.people?.person {
            try step("person upsampled, to an L8 bitmap") { bitmap(EditRenderer.upsample(person, guide: decoded)) }
        }
        try step("a constant image to an L8 bitmap") { bitmap(CIImage(color: .gray).cropped(to: rect)) }
        EditRenderer.context.clearCaches()
        report += "  after clearCaches: now \(mb(Self.footprint() - start))\n"
        print(report)
    }

    /// The process's footprint before `body`, and its peak while `body` runs (sampled every 5 ms).
    static func peak(_ body: () throws -> Void) throws -> (peak: Int, base: Int) {
        let base = footprint()
        let peak = ManagedAtomicBox(base)
        let done = DispatchSemaphore(value: 0)
        let stop = AtomicFlag()
        Thread.detachNewThread {
            while !stop.isSet {
                peak.max(footprint())
                usleep(5000)
            }
            done.signal()
        }
        defer { stop.set(); done.wait() }
        try body()
        peak.max(footprint())
        return (peak.value, base)
    }

    static func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }
}

private final class ManagedAtomicBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Int
    init(_ v: Int) { stored = v }
    var value: Int { lock.withLock { stored } }
    func max(_ v: Int) { lock.withLock { stored = Swift.max(stored, v) } }
}

private final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var isSet: Bool { lock.withLock { flag } }
    func set() { lock.withLock { flag = true } }
}
