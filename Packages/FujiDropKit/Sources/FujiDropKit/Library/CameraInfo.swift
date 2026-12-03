import Foundation
import ImageIO

/// What the camera recorded about a frame, kept in the keeper's record (`KeeperItem.camera`)
/// so Info can show it without the original, which in a cloud library usually isn't on the
/// device. Read once from the original, when it's kept (or, for keepers from before, the
/// first time the original is on the device).
public struct CameraInfo: Codable, Hashable, Sendable {
    public var make: String?
    public var model: String?
    public var lens: String?
    /// Millimetres.
    public var focalLength: Double?
    /// f-number.
    public var aperture: Double?
    /// Seconds.
    public var exposureTime: Double?
    public var iso: Int?
    /// Exposure compensation, in stops.
    public var exposureBias: Double?
    public var width: Int?
    public var height: Int?
    /// Fujifilm's name for the film simulation set in the camera ("Classic Chrome").
    public var filmSimulation: String?
    /// 100, 200 or 400 (Fujifilm DR).
    public var dynamicRange: Int?
    public var latitude: Double?
    public var longitude: Double?

    public init(make: String? = nil, model: String? = nil, lens: String? = nil, focalLength: Double? = nil,
                aperture: Double? = nil, exposureTime: Double? = nil, iso: Int? = nil, exposureBias: Double? = nil,
                width: Int? = nil, height: Int? = nil, filmSimulation: String? = nil, dynamicRange: Int? = nil,
                latitude: Double? = nil, longitude: Double? = nil) {
        self.make = make
        self.model = model
        self.lens = lens
        self.focalLength = focalLength
        self.aperture = aperture
        self.exposureTime = exposureTime
        self.iso = iso
        self.exposureBias = exposureBias
        self.width = width
        self.height = height
        self.filmSimulation = filmSimulation
        self.dynamicRange = dynamicRange
        self.latitude = latitude
        self.longitude = longitude
    }

    /// Reads a RAF, DNG or JPEG's metadata (and a RAF's Fujifilm maker note). Nil if the file
    /// can't be read or says nothing. Reads only the headers: fast, but blocking.
    public static func read(from url: URL) -> CameraInfo? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return nil }
        let tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let aux = p[kCGImagePropertyExifAuxDictionary] as? [CFString: Any] ?? [:]
        let gps = p[kCGImagePropertyGPSDictionary] as? [CFString: Any] ?? [:]
        func string(_ d: [CFString: Any], _ k: CFString) -> String? {
            (d[k] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        }
        func double(_ d: [CFString: Any], _ k: CFString) -> Double? { (d[k] as? NSNumber)?.doubleValue }
        var info = CameraInfo()
        info.make = string(tiff, kCGImagePropertyTIFFMake)
        info.model = string(tiff, kCGImagePropertyTIFFModel)
        info.lens = string(exif, kCGImagePropertyExifLensModel) ?? string(aux, kCGImagePropertyExifAuxLensModel)
        info.focalLength = double(exif, kCGImagePropertyExifFocalLength)
        info.aperture = double(exif, kCGImagePropertyExifFNumber)
        info.exposureTime = double(exif, kCGImagePropertyExifExposureTime)
        info.iso = ((exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber])?.first)?.intValue
        info.exposureBias = double(exif, kCGImagePropertyExifExposureBiasValue)
        info.width = (p[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue
        info.height = (p[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue
        if let o = (p[kCGImagePropertyOrientation] as? NSNumber)?.intValue, o >= 5 { swap(&info.width, &info.height) }
        if let lat = double(gps, kCGImagePropertyGPSLatitude), let lon = double(gps, kCGImagePropertyGPSLongitude) {
            info.latitude = (gps[kCGImagePropertyGPSLatitudeRef] as? String) == "S" ? -lat : lat
            info.longitude = (gps[kCGImagePropertyGPSLongitudeRef] as? String) == "W" ? -lon : lon
        }
        if url.pathExtension.lowercased() == "raf", let note = FujiMakerNote(raf: url) {
            info.filmSimulation = note.filmSimulation
            info.dynamicRange = note.effectiveDynamicRange
        }
        return info == CameraInfo() ? nil : info
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
