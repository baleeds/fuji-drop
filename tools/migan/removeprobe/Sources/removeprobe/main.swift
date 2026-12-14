// removeprobe render RAF OUTDIR
//   What the remove test needs from a RAF, as the app opens it (`EditSettings.unedited`):
//   full.png      the full-resolution render, 8-bit sRGB
//   preview.jpg   the 1500 px picture the app's masks are measured on
//   accessories.png  the face models' accessories mask at the preview's size, when there are faces
import CoreImage
import Foundation
import LightsmithKit

let args = CommandLine.arguments
guard args.count >= 4, args[1] == "render" else {
    print("usage: removeprobe render RAF OUTDIR")
    exit(2)
}
let url = URL(fileURLWithPath: args[2])
let out = URL(fileURLWithPath: args[3])
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
let ctx = EditRenderer.context
let gray = CGColorSpace(name: CGColorSpace.linearGray)!

let t0 = Date()
let source = try EditRenderer.Source(url: url)
let opened = EditSettings.unedited(source)

let full = try EditRenderer.render(source, settings: opened)
let fe = full.extent
try ctx.writePNGRepresentation(of: full.transformed(by: CGAffineTransform(translationX: -fe.minX, y: -fe.minY)),
                               to: out.appendingPathComponent("full.png"), format: .RGBA8, colorSpace: SRGB.space)
print("full \(Int(fe.width))×\(Int(fe.height))")

let reading = PhotoReading(source, baseExposure: opened.baseExposure)
let picture = CIImage(cgImage: try reading.picture)
try ctx.writeJPEGRepresentation(of: picture, to: out.appendingPathComponent("preview.jpg"), colorSpace: SRGB.space)
print("preview \(Int(picture.extent.width))×\(Int(picture.extent.height))")

let masks = try EditMasks.measure(source, baseExposure: opened.baseExposure)
if let acc = masks.faces?.mask(.accessories) {
    let m = acc.composited(over: CIImage(color: .black)).cropped(to: picture.extent)
    try ctx.writePNGRepresentation(of: m, to: out.appendingPathComponent("accessories.png"), format: .L8, colorSpace: gray)
    print("accessories: \(masks.faces!.faces.count) face(s)")
} else {
    print("accessories: none (faces: \(masks.faces?.faces.count ?? 0))")
}
print(String(format: "done in %.1f s", Date().timeIntervalSince(t0)))
