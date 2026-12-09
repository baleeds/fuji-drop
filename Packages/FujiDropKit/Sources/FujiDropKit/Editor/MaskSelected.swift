import CoreGraphics
import CoreImage
import Foundation
#if canImport(Vision)
import Vision
#endif

/// A smart selection (docs/MASKS-PLAN.md M5 step 4): what Vision's iterative segmentation
/// (`GenerateIterativeSegmentationRequest`, macOS 27, iOS 27) selected from a tap or a box, refined
/// with taps that include or exclude, then matted. Kept as pixels, as a brush is: its selection at
/// the reference size (1500 px long edge) and, once done, its matte at the matting size (half the
/// photo's long edge, as the Subject's), both covering the decoded picture (before the crop,
/// straighten and quarter turns) and saved as files of the keeper named by their content
/// (`MaskFile`). The taps and box are kept for information only: another model, or a device
/// without one, can't make the same pixels from them.
public struct MaskSelected: Codable, Hashable, Sendable {
    /// A tap, normalized in the decoded picture (top-left origin): included in the selection, or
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

    /// What it started from, when not a tap.
    public var box: Box?
    /// In order: the first (without a box) what it started from, always included.
    public var taps: [Tap]
    /// Vision's selection; nil before anything's selected.
    public var file: MaskFile?
    /// The selection matted (`matted(_:source:)`); nil until it's done.
    public var matted: MaskFile?

    public init(box: Box? = nil, taps: [Tap] = [], file: MaskFile? = nil, matted: MaskFile? = nil) {
        (self.box, self.taps, self.file, self.matted) = (box, taps, file, matted)
    }

    /// Whether nothing's been asked for yet (no box, no tap).
    public var isEmpty: Bool { box == nil && taps.isEmpty }

    /// What renders: the matte once done, else the selection.
    var shown: MaskFile? { matted ?? file }

    /// Whether it has a selection not matted yet.
    public var needsMatting: Bool { file.map { !$0.isEmpty } == true && matted == nil }

    /// With `tap` added: the first included (it starts the selection), the selection and matte
    /// gone until it's selected again.
    public func adding(_ tap: Tap) -> MaskSelected {
        var tap = tap
        if isEmpty { tap.included = true }
        return MaskSelected(box: box, taps: taps + [tap])
    }

    /// Started again from `box`.
    public static func boxed(_ rect: CGRect) -> MaskSelected { MaskSelected(box: Box(rect)) }

    /// The selection `file` (its pixels in `drawn`; nil when they aren't) matted over `source`'s
    /// reference decode at the matting size (`ReferenceDecode.mattingDecode`) by learned matting
    /// (`SubjectMatting`), as the Subject is: its edge, hair and all, set by the picture. At the
    /// matting size, its origin 0. Slow (a decode and the model): not on the main thread.
    public static func matted(_ file: MaskFile, source: EditRenderer.Source, drawn: DrawnMasks = .shared) throws -> MaskPlane? {
        guard let plane = drawn.plane(file) else { return nil }
        return try EditRenderer.$quality.withValue(.exact) {
            try EditRenderer.$heldMaps.withValue(nil) {
                let decoded = try ReferenceDecode.mattingDecode(source)
                let guide = EditRenderer.maskGuide(decoded)
                let e = guide.extent
                // Lanczos can ring past 0…1.
                guard let laid = EditRenderer.eightBit(EditRenderer.enlarged(plane.image, guide: guide).applyingFilter("CIColorClamp").cropped(to: e))
                else { return nil }
                let matte = try SubjectMatting().matte(laid, over: guide)
                return MaskPlane(matte.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)), depth: .uint8)
            }
        }
    }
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
/// its reference decode (`PhotoReading.picture`, 1500 px). A selection asked again with a tap more
/// adds the tap to the request already made (a few milliseconds, against about 90 for a new one);
/// otherwise (another box, a tap undone) it's made again from the box and taps. The first request
/// of a run loads the model (5–6 s on the Mac), and the first ever downloads it (about a minute).
/// One select at a time: the caller waits for each.
@available(macOS 27, iOS 27, *)
public final class SmartSelector: @unchecked Sendable {
    private let picture: CGImage
    private var request: GenerateIterativeSegmentationRequest?
    /// What `request` has been given.
    private var asked: (box: MaskSelected.Box?, taps: [MaskSelected.Tap])?

    public init(picture: CGImage) { self.picture = picture }

    /// Gets Vision's model on this device: a few milliseconds when it's here (its status can read
    /// not ready even then), about a minute the first time.
    public static func prepare() async throws {
        let request = GenerateIterativeSegmentationRequest(seedPoint: NormalizedPoint(x: 0.5, y: 0.5))
        if await request.assetStatus != .ready { try await request.downloadAssets() }
    }

    /// What `selected`'s box or first tap selects, refined by its other taps: 8-bit pixels at the
    /// picture's size (origin 0), none selected when Vision finds nothing. Nil when it's empty.
    public func select(_ selected: MaskSelected) async throws -> MaskPlane? {
        guard !selected.isEmpty else { return nil }
        let request: GenerateIterativeSegmentationRequest
        let new: ArraySlice<MaskSelected.Tap>
        if let kept = self.request, let asked, asked.box == selected.box, !asked.taps.isEmpty,
           selected.taps.starts(with: asked.taps), selected.taps.count > asked.taps.count {
            request = kept
            new = selected.taps.dropFirst(asked.taps.count)
        } else if let box = selected.box {
            request = GenerateIterativeSegmentationRequest(seedBox: Self.vision(box.rect))
            new = selected.taps[...]
        } else {
            request = GenerateIterativeSegmentationRequest(seedPoint: Self.vision(selected.taps[0].point))
            new = selected.taps.dropFirst()
        }
        if request !== self.request {
            request.qualityLevel = .accurate
            if await request.assetStatus != .ready { try await request.downloadAssets() }
        }
        for tap in new {
            if tap.included { try request.addIncludedPoint(Self.vision(tap.point)) } else { try request.addExcludedPoint(Self.vision(tap.point)) }
        }
        (self.request, asked) = (request, (selected.box, selected.taps))
        let size = CGSize(width: picture.width, height: picture.height)
        guard let mask = try await request.perform(on: picture) else {
            return MaskPlane(x: 0, y: 0, width: picture.width, height: picture.height, depth: .uint8,
                             data: Data(count: picture.width * picture.height))
        }
        // One channel of raw values (not colour-managed), stretched over the picture.
        let m = CIImage(cgImage: try mask.cgImage, options: [.colorSpace: NSNull()])
        let laid = m.transformed(by: CGAffineTransform(scaleX: size.width / m.extent.width, y: size.height / m.extent.height))
            .cropped(to: CGRect(origin: .zero, size: size))
        return MaskPlane(laid, depth: .uint8)
    }

    /// A point normalized with its origin at the top left, as Vision's (bottom left).
    static func vision(_ p: CGPoint) -> NormalizedPoint { NormalizedPoint(x: p.x, y: 1 - p.y) }

    static func vision(_ r: CGRect) -> NormalizedRect {
        NormalizedRect(x: r.minX, y: 1 - r.maxY, width: r.width, height: r.height)
    }
}
#endif
