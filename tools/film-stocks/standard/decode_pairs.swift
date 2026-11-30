// Paired Core Image decodes of RAFs, for measuring the Standard stock (`python -m filmstocks
// standard-curve`). For each RAF and each exposure in −1…+2 EV, at `long edge` pixels:
//
//   <name>_<ev>.lin.f32    the film engine's decode: boostAmount, localToneMapAmount, shadowBias 0
//   <name>_<ev>.boost.f32  Apple's default but shadowBias 0 (the boost curve alone)
//   <name>_<ev>.apple.f32  Apple's default render (what the editor shows today)
//   <name>_<ev>.txt        width height
//
// RGBA float32, extended linear sRGB, highlight headroom kept (extendedDynamicRangeAmount 1).
//
//   swiftc -O standard/decode_pairs.swift -o .build/decode_pairs
//   .build/decode_pairs <out dir> 750 ../../samples/*.RAF
import CoreImage
import Foundation

let args = CommandLine.arguments
guard args.count >= 4, let longEdge = Double(args[2]) else {
    print("usage: decode_pairs <out dir> <long edge> RAF…")
    exit(2)
}
let out = URL(fileURLWithPath: args[1])
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
let context = CIContext(options: [.cacheIntermediates: false, .workingFormat: CIFormat.RGBAh])
let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!

func write(_ image: CIImage, _ url: URL) throws -> (Int, Int) {
    let e = image.extent.integral
    let w = Int(e.width), h = Int(e.height)
    var px = [Float](repeating: 0, count: w * h * 4)
    context.render(image, toBitmap: &px, rowBytes: w * 16, bounds: e, format: .RGBAf, colorSpace: linear)
    try px.withUnsafeBytes { Data($0) }.write(to: url)
    return (w, h)
}

for path in args.dropFirst(3) {
    let url = URL(fileURLWithPath: path)
    let name = url.deletingPathExtension().lastPathComponent
    guard let probe = CIRAWFilter(imageURL: url), let full = probe.outputImage?.extent else {
        print("\(name): Core Image can't decode it")
        continue
    }
    print("\(name): boost \(probe.boostAmount), localToneMap \(probe.localToneMapAmount), shadowBias \(probe.shadowBias)")
    for ev in [-1.0, 0.0, 1.0, 2.0] {
        func decode(_ configure: (CIRAWFilter) -> Void) -> CIImage {
            let f = CIRAWFilter(imageURL: url)!
            f.scaleFactor = Float(longEdge / max(full.width, full.height))
            f.extendedDynamicRangeAmount = 1
            f.exposure = Float(ev)
            configure(f)
            return f.outputImage!
        }
        let stem = out.appendingPathComponent("\(name)_\(ev)").path
        let (w, h) = try write(decode { $0.boostAmount = 0; $0.localToneMapAmount = 0; $0.shadowBias = 0 },
                               URL(fileURLWithPath: stem + ".lin.f32"))
        _ = try write(decode { $0.shadowBias = 0 }, URL(fileURLWithPath: stem + ".boost.f32"))
        _ = try write(decode { _ in }, URL(fileURLWithPath: stem + ".apple.f32"))
        try "\(w) \(h)".write(toFile: stem + ".txt", atomically: true, encoding: .utf8)
    }
}
