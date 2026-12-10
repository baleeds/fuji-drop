import CoreGraphics
import CoreImage
import Foundation

/// A brush selection (docs/MASKS-PLAN.md M5 step 3): what's been painted, baked into pixels (nobody
/// edits a stroke as a parameter). Its pixels cover the decoded picture (before the crop,
/// straighten and quarter turns, as a gradient's points do) at the reference size (1500 px long
/// edge, `EditAnalysis.decodeLongEdge`), 8-bit, saved as a file of the keeper named by its content
/// (`MaskFile`), which the edit refers to. Each stroke makes a new file, so undo goes back to the
/// file before it.
public struct MaskBrush: Codable, Hashable, Sendable {
    /// Its pixels' file; nil before anything's painted (nothing selected).
    public var file: MaskFile?

    public init(file: MaskFile? = nil) { self.file = file }

    /// The brush's radius as a share of the picture's long edge (the editors' Size), and its
    /// Feather, at first.
    public static let sizes: ClosedRange<Double> = 0.003...0.25
    public static let sizeDefault = 0.04, featherDefault = 0.6
    /// Where a dab of `radius` with `feather` (0…1) is full and where it's gone: Feather's share
    /// of the radius fades, out to the radius (the ring), whatever the Feather.
    public static func fade(radius: Double, feather: Double) -> (inner: Double, outer: Double) {
        (radius * (1 - min(max(feather, 0), 1)), radius)
    }

    /// A dab's strength `t` of the way in from its edge to where it's full (0…1): a smoothstep
    /// raised to 2.2. Masks are blended in linear light, where a half-strength mask looks well
    /// over half done; the power undoes that, so the fade looks even on screen rather than full
    /// most of the way out with a thin soft rim.
    public static func falloff(_ t: Double) -> Double {
        let t = min(max(t, 0), 1)
        return pow(t * t * (3 - 2 * t), 2.2)
    }

    /// A Size as the editors show it: "4.0%".
    public static func sizeText(_ size: Double) -> String { String(format: "%.1f%%", size * 100) }

    /// Its pixels' size for a decoded picture of `size`: the reference size, the long edge 1500.
    static func pixelSize(for size: CGSize) -> (width: Int, height: Int) {
        let long = max(size.width, size.height)
        guard long > 0 else { return (0, 0) }
        let k = EditAnalysis.decodeLongEdge / long
        return (max(Int((size.width * k).rounded()), 1), max(Int((size.height * k).rounded()), 1))
    }

}

/// The brush selections' and smart selections' pixels this app has (docs/MASKS-PLAN.md M5 steps 3,
/// 4), by file: what the renders read their pixels from. Content-addressed, so a file's pixels are the same wherever
/// they were read; the library puts in the ones an edit names before it renders
/// (`KeepersLibrary.loadDrawn`), the editor each stroke as it's made. Their PNGs are kept (small:
/// strokes compress well), the pictures made from them only for the last few used.
public final class DrawnMasks: @unchecked Sendable {
    public static let shared = DrawnMasks()

    private let lock = NSLock()
    /// Files' PNGs, the most recently used last, up to `pngBytesKept`: one let go is read again
    /// from where the library keeps it (`KeepersLibrary.loadDrawn`) when it's next needed.
    private var pngs: [(hash: String, png: Data)] = []
    private var pngBytes = 0
    private let pngBytesKept: Int
    /// The pictures made, the most recently used last.
    private var images: [(hash: String, image: CIImage)] = []
    private let imagesKept = 6
    /// Strokes being painted (`BrushCanvas.painting`), the latest last: a few, for renders still
    /// under way when the next comes.
    private var live: [(hash: String, image: CIImage)] = []
    private var liveMade = 0
    private static let livePrefix = "live-"

    /// Whether `file` is a stroke being painted (`live`), not saved: its renders aren't held, as a
    /// new one comes with each move.
    static func isLive(_ file: MaskFile) -> Bool { file.hash.hasPrefix(livePrefix) }

    public init(pngBytesKept: Int = 48 << 20) { self.pngBytesKept = pngBytesKept }

    /// Whether it has `file`'s pixels (a stroke being painted's too).
    public func has(_ file: MaskFile) -> Bool {
        lock.withLock {
            // A stroke being painted's always: `image` gives the latest.
            file.isEmpty || Self.isLive(file) || pngs.contains { $0.hash == file.hash } || images.contains { $0.hash == file.hash }
        }
    }

    /// Whether it has the pixels of every file of `files`.
    public func has(_ files: [MaskFile]) -> Bool { files.allSatisfy(has) }

    /// `file`'s pixels as saved.
    public func add(_ file: MaskFile, png: Data) {
        lock.withLock { keepPNG(file.hash, png) }
    }

    /// `file`'s pixels as painted, `plane` (`MaskFile.make`'s): kept as a picture too, so the
    /// render after a stroke doesn't decode its PNG.
    func add(_ file: MaskFile, png: Data?, plane: MaskPlane) {
        lock.withLock {
            if let png { keepPNG(file.hash, png) }
            keep(file.hash, plane.image)
        }
    }

    /// `file`'s pixels as a picture at the reference size (its origin 0); nil if they aren't here.
    /// The same picture each time while it's kept, so maps made from it are held (`HeldMaps`).
    func image(_ file: MaskFile) -> CIImage? {
        lock.withLock {
            if let kept = live.first(where: { $0.hash == file.hash }) { return kept.image }
            // A stroke whose earlier state a slow render asks for after it's gone: the latest.
            if Self.isLive(file) { return live.last?.image }
            if let i = images.firstIndex(where: { $0.hash == file.hash }) {
                let kept = images.remove(at: i)
                images.append(kept)
                // Its PNG used too: the file in use isn't the first let go.
                _ = usedPNG(file.hash)
                return kept.image
            }
            let png = usedPNG(file.hash)
            guard file.isEmpty || png != nil, let plane = file.plane(png) else { return nil }
            let image = plane.image
            keep(file.hash, image)
            return image
        }
    }

    /// `file`'s pixels as a plane (to paint on, to matte); nil if they aren't here. From its PNG,
    /// else its picture (`has` counts either), so a file whose PNG was let go still paints.
    func plane(_ file: MaskFile) -> MaskPlane? {
        let (png, image) = lock.withLock { () -> (Data?, CIImage?) in
            let png = usedPNG(file.hash)
            return (png, png == nil ? images.first { $0.hash == file.hash }?.image : nil)
        }
        if file.isEmpty || png != nil { return file.plane(png) }
        return image.flatMap(MaskPlane.eightBit)
    }

    /// A stroke being painted as a brush to render, not saved: its pixels kept under a name of
    /// their own (never a file's) while the next few strokes are.
    func live(_ plane: MaskPlane) -> MaskBrush {
        lock.withLock {
            liveMade += 1
            let file = MaskFile(hash: "\(Self.livePrefix)\(liveMade)", x: 0, y: 0, width: plane.width, height: plane.height,
                                left: 0, top: 0, boxWidth: plane.width, boxHeight: plane.height)
            live.append((file.hash, plane.image))
            if live.count > 3 { live.removeFirst(live.count - 3) }
            return MaskBrush(file: file)
        }
    }

    /// A PNG kept, the least recently used let go past the budget (never the one just kept).
    private func keepPNG(_ hash: String, _ png: Data) {
        if let i = pngs.firstIndex(where: { $0.hash == hash }) { pngBytes -= pngs.remove(at: i).png.count }
        pngs.append((hash, png))
        pngBytes += png.count
        while pngBytes > pngBytesKept, pngs.count > 1 { pngBytes -= pngs.removeFirst().png.count }
    }

    /// A kept PNG, now the most recently used.
    private func usedPNG(_ hash: String) -> Data? {
        guard let i = pngs.firstIndex(where: { $0.hash == hash }) else { return nil }
        let kept = pngs.remove(at: i)
        pngs.append(kept)
        return kept.png
    }

    private func keep(_ hash: String, _ image: CIImage) {
        images.removeAll { $0.hash == hash }
        images.append((hash, image))
        if images.count > imagesKept { images.removeFirst(images.count - imagesKept) }
    }
}

/// Painting on a brush selection's pixels (docs/MASKS-PLAN.md M5 step 3): one stroke at a time,
/// dabs along the pointer's path. A stroke covers each pixel by the most any of its dabs does (so
/// going back over a spot in the same stroke doesn't build it up), then is laid on what was there:
/// painted, it adds to it as a screen does (a soft edge painted twice gets fuller); erased, it
/// takes away that much. Only the area each dab touches is worked on.
public final class BrushCanvas {
    public let width: Int
    public let height: Int
    /// The pixels before this stroke, and with it so far.
    private var base: [UInt8]
    private var out: [UInt8]
    /// This stroke's cover.
    private var stroke: [UInt8]
    /// Where this stroke's dabs are full and where they're gone (`MaskBrush.fade`), pixels.
    private var inner = 0.0, outer = 0.0, erase = false
    /// The last dab's centre (pixels), nil before the stroke's first.
    private var last: CGPoint?

    /// A canvas over `plane` (a brush's pixels), or empty at `width` × `height`.
    init(width: Int, height: Int, plane: MaskPlane? = nil) {
        (self.width, self.height) = (width, height)
        let n = width * height
        if let plane, plane.width == width, plane.height == height, plane.depth == .uint8, plane.data.count == n {
            base = [UInt8](plane.data)
        } else {
            base = [UInt8](repeating: 0, count: n)
        }
        out = base
        stroke = [UInt8](repeating: 0, count: n)
    }

    /// A canvas for a brush's pixels at the reference size for a decoded picture of `size`: what
    /// it's painted so far (nil when they aren't here, `DrawnMasks`).
    public convenience init?(brush: MaskBrush, decodedSize size: CGSize, drawn: DrawnMasks = .shared) {
        let (w, h) = MaskBrush.pixelSize(for: size)
        guard w > 0, h > 0 else { return nil }
        guard let file = brush.file else { self.init(width: w, height: h); return }
        guard let plane = drawn.plane(file) else { return nil }
        self.init(width: plane.width, height: plane.height, plane: plane)
    }

    /// Starts a stroke: `size` the brush's radius as a share of the long edge; `feather` 0…1 how
    /// much of it fades out (`MaskBrush.fade`); `erase` takes away.
    public func begin(size: Double, feather: Double, erase: Bool) {
        base = out
        stroke = [UInt8](repeating: 0, count: width * height)
        (inner, outer) = MaskBrush.fade(radius: max(size * Double(max(width, height)), 0.5), feather: feather)
        self.erase = erase
        last = nil
    }

    /// The stroke on to `point` (normalized in the decoded picture, top-left origin): dabs a tenth
    /// of the radius apart. False if it's too near the last to place one (nothing changed).
    @discardableResult
    public func paint(to point: CGPoint) -> Bool {
        let p = CGPoint(x: point.x * Double(width), y: point.y * Double(height))
        guard let from = last else {
            dab(p)
            last = p
            return true
        }
        let d = hypot(p.x - from.x, p.y - from.y), step = max(outer * 0.1, 0.5)
        guard d >= step else { return false }
        let n = Int(d / step)
        for i in 1...n {
            let t = Double(i) * step / d
            dab(CGPoint(x: from.x + (p.x - from.x) * t, y: from.y + (p.y - from.y) * t))
        }
        last = CGPoint(x: from.x + (p.x - from.x) * Double(n) * step / d, y: from.y + (p.y - from.y) * Double(n) * step / d)
        return true
    }

    /// The pixels as painted so far.
    public var plane: MaskPlane {
        MaskPlane(x: 0, y: 0, width: width, height: height, depth: .uint8, data: Data(out))
    }

    /// The stroke so far, to render as it's painted (`DrawnMasks.live`): not saved.
    public func painting(drawn: DrawnMasks = .shared) -> MaskBrush { drawn.live(plane) }

    /// The pixels as painted, as a brush's file: kept in `drawn`, and returned with the PNG to save
    /// (nil when nothing's painted: no file). Nil if they won't encode.
    public func finish(drawn: DrawnMasks = .shared) -> (brush: MaskBrush, png: Data?)? {
        guard let (file, png) = drawn.keep(plane) else { return nil }
        return (MaskBrush(file: file), png)
    }

    /// `MaskBrush.falloff` as 8-bit levels, `falloffSteps` + 1 of them from the edge in: looked up
    /// per pixel rather than a `pow` each.
    private static let falloffSteps = 1024
    private static let falloffLevels: [UInt8] = (0...falloffSteps).map {
        UInt8((MaskBrush.falloff(Double($0) / Double(falloffSteps)) * 255).rounded())
    }

    /// One dab at `c` (pixels): full inside the hard part, easing out (`MaskBrush.falloff`) to
    /// the radius.
    private func dab(_ c: CGPoint) {
        let outer = self.outer, inner = self.inner
        let x0 = max(Int((c.x - outer).rounded(.down)), 0), x1 = min(Int((c.x + outer).rounded(.up)), width - 1)
        let y0 = max(Int((c.y - outer).rounded(.down)), 0), y1 = min(Int((c.y + outer).rounded(.up)), height - 1)
        guard x0 <= x1, y0 <= y1 else { return }
        let w = width, soft = max(outer - inner, 0.001), erase = erase
        let levels = Self.falloffLevels, steps = Double(Self.falloffSteps)
        stroke.withUnsafeMutableBufferPointer { s in
            base.withUnsafeBufferPointer { b in
                out.withUnsafeMutableBufferPointer { o in
                    for y in y0...y1 {
                        let dy = Double(y) + 0.5 - c.y
                        // Only the row's span inside the circle, not the box's corners.
                        let half = (outer * outer - dy * dy).squareRoot()
                        guard half > 0 else { continue }
                        let xa = max(x0, Int((c.x - half).rounded(.down))), xb = min(x1, Int((c.x + half).rounded(.up)))
                        guard xa <= xb else { continue }
                        for x in xa...xb {
                            let dx = Double(x) + 0.5 - c.x
                            let d = (dx * dx + dy * dy).squareRoot()
                            guard d < outer else { continue }
                            let level = d > inner ? levels[Int((1 - (d - inner) / soft) * steps)] : 255
                            let i = y * w + x
                            guard level > s[i] else { continue }
                            s[i] = level
                            let k = Int(level), base = Int(b[i])
                            // Screen (painting), or the base less the stroke's share (erasing).
                            o[i] = UInt8(erase ? (base * (255 - k) + 127) / 255 : base + ((255 - base) * k + 127) / 255)
                        }
                    }
                }
            }
        }
    }
}

/// A brush part's strokes, one at a time (both editors): the stroke under way; the last one's
/// canvas, which the next stroke on the same part paints on from (while the edit still has the file
/// it ended on) rather than decoding that file again; and the part's strokes to undo and redo,
/// each the brush before it and after (until another part's painted, or `forget`).
public final class BrushStrokes {
    /// A stroke ended: where it goes, and its brush with the PNG to save (`kept` nil if the pixels
    /// wouldn't encode).
    public struct Ended {
        public let key: String
        public let layer: UUID
        public let selection: UUID
        public let kept: (brush: MaskBrush, png: Data?)?
    }

    private var current: (canvas: BrushCanvas, key: String, layer: UUID, selection: UUID, before: MaskBrush)?
    private var last: (canvas: BrushCanvas, layer: UUID, selection: UUID, file: MaskFile?)?
    private typealias Step = (before: MaskBrush, after: MaskBrush)
    private var history: (layer: UUID, selection: UUID, done: [Step], undone: [Step])?

    public init() {}

    public var isPainting: Bool { current != nil }

    /// Starts a stroke on `brush` (the part `layer`, `selection` of the keeper `key`) at `size`,
    /// `feather` (`BrushCanvas.begin`). False if one is under way, or the brush's pixels aren't
    /// here (`DrawnMasks`).
    public func begin(_ brush: MaskBrush, key: String, layer: UUID, selection: UUID, decodedSize: CGSize,
                      size: Double, feather: Double, erase: Bool) -> Bool {
        guard current == nil else { return false }
        let kept = last.flatMap { $0.layer == layer && $0.selection == selection && $0.file == brush.file ? $0.canvas : nil }
        guard let canvas = kept ?? BrushCanvas(brush: brush, decodedSize: decodedSize) else { return false }
        canvas.begin(size: size, feather: feather, erase: erase)
        current = (canvas, key, layer, selection, brush)
        return true
    }

    /// The stroke on to `point` (normalized in the decode): the part and its brush so far to
    /// render, nil if nothing changed.
    public func paint(to point: CGPoint) -> (layer: UUID, selection: UUID, brush: MaskBrush)? {
        guard let current, current.canvas.paint(to: point) else { return nil }
        return (current.layer, current.selection, current.canvas.painting())
    }

    /// The stroke ends: its pixels a file (`BrushCanvas.finish`). Nil if none was under way.
    public func end() -> Ended? {
        guard let c = current else { return nil }
        current = nil
        let kept = c.canvas.finish()
        last = kept.map { (c.canvas, c.layer, c.selection, $0.brush.file) }
        if let kept {
            if history?.layer != c.layer || history?.selection != c.selection { history = (c.layer, c.selection, [], []) }
            history?.done.append((c.before, kept.brush))
            history?.undone = []
        }
        return Ended(key: c.key, layer: c.layer, selection: c.selection, kept: kept)
    }

    /// The stroke taken back (its pixels are on the canvas, so the next starts from the file).
    public func cancel() {
        current = nil
        last = nil
    }

    /// Everything let go (another photo): any stroke under way, the last canvas, the strokes to
    /// undo.
    public func reset() {
        current = nil
        forget()
    }

    /// Drawing's done: the last canvas and the strokes to undo let go (the next stroke decodes
    /// the file again).
    public func forget() {
        guard current == nil else { return }
        last = nil
        history = nil
    }

    /// Whether the part's last stroke can be undone (redone): the part's `brush` is as that left it
    /// (nothing else changed it since: another undo, another device).
    public func canUndo(_ brush: MaskBrush?, layer: UUID, selection: UUID) -> Bool {
        current == nil && history.map { $0.layer == layer && $0.selection == selection && $0.done.last?.after == brush } ?? false
    }
    public func canRedo(_ brush: MaskBrush?, layer: UUID, selection: UUID) -> Bool {
        current == nil && history.map { $0.layer == layer && $0.selection == selection && $0.undone.last?.before == brush } ?? false
    }

    /// The part's brush before its last stroke (after the one undone last, for `redo`); nil if
    /// there's none to undo (`canUndo`).
    public func undo(_ brush: MaskBrush?, layer: UUID, selection: UUID) -> MaskBrush? {
        guard canUndo(brush, layer: layer, selection: selection), let step = history?.done.popLast() else { return nil }
        history?.undone.append(step)
        return step.before
    }
    public func redo(_ brush: MaskBrush?, layer: UUID, selection: UUID) -> MaskBrush? {
        guard canRedo(brush, layer: layer, selection: selection), let step = history?.undone.popLast() else { return nil }
        history?.done.append(step)
        return step.after
    }
}
