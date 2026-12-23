import ImageIO
import XCTest
@testable import LightsmithKit

/// `TIFFRAWHeader` on a NEF-shaped TIFF built here (IFD0, Exif IFD, SubIFDs past the first
/// read), and on the sample NEFs in samples/ when they're there.
final class TIFFRAWHeaderTests: XCTestCase {
    /// A little- or big-endian TIFF laid out as a D7200 NEF is: IFD0 at 8 with make, model,
    /// orientation, an Exif IFD near the start, and three SubIFDs 200 KB in (a 2 MB JPEG, the
    /// raw data, a 700 KB JPEG).
    static func nef(little: Bool = true, orientation: Int = 8) -> Data {
        var b = [UInt8](repeating: 0, count: 220_000)
        func put16(_ v: Int, _ o: Int) {
            let x = [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF)]
            b[o..<(o + 2)] = ArraySlice(little ? x : x.reversed())
        }
        func put32(_ v: Int, _ o: Int) {
            let x = [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 24 & 0xFF)]
            b[o..<(o + 4)] = ArraySlice(little ? x : x.reversed())
        }
        func ifd(_ at: Int, _ entries: [(tag: Int, type: Int, count: Int, value: Int)]) {
            put16(entries.count, at)
            for (i, e) in entries.enumerated() {
                let p = at + 2 + 12 * i
                put16(e.tag, p); put16(e.type, p + 2); put32(e.count, p + 4)
                if e.type == 3 && e.count == 1 { put16(e.value, p + 8) } else { put32(e.value, p + 8) }
            }
        }
        func ascii(_ s: String, _ o: Int) { b[o..<(o + s.utf8.count)] = ArraySlice(Array(s.utf8)) }
        b[0..<4] = little ? [0x49, 0x49, 0x2A, 0x00] : [0x4D, 0x4D, 0x00, 0x2A]
        put32(8, 4)
        ascii("NIKON CORPORATION", 1000); ascii("NIKON D7200", 1100)
        put32(200_000, 1200); put32(200_120, 1204); put32(200_240, 1208)   // SubIFD offsets
        ifd(8, [(0x010F, 2, 18, 1000), (0x0110, 2, 12, 1100), (0x0112, 3, 1, orientation),
                (0x014A, 4, 3, 1200), (0x8769, 4, 1, 2000)])
        // Exif: 1/100 s, f/2.5, ISO 100, −2/3 EV, a capture time.
        put32(10, 1300); put32(1000, 1304); put32(25, 1308); put32(10, 1312)
        put32(-4 & 0xFFFF_FFFF, 1316); put32(6, 1320)
        ascii("2025:01:03 16:15:37", 1400)
        ifd(2000, [(0x829A, 5, 1, 1300), (0x829D, 5, 1, 1308), (0x8827, 3, 1, 100),
                   (0x9003, 2, 20, 1400), (0x9204, 10, 1, 1316)])
        ifd(200_000, [(0x0103, 3, 1, 6), (0x0201, 4, 1, 1_000_000), (0x0202, 4, 1, 2_000_000)])
        ifd(200_120, [(0x0103, 3, 1, 34713), (0x0111, 4, 1, 3_000_000), (0x0117, 4, 1, 20_000_000)])
        ifd(200_240, [(0x0103, 3, 1, 6), (0x0201, 4, 1, 300_000), (0x0202, 4, 1, 700_000)])
        return Data(b)
    }

    /// Reads from `data` as a camera would, counting the reads.
    private func read(_ data: Data) throws -> (TIFFRAWHeader, reads: Int) {
        var reads = 0
        let head = data.prefix(RAWContainers.readLength)
        let header = try RAWContainers.read(head: head) { offset, length in
            reads += 1
            return data.subdata(in: min(offset, data.count)..<min(offset + length, data.count))
        }
        return (try XCTUnwrap(header as? TIFFRAWHeader), reads)
    }

    func testFindsPreviewsAndMetadata() throws {
        for little in [true, false] {
            let (h, reads) = try read(Self.nef(little: little))
            XCTAssertEqual(h.make, "NIKON CORPORATION")
            XCTAssertEqual(h.cameraModel, "NIKON D7200")
            XCTAssertEqual(h.orientation, 8)
            XCTAssertEqual(h.exposureTime ?? 0, 0.01, accuracy: 1e-9)
            XCTAssertEqual(h.fNumber ?? 0, 2.5, accuracy: 1e-9)
            XCTAssertEqual(h.iso, 100)
            XCTAssertEqual(h.exposureBias ?? 0, -2.0 / 3, accuracy: 1e-9)
            XCTAssertEqual(h.dateTimeOriginal, "2025:01:03 16:15:37")
            XCTAssertEqual(h.previews, [.init(offset: 1_000_000, length: 2_000_000), .init(offset: 300_000, length: 700_000)])
            // IFD0 and Exif in one read past the 256-byte head, the SubIFDs in another.
            XCTAssertEqual(reads, 2, little ? "II" : "MM")
        }
    }

    /// The smaller preview, about a RAF's size, rather than the full-size one.
    func testPicksTheSmallerRealPreview() {
        var h = TIFFRAWHeader(make: "", cameraModel: "", previews: [
            .init(offset: 1, length: 2_000_000), .init(offset: 2, length: 700_000), .init(offset: 3, length: 100_000)])
        XCTAssertEqual(h.preview?.offset, 2)
        h.previews = [.init(offset: 3, length: 100_000), .init(offset: 4, length: 90_000)]
        XCTAssertEqual(h.preview?.offset, 3, "only thumbnails: the largest")
    }

    /// A bulb exposure and a long APP0 before existing EXIF.
    func testLongExposureAndExistingEXIFBehindLongAPP0() throws {
        var h = TIFFRAWHeader(make: "NIKON CORPORATION", cameraModel: "NIKON D7200", previews: [])
        h.exposureTime = 7200
        h.iso = 100
        let jpeg = try XCTUnwrap(Self.jpeg(width: 20, height: 20))
        let out = h.preview(from: jpeg)
        let p = try XCTUnwrap(CGImageSourceCreateWithData(out as CFData, nil)
            .flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [String: Any] })
        XCTAssertEqual(Exposure(properties: p)?.time ?? 0, 7200, accuracy: 1e-6)

        // EXIF after a 200-byte APP0: found, so nothing is added.
        var b = [UInt8](out)
        let app0 = [UInt8]([0xFF, 0xE0, 0x00, 0xCA]) + Array("JFIF".utf8) + [UInt8](repeating: 0, count: 0xCA - 6)
        b.insert(contentsOf: app0, at: 2)
        XCTAssertEqual(h.preview(from: Data(b)), Data(b))
    }

    func testRejectsWhatIsntATIFFRAW() {
        XCTAssertThrowsError(try RAWContainers.read(head: Data(repeating: 0x41, count: 256)) { _, _ in Data() })
        var noPreview = Self.nef()
        noPreview[200_000..<200_400] = Data(repeating: 0, count: 400)
        XCTAssertThrowsError(try read(noPreview))
    }

    /// An empty SubIFD, or a tag of a type the reader doesn't know, is skipped, not fatal.
    func testToleratesEmptyIFDsAndOddTypes() throws {
        var data = Self.nef()
        data[200_000] = 0; data[200_001] = 0   // the first SubIFD (the full-size JPEG): no entries
        let (h, _) = try read(data)
        XCTAssertEqual(h.preview, .init(offset: 300_000, length: 700_000))
    }

    func testCutShortThrowsTruncated() {
        let data = Self.nef().prefix(150_000)   // the SubIFDs are at 200 000
        XCTAssertThrowsError(try read(data)) { error in
            guard case RAWContainers.ReadError.truncated = error else { return XCTFail("\(error)") }
        }
    }

    func testRegistryTellsRAFFromTIFF() throws {
        let (header, _) = try read(Self.nef())   // read through the registry: a TIFFRAWHeader
        XCTAssertEqual(header.cameraModel, "NIKON D7200")
        XCTAssertEqual(header.jpegOffset, 300_000)
        XCTAssertEqual(header.jpegLength, 700_000)
    }

    /// The preview gets the header's metadata without being re-encoded.
    func testPreviewCarriesOrientationAndExposure() throws {
        let jpeg = try XCTUnwrap(Self.jpeg(width: 60, height: 40))
        XCTAssertNil(CGImageSourceCreateWithData(jpeg as CFData, nil)
            .flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [String: Any] }?[kCGImagePropertyExifDictionary as String])
        let (h, _) = try read(Self.nef())
        let out = h.preview(from: jpeg)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(out as CFData, nil))
        let p = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
        XCTAssertEqual(p[kCGImagePropertyOrientation as String] as? Int, 8)
        let exposure = try XCTUnwrap(Exposure(properties: p))
        XCTAssertEqual(exposure.time, 0.01, accuracy: 1e-6)
        XCTAssertEqual(exposure.iso, 100)
        XCTAssertEqual(exposure.fNumber, 2.5, accuracy: 1e-6)
        XCTAssertEqual(exposure.bias, -2.0 / 3, accuracy: 1e-3)
        XCTAssertNotNil(exposure.date)
        let upright = try XCTUnwrap(ImageLoading.thumbnail(of: out))
        XCTAssertEqual([upright.width, upright.height], [40, 60], "turned by its orientation")
        XCTAssertEqual(Self.withoutAPP1(out), jpeg, "only the EXIF block added")
        XCTAssertEqual(Array(out[2..<4]), [0xFF, 0xE0], "after JFIF's APP0, which comes first")
        XCTAssertEqual(h.preview(from: out), out, "EXIF already there: left alone")
    }

    // MARK: The sample NEFs

    /// samples/*.NEF (D5200 and D7200), when they're there: the 1620 px preview, upright, with
    /// the exposure brackets are found by.
    /// A CR2 keeps its preview as IFD0's one JPEG strip (compression 6), with a small
    /// JPEGInterchangeFormat thumbnail in IFD1 that isn't read.
    func testCR2PreviewIsIFD0sJPEGStrip() throws {
        var b = [UInt8](repeating: 0, count: 4000)
        func put16(_ v: Int, _ o: Int) { b[o] = UInt8(v & 0xFF); b[o + 1] = UInt8(v >> 8 & 0xFF) }
        func put32(_ v: Int, _ o: Int) { for i in 0..<4 { b[o + i] = UInt8(v >> (8 * i) & 0xFF) } }
        func ascii(_ s: String, _ o: Int) { b[o..<(o + s.utf8.count)] = ArraySlice(Array(s.utf8)) }
        b[0..<4] = [0x49, 0x49, 0x2A, 0x00]
        put32(16, 4)
        b[8..<12] = [0x43, 0x52, 0x02, 0x00]   // "CR", version 2
        ascii("Canon", 1000); ascii("Canon EOS 5D Mark III", 1100)
        let entries: [(tag: Int, type: Int, count: Int, value: Int)] = [
            (0x0103, 3, 1, 6), (0x010F, 2, 6, 1000), (0x0110, 2, 22, 1100), (0x0111, 4, 1, 90_000),
            (0x0112, 3, 1, 1), (0x0117, 4, 1, 2_500_000),
        ]
        put16(entries.count, 16)
        for (i, e) in entries.enumerated() {
            let p = 18 + 12 * i
            put16(e.tag, p); put16(e.type, p + 2); put32(e.count, p + 4)
            if e.type == 3 { put16(e.value, p + 8) } else { put32(e.value, p + 8) }
        }
        let (header, _) = try read(Data(b))
        XCTAssertEqual(header.make, "Canon")
        XCTAssertEqual(header.cameraModel, "Canon EOS 5D Mark III")
        XCTAssertEqual(header.jpegOffset, 90_000)
        XCTAssertEqual(header.jpegLength, 2_500_000)
    }

    func testSampleNEFs() throws {
        let urls = FilmPathProbeTests.rafs(in: "samples", extensions: ["NEF"])
        guard !urls.isEmpty else { throw XCTSkip("No NEFs in samples/.") }
        for url in urls {
            let name = url.lastPathComponent
            let jpeg = try LocalFiles.embeddedPreview(of: url)
            let source = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil), name)
            let p = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any], name)
            XCTAssertEqual(Set([p[kCGImagePropertyPixelWidth as String] as? Int, p[kCGImagePropertyPixelHeight as String] as? Int]),
                           [1620, 1080], name)
            let model = (p[kCGImagePropertyTIFFDictionary as String] as? [String: Any])?[kCGImagePropertyTIFFModel as String] as? String
            XCTAssertTrue(["NIKON D5200", "NIKON D7200"].contains(model ?? ""), "\(name): \(model ?? "no model")")
            // The same orientation and settings the NEF itself reports through ImageIO.
            let raw = ImageLoading.properties(at: url)
            XCTAssertEqual(p[kCGImagePropertyOrientation as String] as? Int, raw[kCGImagePropertyOrientation as String] as? Int, name)
            XCTAssertEqual(Exposure(properties: p), Exposure(properties: raw), name)
            XCTAssertNotNil(ImageLoading.embeddedJPEG(inRAW: url, maxPixelSize: 256), name)
        }
    }

    private static func jpeg(width: Int, height: Int) -> Data? {
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        ctx.setFillColor(red: 0.8, green: 0.3, blue: 0.1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        guard let image = ctx.makeImage() else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return withoutAPP1(data as Data)
    }

    /// The JPEG without its APP1 (EXIF) segments, as a NEF's previews are.
    static func withoutAPP1(_ jpeg: Data) -> Data {
        let b = [UInt8](jpeg)
        var out: [UInt8] = [0xFF, 0xD8], i = 2
        while i + 4 <= b.count, b[i] == 0xFF, b[i + 1] != 0xDA {
            let length = Int(b[i + 2]) << 8 | Int(b[i + 3])
            if b[i + 1] != 0xE1 { out += b[i..<(i + 2 + length)] }
            i += 2 + length
        }
        return Data(out + b[i...])
    }
}

private extension ImageLoading {
    /// Decodes JPEG data upright, as the app's thumbnails are.
    static func thumbnail(of data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 100]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
