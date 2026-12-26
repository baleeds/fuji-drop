import CoreImage
import Foundation
#if os(iOS)
import os
#endif

/// Drawing a big picture into memory in horizontal bands when the app is short of memory
/// (export only, `bandsWhenShort`). Core Image's own memory for a render grows with the area it
/// draws at once (about 20–30 bytes a pixel over what the picture holds, measured on a full-size
/// export with masks, docs/MASKS-PLAN.md), so a full-size export of a large frame could end the
/// app on the phone. In bands it needs that for one band at a time. Same pixels: Core Image works
/// out what each band reads (its blurs reach past the band), and our kernels read only their own
/// pixel. Slower (each band works out the wide blurs again; about 50 % on a Mac for the editor's
/// renders, Dec 14), so only when the whole wouldn't fit comfortably.
extension EditRenderer {
    /// Whether `draw` may split into bands when memory is short. Set by an export's render only:
    /// the editor's renders keep their time.
    @TaskLocal static var bandsWhenShort = false

    /// Core Image's working memory for drawing one pixel at once, a generous guess.
    static let drawBytesPerPixel = 32.0
    /// The share of the memory left that one draw may count on.
    static let drawShareOfAvailable = 0.5
    /// No band shorter than this; no more bands than `maxBands`.
    static let minBandRows = 256
    static let maxBands = 16

    private static let bandsLock = NSLock()
    nonisolated(unsafe) private static var bandedCount = 0
    /// Tests: this many bands for every draw, whatever the memory.
    @TaskLocal static var forcedBands: Int?

    /// Draws split into bands since launch (for the export's memory line in the log).
    public static var bandedDraws: Int { bandsLock.withLock { bandedCount } }

    /// How many bands to draw `bounds` in: 1 unless `bandsWhenShort` and the app has too little
    /// memory left for Core Image to draw it whole (iOS only; a Mac has room).
    static func bandCount(for bounds: CGRect) -> Int {
        if let forcedBands { return max(1, min(forcedBands, Int(bounds.height))) }
        guard bandsWhenShort, !bounds.isInfinite, !bounds.isEmpty else { return 1 }
        #if os(iOS)
        let available = Double(os_proc_available_memory())
        guard available > 0 else { return 1 }
        let need = Double(bounds.width * bounds.height) * drawBytesPerPixel
        let budget = available * drawShareOfAvailable
        guard need > budget else { return 1 }
        let most = max(1, min(maxBands, Int(bounds.height) / minBandRows))
        return min(most, Int((need / budget).rounded(.up)))
        #else
        return 1
        #endif
    }

    /// `context.render(_:toBitmap:rowBytes:bounds:format:colorSpace:)`, in bands when
    /// `bandCount` says so. `bounds` in whole pixels.
    static func draw(_ image: CIImage, toBitmap base: UnsafeMutableRawPointer, rowBytes: Int, bounds: CGRect,
                     format: CIFormat, colorSpace: CGColorSpace?, context: CIContext = context) {
        let bands = bandCount(for: bounds)
        guard bands > 1 else {
            context.render(image, toBitmap: base, rowBytes: rowBytes, bounds: bounds, format: format, colorSpace: colorSpace)
            return
        }
        bandsLock.withLock { bandedCount += 1 }
        let height = Int(bounds.height)
        let rowsPerBand = (height + bands - 1) / bands
        var done = 0
        while done < height {
            let rows = min(rowsPerBand, height - done)
            // `done` rows down from the top; Core Image's y runs up.
            let band = CGRect(x: bounds.minX, y: bounds.maxY - CGFloat(done + rows), width: bounds.width, height: CGFloat(rows))
            let firstRow = bitmapTopRowFirst ? done : height - done - rows
            autoreleasepool {
                context.render(image, toBitmap: base + firstRow * rowBytes, rowBytes: rowBytes, bounds: band,
                               format: format, colorSpace: colorSpace)
            }
            done += rows
        }
    }

    /// Whether a bitmap Core Image draws starts with the picture's top row (as a CGImage does),
    /// checked once on a 1×2 picture rather than assumed, since a band placed the wrong way up
    /// would scramble the picture.
    static let bitmapTopRowFirst: Bool = {
        let top = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 1, width: 1, height: 1))
        let image = top.composited(over: CIImage(color: .black)).cropped(to: CGRect(x: 0, y: 0, width: 1, height: 2))
        var pixels = [UInt8](repeating: 0, count: 2)
        pixels.withUnsafeMutableBytes {
            context.render(image, toBitmap: $0.baseAddress!, rowBytes: 1, bounds: image.extent, format: .L8, colorSpace: nil)
        }
        return pixels[0] >= pixels[1]
    }()
}
