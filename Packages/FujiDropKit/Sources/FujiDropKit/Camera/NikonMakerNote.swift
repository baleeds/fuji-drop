import Foundation

/// Nikon MakerNote fields, read from a NEF's Exif IFD: the settings that shaped the camera's
/// own JPEG, shown in Info (`Cameras.nikon`'s maker notes). The app's rendering doesn't use
/// them: Picture Control is a look and Active D-Lighting the camera's own tone curve, neither
/// in the RAW data.
///
/// Layout: "Nikon\0", a 2-byte version and 2 bytes of padding, then a whole TIFF (byte order,
/// 42, IFD offset) whose offsets count from its own start. Tags follow ExifTool's Nikon table;
/// both used here are unencrypted.
public struct NikonMakerNote: Equatable, Sendable {
    /// "STANDARD", "NEUTRAL", or a custom Picture Control's name, as the camera wrote it.
    public var pictureControl: String?
    /// The Active D-Lighting code (0 Off … 0xFFFF Auto).
    public var activeDLighting: Int?

    public enum Tag {
        public static let activeDLighting: UInt16 = 0x0022
        public static let pictureControlData: UInt16 = 0x0023
    }

    /// Parses the MakerNote bytes (starting with "Nikon\0").
    public init?(makerNote data: Data) {
        let b = [UInt8](data)
        guard b.count > 18, Array(b[0..<6]) == Array("Nikon\0".utf8) else { return nil }
        let t = Array(b[10...])
        guard let reader = TIFFReader(tiff: t), let ifd = reader.u32(4), let entries = reader.entries(at: Int(ifd)) else { return nil }
        for entry in entries {
            switch entry.tag {
            case Tag.activeDLighting:
                if case .ints(let v) = reader.value(of: entry) { activeDLighting = v.first }
            case Tag.pictureControlData:
                guard let range = reader.dataRange(of: entry) else { continue }
                pictureControl = Self.pictureControlName(Array(t[range]))
            default:
                continue
            }
        }
    }

    /// The name in PictureControlData: after a 4-character version ("0100", "0200"), a
    /// 20-byte name; version 3 ("0300", newer bodies) puts it 4 bytes later.
    static func pictureControlName(_ b: [UInt8]) -> String? {
        guard b.count >= 4 else { return nil }
        let version = String(decoding: b[0..<4], as: UTF8.self)
        let start = version.hasPrefix("03") ? 8 : 4
        guard b.count >= start + 20 else { return nil }
        let name = String(decoding: b[start..<(start + 20)].prefix { $0 != 0 }, as: UTF8.self)
            .trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    /// "Standard", "Monochrome": Nikon's own Picture Controls as its menus name them; a custom
    /// one as the photographer named it.
    public var pictureControlDisplayName: String? {
        guard let pictureControl else { return nil }
        return Self.pictureControls[pictureControl] ?? pictureControl
    }

    static let pictureControls: [String: String] = [
        "STANDARD": "Standard", "NEUTRAL": "Neutral", "VIVID": "Vivid", "MONOCHROME": "Monochrome",
        "PORTRAIT": "Portrait", "LANDSCAPE": "Landscape", "FLAT": "Flat", "AUTO": "Auto",
    ]

    /// "Auto", "Off", "Extra High 2", as Nikon's menus name it.
    public var activeDLightingName: String? {
        activeDLighting.flatMap { Self.activeDLightings[$0] }
    }

    static let activeDLightings: [Int: String] = [
        0: "Off", 1: "Low", 3: "Normal", 5: "High", 7: "Extra High",
        8: "Extra High 1", 9: "Extra High 2", 10: "Extra High 3", 11: "Extra High 4", 0xFFFF: "Auto",
    ]
}
