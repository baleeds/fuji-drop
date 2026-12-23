import Foundation
import ImageIO

/// What the camera recorded about a frame, kept in the photo's record (`LibraryPhotoItem.camera`)
/// so Info can show it without the original, which in a cloud library usually isn't on the
/// device. Read once from the original, when it's kept (or, for photos from before, the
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
    /// The in-camera settings the make's maker note records, labelled (`MakerNotes`): "Film
    /// simulation: Classic Chrome", "Active D-Lighting: Auto".
    public var settings: [CameraSetting]?
    /// Records from before `settings`: a RAF's film simulation ("Classic Chrome"). Read only,
    /// through `cameraSettings`.
    public var filmSimulation: String?
    /// Records from before `settings`: a RAF's DR (100, 200 or 400).
    public var dynamicRange: Int?
    public var latitude: Double?
    public var longitude: Double?

    public init() {}

    /// The settings to show: `settings`, or a record's from before them.
    public var cameraSettings: [CameraSetting] {
        settings ?? Cameras.Fujifilm.settings(film: filmSimulation, dynamicRange: dynamicRange)
    }

    /// Reads a RAW, DNG or JPEG's metadata (and the make's maker note). Nil if the file
    /// can't be read or says nothing. Reads only the headers: fast, but blocking.
    /// The lens's name: EXIF's, else the auxiliary dictionary's; trimmed, nil if empty. Also what
    /// the lens corrections look up (`LensShading`, `LensDistortion`).
    static func lens(exif: [CFString: Any], aux: [CFString: Any]) -> String? {
        func string(_ d: [CFString: Any], _ k: CFString) -> String? {
            (d[k] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        }
        return string(exif, kCGImagePropertyExifLensModel) ?? string(aux, kCGImagePropertyExifAuxLensModel)
    }

    /// `lens(exif:aux:)` from an image's properties (`ImageLoading.properties`).
    static func lens(in properties: [String: Any]) -> String? {
        lens(exif: properties[kCGImagePropertyExifDictionary as String] as? [CFString: Any] ?? [:],
             aux: properties[kCGImagePropertyExifAuxDictionary as String] as? [CFString: Any] ?? [:])
    }

    public static func read(from url: URL) -> CameraInfo? {
        let p = ImageLoading.properties(at: url) as [CFString: Any]
        guard !p.isEmpty else { return nil }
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
        info.lens = lens(exif: exif, aux: aux)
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
        if let notes = Cameras.profile(of: url, properties: p as [String: Any]).makerNotes(of: url), !notes.settings.isEmpty { info.settings = notes.settings }
        return info == CameraInfo() ? nil : info
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
