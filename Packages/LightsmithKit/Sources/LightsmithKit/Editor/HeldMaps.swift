import CoreImage
import Foundation

/// The maps the finish lays over the picture along its edges (the masks, Face Enhance's parts,
/// the analysis' base layer), made once over `rect` and kept in memory for as long as the decode
/// they follow is (`ZoomedRender`'s, `PhotoEngine`'s preview). They follow only the guide (the
/// decode at the base exposure) and their small measured maps, never a slider, so every edit after
/// the first reuses them: a face-heavy zoomed area finishes about 1.7 × faster (DSCF0765 on the
/// Mac: 125 → 75 ms, after a first render that makes them, about 250 ms).
///
/// Each is checked against the measured maps it was made from (the same objects), so new masks
/// or a new analysis make it again. Our own memory, not Core Image's cache, which gave back wrong
/// pictures (`EditRenderer.context`). Used by one render at a time (its owner's lock or queue).
final class HeldMaps: @unchecked Sendable {
    /// Where they're made (the held decode's pixels); outside it they stretch from the edge, as
    /// the decode does.
    let rect: CGRect
    private var entries: [String: (sources: [CIImage], tag: String, image: CIImage, bytes: Int)] = [:]
    /// Numbers measured from the picture (`value`), as the maps are.
    private var values: [String: (sources: [CIImage], value: Double)] = [:]
    /// Anything else measured from the picture (`object`), as the maps are.
    private var objects: [String: (sources: [CIImage], tag: String, object: Any)] = [:]
    /// Maps made (tests).
    private(set) var made = 0
    /// Bytes held.
    var bytes: Int { entries.values.reduce(0) { $0 + $1.bytes } }
    /// Each map held and its bytes (probes).
    var held: [(name: String, bytes: Int)] { entries.map { ($0.key, $0.value.bytes) }.sorted { $0.name < $1.name } }

    /// For a render that only reads `held` (a drag frame over an approximated decode): maps it
    /// holds come from it; maps it hasn't are made for this render only, never added to it.
    private let lookup: HeldMaps?

    init(rect: CGRect) {
        self.rect = rect.integral
        lookup = nil
    }

    init(readingFrom held: HeldMaps) {
        rect = held.rect
        lookup = held
    }

    private func entry(_ name: String, _ sources: [CIImage], _ tag: String) -> CIImage? {
        guard let entry = entries[name], entry.tag == tag, entry.sources.count == sources.count,
              zip(entry.sources, sources).allSatisfy({ $0 === $1 }) else { return nil }
        return entry.image
    }

    private func storedValue(_ name: String, _ sources: [CIImage]) -> Double? {
        guard let held = values[name], held.sources.count == sources.count,
              zip(held.sources, sources).allSatisfy({ $0 === $1 }) else { return nil }
        return held.value
    }

    private func storedObject<T>(_ name: String, _ sources: [CIImage], _ tag: String) -> T? {
        guard let held = objects[name], held.tag == tag, held.sources.count == sources.count,
              zip(held.sources, sources).allSatisfy({ $0 === $1 }) else { return nil }
        return held.object as? T
    }

    /// What's called `name`, measured from `sources` by `make` (small grids measured on the CPU,
    /// as `EyeShadows`' per face): held as `map` holds a map. A render reading from another's
    /// (`init(readingFrom:)`) holds what it makes itself for itself only.
    func object<T>(_ name: String, from sources: [CIImage], tag: String = "", _ make: () -> T) -> T {
        let lookedUp: T? = lookup?.storedObject(name, sources, tag)
        let own: T? = storedObject(name, sources, tag)
        if let o = lookedUp ?? own { return o }
        let o = EditRenderer.$quality.withValue(.exact) { make() }
        objects[name] = (sources, tag, o)
        return o
    }

    /// The number called `name`, measured from `sources` by `make`: held as `map` holds a map.
    func value(_ name: String, from sources: [CIImage], _ make: () -> Double) -> Double {
        if let v = lookup?.storedValue(name, sources) ?? storedValue(name, sources) { return v }
        let v = EditRenderer.$quality.withValue(.exact) { make() }
        values[name] = (sources, v)
        return v
    }

    /// The map called `name`, made from `sources` by `make`: held from an earlier render when made
    /// from the same sources (and `tag`: settings it's made with, which a new value replaces), else
    /// made now and held. `precise` keeps half floats (tone values); masks are blend weights, 8
    /// bits each.
    func map(_ name: String, from sources: [CIImage], tag: String = "", precise: Bool, _ make: () -> CIImage) -> CIImage {
        if let image = lookup?.entry(name, sources, tag) ?? entry(name, sources, tag) { return image }
        // Always the exact maps, even for a drag's frame: they're kept for the exact render after.
        let image = EditRenderer.$quality.withValue(.exact) { make() }
        let w = Int(rect.width), h = Int(rect.height)
        guard w > 0, h > 0, !image.extent.isInfinite else { return image }
        // One channel: four read about a quarter faster but take four times the memory
        // (DSCF0765's area: 75 against 55 ms, 57 against 215 MB).
        let (format, bytesPerPixel): (CIFormat, Int) = precise ? (.Lh, 2) : (.L8, 1)
        var data = Data(count: w * h * bytesPerPixel)
        data.withUnsafeMutableBytes { b in
            EditRenderer.context.render(image, toBitmap: b.baseAddress!, rowBytes: w * bytesPerPixel, bounds: rect,
                                        format: format, colorSpace: nil)
        }
        let held = CIImage(bitmapData: data, bytesPerRow: w * bytesPerPixel, size: rect.size, format: format, colorSpace: nil)
            .transformed(by: CGAffineTransform(translationX: rect.minX, y: rect.minY))
            .clampedToExtent().cropped(to: image.extent)
        entries[name] = (sources, tag, held, w * h * bytesPerPixel)
        made += 1
        return held
    }
}

extension EditRenderer {
    /// The maps held for the render being built (`ZoomedRender`); nil makes every map afresh.
    @TaskLocal static var heldMaps: HeldMaps?

    /// `make()`, held in `heldMaps` when there are any (see `HeldMaps.map`).
    static func held(_ name: String, from sources: [CIImage?], tag: String = "", precise: Bool = false,
                     _ make: () -> CIImage) -> CIImage {
        guard let maps = heldMaps else { return make() }
        return maps.map(name, from: sources.compactMap { $0 }, tag: tag, precise: precise, make)
    }

    /// `make()`, held in `heldMaps` when there are any (see `HeldMaps.value`).
    static func heldValue(_ name: String, from sources: [CIImage?], _ make: () -> Double) -> Double {
        guard let maps = heldMaps else { return make() }
        return maps.value(name, from: sources.compactMap { $0 }, make)
    }

    /// `make()`, held in `heldMaps` when there are any (see `HeldMaps.object`).
    static func heldObject<T>(_ name: String, from sources: [CIImage?], tag: String = "", _ make: () -> T) -> T {
        guard let maps = heldMaps else { return make() }
        return maps.object(name, from: sources.compactMap { $0 }, tag: tag, make)
    }

    /// `map` laid over `guide` along its edges (`upsample`), held, keyed on `map` itself.
    static func heldUpsample(_ map: CIImage, guide: CIImage, precise: Bool = false) -> CIImage {
        held("upsample \(ObjectIdentifier(map))", from: [map], precise: precise) { upsample(map, guide: guide) }
    }
}
