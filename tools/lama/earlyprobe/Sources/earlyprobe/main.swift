// earlyprobe decode RAF OUTDIR NAME STOPS MIRED TINT
//   NAME-linear.f16   the decode (scene-linear, extended linear sRGB), raw RGBA half floats, top row first
//   NAME.json         its width and height
//   NAME-render.png   the decode rendered the rest of the way (8-bit sRGB)
//   preview.jpg       the 1500 px picture masks.json is drawn on (once)
// earlyprobe finish RAF NAME-ish.f16 OUT.png STOPS MIRED TINT
//   a decode (e.g. patched) rendered the rest of the way with those settings
// earlyprobe approx RAF IN.f16 OUT.f16 STOPS0 MIRED0 TINT0 STOPS1 MIRED1 TINT1
//   a decode made at the first settings moved to the second (`EditRenderer.approximate`)
//
// Settings: the edit the app opens with (`EditSettings.unedited`), exposure moved STOPS, the
// white balance MIRED mireds from as shot (positive: warmer picture) and TINT from as shot.
// `decode` and `finish` also take LUM COLOR SHARP after TINT: noise reduction and sharpening
// instead of the file's starting ones (`EditSettings.Noise`).
import CoreImage
import Foundation
import LightsmithKit

let ctx = EditRenderer.context
let lin = EditRenderer.linearSRGB
let args = Array(CommandLine.arguments.dropFirst())

func settings(_ source: EditRenderer.Source, _ a: ArraySlice<String>) -> EditSettings {
    let v = a.map { Double($0)! }
    var s = EditSettings.unedited(source)
    s.exposure += v[v.startIndex]
    if v[v.startIndex + 1] != 0 { s.temperature = source.kelvin(miredOffset: v[v.startIndex + 1]) }
    if v[v.startIndex + 2] != 0 { s.tint = source.asShotTint + v[v.startIndex + 2] }
    return s
}

/// `settings`, with the noise reduction given after them, if any.
func settings(_ source: EditRenderer.Source, _ a: ArraySlice<String>, noise rest: ArraySlice<String>) -> EditSettings {
    var s = settings(source, a)
    if rest.count >= 3 {
        let v = rest.prefix(3).map { Double($0)! }
        s.noise = EditSettings.Noise(luminance: v[0], color: v[1], sharpness: v[2])
    }
    return s
}

func write(_ image: CIImage, f16 url: URL) throws -> (Int, Int) {
    let e = image.extent.integral
    let (w, h) = (Int(e.width), Int(e.height))
    var data = Data(count: w * h * 8)
    data.withUnsafeMutableBytes { p in
        ctx.render(image, toBitmap: p.baseAddress!, rowBytes: w * 8, bounds: e, format: .RGBAh, colorSpace: lin)
    }
    try data.write(to: url)
    return (w, h)
}

func read(f16 url: URL) throws -> CIImage {
    let json = url.deletingLastPathComponent().appendingPathComponent(
        url.lastPathComponent.replacingOccurrences(of: ".f16", with: ".json"))
    let size = try JSONSerialization.jsonObject(with: Data(contentsOf: json)) as! [String: Int]
    let (w, h) = (size["width"]!, size["height"]!)
    let data = try Data(contentsOf: url)
    return CIImage(bitmapData: data, bytesPerRow: w * 8, size: CGSize(width: w, height: h), format: .RGBAh, colorSpace: lin)
}

func writeSize(_ w: Int, _ h: Int, beside url: URL) throws {
    let json = url.deletingLastPathComponent().appendingPathComponent(
        url.lastPathComponent.replacingOccurrences(of: ".f16", with: ".json"))
    try JSONSerialization.data(withJSONObject: ["width": w, "height": h]).write(to: json)
}

func png(_ image: CIImage, _ url: URL) throws {
    let e = image.extent
    try ctx.writePNGRepresentation(of: image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)),
                                   to: url, format: .RGBA8, colorSpace: SRGB.space)
}

let t0 = Date()
switch args.first {
case "decode":
    let source = try EditRenderer.Source(url: URL(fileURLWithPath: args[1]))
    let out = URL(fileURLWithPath: args[2]), name = args[3]
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let s = settings(source, args[4...6], noise: args[7...])
    let decoded = try EditRenderer.decode(source, settings: s)
    let f16 = out.appendingPathComponent("\(name)-linear.f16")
    let (w, h) = try write(decoded, f16: f16)
    try writeSize(w, h, beside: f16)
    // Rendered from the file just written, so the round trip is what's checked.
    try png(EditRenderer.render(source, decoded: try read(f16: f16), settings: s), out.appendingPathComponent("\(name)-render.png"))
    let direct = out.appendingPathComponent("\(name)-direct.png")
    try png(EditRenderer.render(source, settings: s), direct)
    let preview = out.appendingPathComponent("preview.jpg")
    if !FileManager.default.fileExists(atPath: preview.path) {
        let reading = PhotoReading(source, baseExposure: s.baseExposure)
        try ctx.writeJPEGRepresentation(of: CIImage(cgImage: try reading.picture), to: preview, colorSpace: SRGB.space)
    }
    print("decode \(name) noise \(String(describing: s.noise)) \(w)×\(h) extent \(decoded.extent) T \(Int(s.temperature ?? source.asShotTemperature)) tint \(s.tint ?? source.asShotTint) exposure \(s.baseExposure + s.exposure)")
case "finish":
    let source = try EditRenderer.Source(url: URL(fileURLWithPath: args[1]))
    let s = settings(source, args[4...6], noise: args[7...])
    try png(EditRenderer.render(source, decoded: try read(f16: URL(fileURLWithPath: args[2])), settings: s), URL(fileURLWithPath: args[3]))
case "approx":
    let source = try EditRenderer.Source(url: URL(fileURLWithPath: args[1]))
    let (s0, s1) = (settings(source, args[4...6]), settings(source, args[7...9]))
    let moved = EditRenderer.approximate(try read(f16: URL(fileURLWithPath: args[2])), decodedWith: s0, as: s1, source: source)
    let outURL = URL(fileURLWithPath: args[3])
    let (w, h) = try write(moved, f16: outURL)
    try writeSize(w, h, beside: outURL)
default:
    print("usage: see the top of main.swift"); exit(2)
}
print(String(format: "%@ in %.1f s", args.first ?? "", Date().timeIntervalSince(t0)))
