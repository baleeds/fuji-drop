import Foundation
import ImageIO
import UniformTypeIdentifiers

// Usage: swift run -c release rawprobe <output dir> <RAF>...
// Prints each file's report and writes every comparison image to <output dir> as JPEG.
let args = CommandLine.arguments
guard args.count >= 3 else {
    print("usage: rawprobe <output dir> <RAF>...")
    exit(2)
}
let outDir = URL(fileURLWithPath: args[1])
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

for path in args.dropFirst(2) {
    let url = URL(fileURLWithPath: path)
    let base = url.deletingPathExtension().lastPathComponent
    let probe = RAWProbe(raw: url, basename: base)
    let steps: [(String, () throws -> Void)] = [
        ("Metadata", probe.metadata), ("Look", probe.lookAndBrightness), ("Highlights", probe.highlights),
        ("Lens correction", probe.lensCorrection), ("Detail", probe.detail), ("Noise", probe.noise), ("Preview speed", probe.previewSpeed),
    ]
    for (label, step) in steps {
        do { try step() } catch { probe.note("\(label) failed: \(error.localizedDescription)") }
    }
    let result = probe.result
    print("=== \(base): \(result.headline)")
    result.lines.forEach { print("  " + $0) }
    for (ci, comparison) in result.comparisons.enumerated() {
        for (vi, variant) in comparison.variants.enumerated() {
            guard let image = variant.image.cgImage else { continue }
            let label = variant.label.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: " ", with: "_")
            let file = outDir.appendingPathComponent("\(base)_\(ci)_\(vi)_\(label).jpg")
            guard let dest = CGImageDestinationCreateWithURL(file as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { continue }
            CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
            CGImageDestinationFinalize(dest)
            print("    \(comparison.title) / \(variant.label) -> \(file.lastPathComponent)")
        }
    }
}
