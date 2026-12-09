import CoreGraphics
import CoreImage
import Foundation
import os
#if canImport(Vision)
import CoreVideo
import Vision
#endif

/// A smart selection (docs/MASKS-PLAN.md M5 step 4): what Vision's iterative segmentation
/// (`GenerateIterativeSegmentationRequest`, macOS 27, iOS 27) selected, then matted. Its parts are
/// each an object, selected from a click, a stroke painted over it or around it, or a box, and
/// refined with clicks that include or leave out; the selection is them all. Kept as pixels, as a
/// brush is: its selection at the reference size (1500 px long edge) and, once done, its matte at
/// the matting size (half the photo's long edge, as the Subject's), both covering the decoded
/// picture (before the crop, straighten and quarter turns) and saved as files of the keeper named
/// by their content (`MaskFile`). The parts are kept for information only: another model, or a
/// device without one, can't make the same pixels from them.
public struct MaskSelected: Codable, Hashable, Sendable {
    /// A click, normalized in the decoded picture (top-left origin): included in the selection, or
    /// left out of it.
    public struct Tap: Codable, Hashable, Sendable {
        public var x: Double
        public var y: Double
        public var included: Bool

        public init(_ point: CGPoint, included: Bool = true) {
            (x, y, self.included) = (point.x, point.y, included)
        }

        public var point: CGPoint { CGPoint(x: x, y: y) }
    }

    /// A box, normalized in the decoded picture (top-left origin).
    public struct Box: Codable, Hashable, Sendable {
        public var x: Double
        public var y: Double
        public var width: Double
        public var height: Double

        public init(_ rect: CGRect) {
            let r = rect.standardized
            (x, y, width, height) = (r.minX, r.minY, r.width, r.height)
        }

        public var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    }

    /// A stroke painted over an object or around it, normalized in the decoded picture (top-left
    /// origin): its points in order, x and y in turn; its width a share of the long edge.
    public struct Stroke: Codable, Hashable, Sendable {
        public var points: [Double]
        public var width: Double

        public init(_ points: [CGPoint], width: Double) {
            self.points = points.flatMap { [$0.x, $0.y] }
            self.width = width
        }

        public var path: [CGPoint] {
            stride(from: 0, to: points.count - 1, by: 2).map { CGPoint(x: points[$0], y: points[$0 + 1]) }
        }

        /// Up to `count` points spread along it, its ends included.
        func spread(_ count: Int) -> [CGPoint] {
            let path = self.path
            guard path.count > 2, count > 1 else { return path }
            let steps = zip(path, path.dropFirst()).map { hypot($1.x - $0.x, $1.y - $0.y) }
            let length = steps.reduce(0, +)
            guard length > 0 else { return [path[0]] }
            var out = [path[0]], walked = 0.0, next = length / Double(count - 1)
            for (i, step) in steps.enumerated() {
                while step > 0, walked + step >= next - 1e-9, out.count < count - 1 {
                    let t = (next - walked) / step
                    out.append(CGPoint(x: path[i].x + t * (path[i + 1].x - path[i].x), y: path[i].y + t * (path[i + 1].y - path[i].y)))
                    next += length / Double(count - 1)
                }
                walked += step
            }
            return out + [path[path.count - 1]]
        }
    }

    /// One object: selected from its box, else its stroke, else its first click (always
    /// included), refined by its other clicks in order.
    public struct Part: Codable, Hashable, Sendable {
        public var box: Box?
        public var stroke: Stroke?
        public var taps: [Tap]

        public init(box: Box? = nil, stroke: Stroke? = nil, taps: [Tap] = []) {
            (self.box, self.stroke, self.taps) = (box, stroke, taps)
        }
    }

    /// Its objects, in the order they were asked for.
    public var parts: [Part]
    /// Vision's selection; nil before anything's selected.
    public var file: MaskFile?
    /// The selection matted (`matted(_:source:)`); nil until it's done.
    public var matted: MaskFile?

    public init(parts: [Part] = [], file: MaskFile? = nil, matted: MaskFile? = nil) {
        (self.parts, self.file, self.matted) = (parts, file, matted)
    }

    private enum CodingKeys: String, CodingKey { case parts, file, matted, box, taps }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let parts = try c.decodeIfPresent([Part].self, forKey: .parts) {
            self.parts = parts
        } else {
            // Made before it had parts: its box and taps the one.
            let box = try c.decodeIfPresent(Box.self, forKey: .box), taps = try c.decodeIfPresent([Tap].self, forKey: .taps) ?? []
            parts = box == nil && taps.isEmpty ? [] : [Part(box: box, taps: taps)]
        }
        file = try c.decodeIfPresent(MaskFile.self, forKey: .file)
        matted = try c.decodeIfPresent(MaskFile.self, forKey: .matted)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(parts, forKey: .parts)
        try c.encodeIfPresent(file, forKey: .file)
        try c.encodeIfPresent(matted, forKey: .matted)
    }

    /// Whether nothing's been asked for yet.
    public var isEmpty: Bool { parts.isEmpty }

    /// What renders: the matte once done, else the selection.
    var shown: MaskFile? { matted ?? file }

    /// Whether it has a selection not matted yet.
    public var needsMatting: Bool { file.map { !$0.isEmpty } == true && matted == nil }

    /// With a click added, the selection and matte gone until it's selected again. The first
    /// starts it (included, whatever's asked); an included one refines the last object; one left
    /// out, every object.
    public func adding(_ tap: Tap) -> MaskSelected {
        var parts = self.parts
        if parts.isEmpty {
            parts = [Part(taps: [Tap(tap.point)])]
        } else if tap.included {
            parts[parts.count - 1].taps.append(tap)
        } else {
            for i in parts.indices { parts[i].taps.append(tap) }
        }
        return MaskSelected(parts: parts)
    }

    /// With a stroke added, the selection and matte gone until it's selected again: included, what
    /// it's over or around selected too (another object); left out, a few points along it left
    /// out of every object. One left out of nothing changes nothing.
    public func adding(_ stroke: Stroke, included: Bool) -> MaskSelected {
        if included { return MaskSelected(parts: parts + [Part(stroke: stroke)]) }
        guard !isEmpty else { return self }
        var parts = self.parts
        for point in stroke.spread(Self.pointsLeftOut) {
            for i in parts.indices { parts[i].taps.append(Tap(point, included: false)) }
        }
        return MaskSelected(parts: parts)
    }

    /// How many points along a stroke that leaves out are left out.
    static let pointsLeftOut = 8

    /// One object from `box` (no longer made in the app: for tests, as edits made before were).
    public static func boxed(_ rect: CGRect) -> MaskSelected { MaskSelected(parts: [Part(box: Box(rect))]) }

    /// The selection `file` (its pixels in `drawn`; nil when they aren't) matted over `source`'s
    /// reference decode at the matting size (`ReferenceDecode.mattingDecode`) by learned matting
    /// (`SubjectMatting`), as the Subject is: its edge, hair and all, set by the picture. Its
    /// unsure band is sized to what's selected (`band`), so a small thing keeps a sure middle;
    /// should the matte still lose most of it (`kept`), the selection as it is. At the matting
    /// size, its origin 0. Slow (a decode and the model): not on the main thread.
    public static func matted(_ file: MaskFile, source: EditRenderer.Source, drawn: DrawnMasks = .shared) throws -> MaskPlane? {
        guard let plane = drawn.plane(file) else { return nil }
        return try EditRenderer.$quality.withValue(.exact) {
            try EditRenderer.$heldMaps.withValue(nil) {
                let decoded = try ReferenceDecode.mattingDecode(source)
                let guide = EditRenderer.maskGuide(decoded)
                let e = guide.extent
                // Lanczos can ring past 0…1. At origin 0 (the decode's may not be).
                let toOrigin = CGAffineTransform(translationX: -e.minX, y: -e.minY)
                guard let laid = MaskPlane.eightBit(EditRenderer.enlarged(plane.image, guide: guide).applyingFilter("CIColorClamp")
                    .cropped(to: e).transformed(by: toOrigin)) else { return nil }
                let (inside, outside) = band(selected: plane.share, aspect: e.width / max(e.height, 1))
                let matte = try SubjectMatting().matte(laid.image.transformed(by: toOrigin.inverted()), over: guide,
                                                       inside: inside, outside: outside)
                guard let matted = MaskPlane.eightBit(matte.transformed(by: toOrigin)) else { return nil }
                guard laid.share == 0 || matted.share / laid.share >= keptAtLeast else {
                    log.notice("Matting kept \(Int(100 * matted.share / laid.share))% of the selection: the selection kept as it is")
                    return laid
                }
                return matted
            }
        }
    }

    /// The matting band (shares of the long edge, inside the selection's edge and outside it) for
    /// a selection covering `selected` of a picture `aspect` wide to high: the Subject's
    /// (`SubjectMatting.inside`, `.outside`), narrowed for a small one to `bandOfSize` of the side
    /// of a square of its area, so the band never reaches its middle. On DSCF3466 a sign 0.5 % of
    /// the picture lost all but 0.02 % to the Subject's band.
    static func band(selected: Double, aspect: Double) -> (inside: Double, outside: Double) {
        // The square's side as a share of the long edge.
        let side = (selected * min(aspect, 1 / aspect)).squareRoot()
        let inside = min(SubjectMatting.inside, bandOfSize * side)
        return (inside, inside * SubjectMatting.outside / SubjectMatting.inside)
    }

    /// The band's share of a small selection's size (`band`).
    static let bandOfSize = 0.15
    /// How much of the selection the matte must keep to be used (else the selection is).
    static let keptAtLeast = 0.5

    private static let log = Logger(subsystem: "FujiDropKit", category: "MaskSelected")
}

extension DrawnMasks {
    /// `plane` (8-bit, origin 0) as a file, kept here: the file and its PNG to save (nil when it's
    /// empty: no file). Nil if it won't encode.
    public func keep(_ plane: MaskPlane) -> (file: MaskFile, png: Data?)? {
        guard let (file, png) = MaskFile.make(plane) else { return nil }
        add(file, png: png, plane: plane)
        return (file, png)
    }
}

#if canImport(Vision)
/// Smart select over one photo (docs/MASKS-PLAN.md M5 step 4): Vision's iterative segmentation on
/// its reference decode (`PhotoReading.picture`, 1500 px), a request for each of a selection's
/// objects (`MaskSelected.Part`: Vision follows one object a request), what they select together.
/// An object asked again with a click more adds the click to its request already made (a few
/// milliseconds, against about 90 for a new one); one unchanged isn't asked again; otherwise
/// (another seed, a click undone) it's made again. The first request of a run loads the model
/// (5–6 s on the Mac), and the first ever downloads it (about a minute). One select at a time:
/// the caller waits for each.
@available(macOS 27, iOS 27, *)
public final class SmartSelector: @unchecked Sendable {
    private let picture: CGImage
    /// An object's request, what it's been given, and what it selected.
    private typealias Asked = (request: GenerateIterativeSegmentationRequest, part: MaskSelected.Part, plane: MaskPlane)
    /// Each object's, in order.
    private var asked: [Asked] = []

    public init(picture: CGImage) { self.picture = picture }

    /// Gets Vision's model on this device: a few milliseconds when it's here (its status can read
    /// not ready even then), about a minute the first time.
    public static func prepare() async throws {
        let request = GenerateIterativeSegmentationRequest(seedPoint: NormalizedPoint(x: 0.5, y: 0.5))
        if await request.assetStatus != .ready { try await request.downloadAssets() }
    }

    /// What `selected`'s objects select together: 8-bit pixels at the picture's size (origin 0),
    /// none selected when Vision finds nothing. Nil when it's empty.
    public func select(_ selected: MaskSelected) async throws -> MaskPlane? {
        guard !selected.isEmpty else { return nil }
        var made: [Asked] = []
        for (i, part) in selected.parts.enumerated() {
            made.append(try await select(part, kept: i < asked.count ? asked[i] : nil))
        }
        asked = made
        guard var union = made.first?.plane.data else { return nil }
        for other in made.dropFirst() { Self.maximum(&union, other.plane.data) }
        return MaskPlane(x: 0, y: 0, width: picture.width, height: picture.height, depth: .uint8, data: union)
    }

    /// One object: as it was, its request given the clicks it's gained, or a new request.
    private func select(_ part: MaskSelected.Part, kept: Asked?) async throws -> Asked {
        if let kept, kept.part == part { return kept }
        let request: GenerateIterativeSegmentationRequest
        let new: ArraySlice<MaskSelected.Tap>
        if let kept, kept.part.box == part.box, kept.part.stroke == part.stroke,
           part.taps.starts(with: kept.part.taps) {
            request = kept.request
            new = part.taps.dropFirst(kept.part.taps.count)
        } else if let box = part.box {
            request = GenerateIterativeSegmentationRequest(seedBox: Self.vision(box.rect))
            new = part.taps[...]
        } else if let stroke = part.stroke {
            request = GenerateIterativeSegmentationRequest(seedScribbleBuffer: try scribble(stroke))
            new = part.taps[...]
        } else if let first = part.taps.first {
            request = GenerateIterativeSegmentationRequest(seedPoint: Self.vision(first.point))
            new = part.taps.dropFirst()
        } else {
            throw CocoaError(.featureUnsupported)
        }
        if request !== kept?.request {
            request.qualityLevel = .accurate
            if await request.assetStatus != .ready { try await request.downloadAssets() }
        }
        for tap in new {
            if tap.included { try request.addIncludedPoint(Self.vision(tap.point)) } else { try request.addExcludedPoint(Self.vision(tap.point)) }
        }
        let size = CGSize(width: picture.width, height: picture.height)
        guard let mask = try await request.perform(on: picture) else {
            return (request, part, MaskPlane(x: 0, y: 0, width: picture.width, height: picture.height, depth: .uint8,
                                             data: Data(count: picture.width * picture.height)))
        }
        // One channel of raw values (not colour-managed), stretched over the picture.
        let m = CIImage(cgImage: try mask.cgImage, options: [.colorSpace: NSNull()])
        let laid = m.transformed(by: CGAffineTransform(scaleX: size.width / m.extent.width, y: size.height / m.extent.height))
            .cropped(to: CGRect(origin: .zero, size: size))
        guard let plane = MaskPlane.eightBit(laid) else { throw CocoaError(.featureUnsupported) }
        return (request, part, plane)
    }

    /// `a` made the larger of it and `b` byte by byte (the same length), 16 at a time.
    static func maximum(_ a: inout Data, _ b: Data) {
        b.withUnsafeBytes { o in
            a.withUnsafeMutableBytes { u in
                let n = min(u.count, o.count), wide = n / 16 * 16
                var j = 0
                while j < wide {
                    let m = pointwiseMax(u.loadUnaligned(fromByteOffset: j, as: SIMD16<UInt8>.self),
                                         o.loadUnaligned(fromByteOffset: j, as: SIMD16<UInt8>.self))
                    u.storeBytes(of: m, toByteOffset: j, as: SIMD16<UInt8>.self)
                    j += 16
                }
                while j < n { u[j] = max(u[j], o[j]); j += 1 }
            }
        }
    }

    /// `stroke` painted white on black, one channel, at half the picture's size (as well
    /// followed as at its full size, in a third of the time).
    private func scribble(_ stroke: MaskSelected.Stroke) throws -> CVReadOnlyPixelBuffer {
        let (w, h) = (max(1, picture.width / 2), max(1, picture.height / 2))
        var made: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_OneComponent8,
                                  [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &made) == kCVReturnSuccess,
              let buffer = made else { throw CocoaError(.featureUnsupported) }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else { throw CocoaError(.featureUnsupported) }
        ctx.setFillColor(gray: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setStrokeColor(gray: 1, alpha: 1)
        ctx.setLineWidth(max(1, stroke.width * Double(max(w, h))))
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        // The context's origin is at the bottom left, over the buffer's top row last.
        let path = stroke.path.map { CGPoint(x: $0.x * Double(w), y: (1 - $0.y) * Double(h)) }
        if path.count == 1 { ctx.addLines(between: [path[0], path[0]]) } else { ctx.addLines(between: path) }
        ctx.strokePath()
        return CVReadOnlyPixelBuffer(unsafeBuffer: buffer)
    }

    /// A point normalized with its origin at the top left, as Vision's (bottom left).
    static func vision(_ p: CGPoint) -> NormalizedPoint { NormalizedPoint(x: p.x, y: 1 - p.y) }

    static func vision(_ r: CGRect) -> NormalizedRect {
        NormalizedRect(x: r.minX, y: 1 - r.maxY, width: r.width, height: r.height)
    }
}
#endif
