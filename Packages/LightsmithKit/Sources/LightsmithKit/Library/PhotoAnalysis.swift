import CoreGraphics
import Foundation
import GRDB
import Vision

/// What the index knows of one photo, as one device measured it (docs/LIBRARY-INDEX-PLAN.md):
/// Vision's keywords, scores, tone and colour, and its feature print, measured from its main
/// variant's preview as edited. Recomputable, so it lives only in the database (and, later, in
/// each device's index files). Each device keeps its own row of a photo; readers take the best
/// (`isBetter`). A row of version 0 is a seed: what culling measured as the frame was kept.
public struct PhotoAnalysis: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    /// Bump when what's measured changes: rows of an older version are measured again.
    public static let currentVersion = 1

    /// `Shot.key`.
    public var key: String
    /// 0 for a seed, else the version measured (`currentVersion`).
    public var version: Int
    /// The main variant as of the change it was measured from (`LibraryListing.VariantEntry.change`).
    public var change: String
    /// The long side of the picture measured: a full preview (~1920) or a small one (640).
    public var previewPixels: Int
    public var analysedAt: Date
    /// The device that measured it (`DeviceID.id`, as a string).
    public var device: String

    /// Vision's overall aesthetics score (-1…1); nil where it isn't supported.
    public var aesthetics: Float?
    /// Vision thinks it's a utility shot (a receipt, a screenshot, a document).
    public var isUtility: Bool?
    /// `ShotScore.sharpness`: relative, with no absolute scale.
    public var sharpness: Float?
    public var faceQuality: Float?
    public var faceCount: Int
    /// The least open pair of eyes (0…1), when there are faces.
    public var eyesOpen: Float?
    /// Share of pixels at black (≤ 2/255) and at white (≥ 253/255), 0…1.
    public var shadowsClipped: Float
    public var highlightsClipped: Float
    /// Mean luma, 0…1.
    public var brightness: Float
    /// Mean saturation (HSV), 0…1.
    public var saturation: Float
    /// The dominant hue in degrees (0…360), weighted by saturation; nil for a near-grey picture.
    public var hue: Float?
    /// The light class (`AutoAdjust.SceneClass.lights`) Auto's classifier finds likeliest.
    public var light: String?
    /// Vision's labels (`VNClassifyImageRequest` identifiers) and their confidence.
    public var keywords: [String: Float]
    public var printRevision: Int?
    /// `FeaturePrint.archived()`.
    public var print: Data?

    public static let databaseTableName = "analysis"
    /// `analysedAt` as seconds since 1970 (the column is a number: the `best` view and month
    /// digests compare and add it).
    public static func databaseDateEncodingStrategy(for column: String) -> DatabaseDateEncodingStrategy { .timeIntervalSince1970 }
    public static func databaseDateDecodingStrategy(for column: String) -> DatabaseDateDecodingStrategy { .timeIntervalSince1970 }

    /// Whether this row should be read before `other` for the same photo, whose main variant is
    /// now at `currentChange` (owner, Dec 24): a row for the current edit first, then the newer
    /// version, then the bigger preview, then the newer date. (`LibraryDatabase`'s `best` view
    /// orders rows the same way.)
    public func isBetter(than other: PhotoAnalysis, currentChange: String?) -> Bool {
        let mine = change == currentChange, theirs = other.change == currentChange
        if mine != theirs { return mine }
        if version != other.version { return version > other.version }
        if previewPixels != other.previewPixels { return previewPixels > other.previewPixels }
        return analysedAt > other.analysedAt
    }

    /// What culling measured of a kept frame (`ShotScore`, `FeaturePrint`) from the camera's own
    /// preview, as a row of version 0 for the unedited main variant (`change`): filters use it
    /// until the indexer measures the photo, and the indexer uses its score and print then if
    /// the photo is still at that change.
    public static func seed(key: String, change: String, device: String, score: ShotScore?, print: FeaturePrint?,
                            now: Date = Date()) -> PhotoAnalysis? {
        guard score != nil || print != nil else { return nil }
        return PhotoAnalysis(
            key: key, version: 0, change: change, previewPixels: 0, analysedAt: now, device: device,
            aesthetics: score?.aesthetics, isUtility: nil, sharpness: score?.sharpness, faceQuality: score?.faceQuality,
            faceCount: score?.faces.count ?? 0, eyesOpen: score?.eyeOpenness, shadowsClipped: 0, highlightsClipped: 0,
            brightness: 0, saturation: 0, hue: nil, light: nil, keywords: [:],
            printRevision: print?.revision, print: print?.archived())
    }

    /// Labels kept: at least this confident, at most `keywordLimit` of them.
    static let keywordConfidence: Float = 0.2
    static let keywordLimit = 30
}

/// What culling already measured of a kept frame, carried to `LibraryKeeping.keep`, which keeps
/// it as a seed row (`PhotoAnalysis.seed`).
public struct AnalysisSeed: Sendable {
    public var score: ShotScore?
    public var print: FeaturePrint?

    public init(score: ShotScore?, print: FeaturePrint?) {
        self.score = score
        self.print = print
    }
}

/// Measures a picture for the index. Slow (Vision, several Core ML models): off the main actor.
public enum PhotoAnalyser {
    /// The feature print's picture, as culling's (`ImportConfiguration.featurePrintPixels`).
    static let printPixels = 512

    /// Measures `image` (a preview of `change`). `seed`: a row at the same change whose score
    /// and print stand in for measuring them again.
    public static func analyse(_ image: CGImage, key: String, change: String, device: String,
                               seed: PhotoAnalysis? = nil) async -> PhotoAnalysis {
        let seed = seed?.change == change ? seed : nil
        // Culling's print, if made with the revision prints are made with now.
        let seedPrint = FeaturePrint.decoded(seed?.print, revision: seed?.printRevision).flatMap { $0.revision == FeaturePrinter.revision ? $0 : nil }
        async let aesthetics = ShotScorer.aesthetics(of: image)
        let (labels, light, score, print, tone) = await Background.vision { () -> ([String: Double], String?, ShotScore?, FeaturePrint?, Tone) in
            let labels = SceneClassifier.visionLabels(image) ?? [:]
            let classes = SceneClassifier.combine(light: SceneClassifier.light(image), seen: labels)
            let light = AutoAdjust.SceneClass.lights.max { (classes[$0] ?? 0) < (classes[$1] ?? 0) }
                .flatMap { (classes[$0] ?? 0) > 0 ? $0.rawValue : nil }
            let score = seed?.sharpness == nil ? try? ShotScorer.measure(image) : nil
            let print = seedPrint ?? ImageLoading.thumbnail(of: image, maxPixelSize: printPixels, space: CGColorSpace(name: CGColorSpace.sRGB)!)
                .flatMap { try? FeaturePrinter.featurePrint(of: $0) }
            return (labels, light, score, print, Tone(image))
        }
        let keywords = labels.map { ($0.key, Float($0.value)) }
            .filter { $0.1 >= PhotoAnalysis.keywordConfidence }
            .sorted { ($0.1, $1.0) > ($1.1, $0.0) }
            .prefix(PhotoAnalysis.keywordLimit)
        let measured = await aesthetics
        return PhotoAnalysis(
            key: key, version: PhotoAnalysis.currentVersion, change: change, previewPixels: max(image.width, image.height),
            analysedAt: Date(), device: device,
            aesthetics: measured?.score ?? score?.aesthetics ?? seed?.aesthetics, isUtility: measured?.isUtility,
            sharpness: score?.sharpness ?? seed?.sharpness, faceQuality: score?.faceQuality ?? seed?.faceQuality,
            faceCount: score?.faces.count ?? seed?.faceCount ?? 0, eyesOpen: score?.eyeOpenness ?? seed?.eyesOpen,
            shadowsClipped: tone.shadowsClipped, highlightsClipped: tone.highlightsClipped,
            brightness: tone.brightness, saturation: tone.saturation, hue: tone.hue, light: light,
            keywords: Dictionary(uniqueKeysWithValues: keywords.map { ($0.0, $0.1) }),
            printRevision: print?.revision, print: print?.archived())
    }

    /// Tone and colour from a 64 px copy.
    struct Tone {
        var shadowsClipped: Float = 0, highlightsClipped: Float = 0, brightness: Float = 0, saturation: Float = 0
        var hue: Float?

        init(_ image: CGImage) {
            let side = 64
            var pixels = [UInt8](repeating: 0, count: side * side * 4)
            guard let context = CGContext(data: &pixels, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            var dark = 0, bright = 0, luma = 0.0, sat = 0.0, hx = 0.0, hy = 0.0
            for i in stride(from: 0, to: pixels.count, by: 4) {
                let r = Double(pixels[i]) / 255, g = Double(pixels[i + 1]) / 255, b = Double(pixels[i + 2]) / 255
                let maxC = max(r, g, b), minC = min(r, g, b)
                if maxC <= 2.0 / 255 { dark += 1 }
                if minC >= 253.0 / 255 { bright += 1 }
                luma += SRGB.luma(r, g, b)
                let s = maxC > 0 ? (maxC - minC) / maxC : 0
                sat += s
                guard maxC > minC else { continue }
                let d = maxC - minC
                var h: Double
                if maxC == r { h = (g - b) / d } else if maxC == g { h = 2 + (b - r) / d } else { h = 4 + (r - g) / d }
                h *= 60
                if h < 0 { h += 360 }
                let angle = h * .pi / 180
                hx += s * cos(angle)
                hy += s * sin(angle)
            }
            let count = Double(side * side)
            shadowsClipped = Float(Double(dark) / count)
            highlightsClipped = Float(Double(bright) / count)
            brightness = Float(luma / count)
            saturation = Float(sat / count)
            // A dominant hue only where colour carries some weight.
            if (hx * hx + hy * hy).squareRoot() / count > 0.04 {
                var degrees = atan2(hy, hx) * 180 / .pi
                if degrees < 0 { degrees += 360 }
                hue = Float(degrees)
            }
        }
    }
}
