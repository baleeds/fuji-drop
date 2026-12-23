import Foundation

/// The preview JPEG inside a TIFF-based RAW (Nikon NEF; Sony ARW and Canon CR2 too), and the
/// metadata that JPEG lacks.
///
/// A NEF is a TIFF: IFD0 holds a 160 × 120 thumbnail, the make, model and orientation, and
/// points to the Exif IFD (exposure, capture time) and to SubIFDs. On the D5200 and D7200 the
/// SubIFDs are a full-size 6000 × 4000 JPEG (1–2.5 MB), the raw data, and a 1620 × 1080 JPEG
/// (0.7–0.9 MB), each JPEG located by JPEGInterchangeFormat (0x201) and its length (0x202).
/// The SubIFDs sit about 200 KB into the file, after the MakerNote, so locating a preview
/// takes two small reads before the JPEG itself (`RAWContainers.read`).
///
/// Unlike a RAF's, these JPEGs carry no EXIF, not even the orientation: `preview(from:)`
/// copies it in from the header.
public struct TIFFRAWHeader: RAWContainer, Equatable, Sendable {
    public var make: String
    public var cameraModel: String
    /// EXIF orientation (1 upright … 8), from IFD0.
    public var orientation: Int?
    public var exposureTime: Double?
    public var fNumber: Double?
    public var iso: Int?
    public var exposureBias: Double?
    /// "2026:10:13 18:48:50", as EXIF writes it.
    public var dateTimeOriginal: String?
    /// The JPEGs found, in file order.
    public var previews: [Preview]
    /// Where the Exif MakerNote's bytes are in the file.
    public var makerNote: Range<Int>?

    public struct Preview: Equatable, Sendable {
        public var offset: Int
        public var length: Int
    }

    /// The preview to show: the smallest that's still a real preview, not a thumbnail
    /// (`minimumPreviewBytes`), else the largest. On the D5200/D7200 that's the 1620 px one,
    /// about what a RAF holds (1920 px, 0.8 MB) for the same transfer cost.
    public var preview: Preview? {
        previews.filter { $0.length >= Self.minimumPreviewBytes }.min { $0.length < $1.length }
            ?? previews.max { $0.length < $1.length }
    }

    /// Below this a JPEG is taken for a thumbnail (a 640 px one is about 100 KB).
    static let minimumPreviewBytes = 200_000

    public var jpegOffset: Int { preview?.offset ?? 0 }
    public var jpegLength: Int { preview?.length ?? 0 }

    static func claims(_ head: Data) -> Bool { TIFFReader.isTIFF(head) }

    static func parse(_ window: ByteWindow) throws -> TIFFRAWHeader {
        guard let r = try TIFFReader(tiff: window) else { throw RAWContainers.ReadError.malformed }
        var header = TIFFRAWHeader(make: "", cameraModel: "", previews: [])

        let ifd0 = try r.entries(at: try r.firstIFD())
        header.make = try r.string(ifd0[0x010F]) ?? ""
        header.cameraModel = try r.string(ifd0[0x0110]) ?? ""
        header.orientation = try r.integers(ifd0[0x0112]).first
        if let p = try preview(ifd0, r) { header.previews.append(p) }
        if let p = try jpegStrip(ifd0, r) { header.previews.append(p) }

        if let exifOffset = try r.integers(ifd0[0x8769]).first {
            let exif = try r.entries(at: exifOffset)
            header.exposureTime = try r.rationals(exif[0x829A]).first
            header.fNumber = try r.rationals(exif[0x829D]).first
            header.iso = try r.integers(exif[0x8827]).first
            header.exposureBias = try r.rationals(exif[0x9204]).first
            header.dateTimeOriginal = try r.string(exif[0x9003])
            if let note = exif[0x927C], note.count > 12, note.count < 1 << 20 {
                let start = try r.valueOffset(note)
                header.makerNote = start..<(start + note.count)
            }
        }
        for offset in try r.integers(ifd0[0x014A]) {
            if let p = try preview(try r.entries(at: offset), r) { header.previews.append(p) }
        }
        guard header.preview != nil else { throw RAWContainers.ReadError.noPreview }
        return header
    }

    /// The JPEG an IFD points to, if any.
    static func preview(_ ifd: [Int: TIFFReader.Entry], _ r: TIFFReader) throws -> Preview? {
        guard let offset = try r.integers(ifd[0x0201]).first, let length = try r.integers(ifd[0x0202]).first,
              offset > 0, length > 0 else { return nil }
        return Preview(offset: offset, length: length)
    }

    /// A CR2's preview: IFD0 holds a full-size JPEG as one strip (old-style JPEG compression,
    /// 6, with StripOffsets and StripByteCounts) rather than through JPEGInterchangeFormat.
    static func jpegStrip(_ ifd: [Int: TIFFReader.Entry], _ r: TIFFReader) throws -> Preview? {
        guard try r.integers(ifd[0x0103]).first == 6, let offset = try r.integers(ifd[0x0111]).first,
              let length = try r.integers(ifd[0x0117]).first, offset > 0, length > 0 else { return nil }
        return Preview(offset: offset, length: length)
    }

    func makerNote(_ window: ByteWindow) throws -> Data? {
        guard let makerNote else { return nil }
        return Data(try window.bytes(makerNote.lowerBound, makerNote.count))
    }

    // MARK: The preview

    /// The preview JPEG with the header's orientation, make, model and exposure written into
    /// it as an EXIF block (the image data untouched), so it reads like a RAF's: thumbnails
    /// come out upright and bracket finding (`Exposure`) sees the settings. As is if it isn't a
    /// JPEG or already has EXIF anywhere before its image data. (ImageIO's metadata API would round the exposure values to
    /// whole numbers.)
    public func preview(from jpeg: Data) -> Data {
        let b = [UInt8](jpeg)
        guard b.count >= 4, b[0] == 0xFF, b[1] == 0xD8 else { return jpeg }
        // The segments before the image data: leave EXIF that's there; put ours after a JFIF
        // APP0, which must come first.
        var i = 2, insertAt = 2
        while i + 4 <= b.count, b[i] == 0xFF, b[i + 1] != 0xDA, b[i + 1] != 0xD9 {
            let marker = b[i + 1], length = Int(b[i + 2]) << 8 | Int(b[i + 3])
            guard length >= 2, i + 2 + length <= b.count else { break }
            if marker == 0xE1, length >= 8, Array(b[(i + 4)..<(i + 8)]) == Array("Exif".utf8) { return jpeg }
            if marker == 0xE0, insertAt == i { insertAt = i + 2 + length }
            i += 2 + length
        }
        let exif = exifBlock()
        var out = Data(b[0..<insertAt])
        out.append(contentsOf: [0xFF, 0xE1, UInt8((exif.count + 2) >> 8), UInt8((exif.count + 2) & 0xFF)])
        out.append(exif)
        out.append(contentsOf: b[insertAt...])
        return out
    }

    /// "Exif\0\0" and a little-endian TIFF: IFD0 (make, model, orientation, Exif pointer) and
    /// the Exif IFD (exposure time, f-number, ISO, capture time, exposure bias).
    func exifBlock() -> Data {
        enum Value { case ascii(String), short(Int), long(Int), rational(Double), srational(Double) }
        typealias Entry = (tag: Int, value: Value)
        func ascii(_ s: String) -> Value? { s.isEmpty ? nil : .ascii(s) }
        let exifEntries: [Entry] = [
            exposureTime.map { (0x829A, .rational($0)) }, fNumber.map { (0x829D, .rational($0)) },
            iso.map { (0x8827, .short(min($0, 65535))) }, dateTimeOriginal.flatMap(ascii).map { (0x9003, $0) },
            exposureBias.map { (0x9204, .srational($0)) },
        ].compactMap { $0 }
        var ifd0: [Entry] = [ascii(make).map { (0x010F, $0) }, ascii(cameraModel).map { (0x0110, $0) },
                             orientation.map { (0x0112, .short($0)) }].compactMap { $0 }
        ifd0.append((0x8769, .long(0)))   // patched below

        var tiff = Data([0x49, 0x49, 0x2A, 0x00, 8, 0, 0, 0])
        func le(_ v: Int, _ n: Int) -> Data { Data((0..<n).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) }) }
        /// Six significant places under 1 (1/8000 s), three to 1000, whole above (a bulb
        /// exposure), clamped to what 32 bits hold.
        func fraction(_ v: Double) -> (Int, Int) {
            let den = abs(v) < 1 ? 1_000_000 : abs(v) < 1000 ? 1000 : 1
            return (Int(min(max((v * Double(den)).rounded(), -2_147_483_647), 2_147_483_647)), den)
        }
        /// Writes an IFD at the end of `tiff`, its out-of-line values after it. Returns where
        /// each entry's value field is.
        func write(_ entries: [Entry]) -> [Int: Int] {
            let start = tiff.count
            var extra = Data()
            let extraStart = start + 2 + 12 * entries.count + 4
            var fields: [Int: Int] = [:]
            var ifd = le(entries.count, 2)
            for e in entries.sorted(by: { $0.tag < $1.tag }) {
                ifd.append(le(e.tag, 2))
                fields[e.tag] = start + ifd.count + 6
                switch e.value {
                case .ascii(let s):
                    let bytes = Array(s.utf8) + [0]
                    ifd.append(le(2, 2) + le(bytes.count, 4))
                    if bytes.count <= 4 { ifd.append(Data(bytes + [UInt8](repeating: 0, count: 4 - bytes.count))) } else {
                        ifd.append(le(extraStart + extra.count, 4)); extra.append(contentsOf: bytes)
                        if extra.count % 2 == 1 { extra.append(0) }
                    }
                case .short(let v): ifd.append(le(3, 2) + le(1, 4) + le(v, 2) + le(0, 2))
                case .long(let v): ifd.append(le(4, 2) + le(1, 4) + le(v, 4))
                case .rational(let v), .srational(let v):
                    let signed: Bool = { if case .srational = e.value { return true } else { return false } }()
                    let (n, d) = fraction(signed ? v : max(v, 0))
                    ifd.append(le(signed ? 10 : 5, 2) + le(1, 4) + le(extraStart + extra.count, 4))
                    extra.append(le(n, 4) + le(d, 4))
                }
            }
            ifd.append(le(0, 4))   // no next IFD
            tiff.append(ifd + extra)
            return fields
        }
        let fields = write(ifd0)
        let exifOffset = tiff.count
        _ = write(exifEntries)
        if let field = fields[0x8769] { tiff.replaceSubrange(field..<(field + 4), with: le(exifOffset, 4)) }
        return Data("Exif".utf8) + Data([0, 0]) + tiff
    }
}
