import Foundation

/// How a camera frame's RAW is saved (Settings › Save RAW as).
public enum SaveFormat: String, Sendable {
    /// The camera's own RAW (a RAF, or a Nikon's NEF), with a JPEG from Apple's RAW engine.
    /// Named for the RAF, which it was first: the stored value stays "raf".
    case raf
    /// A linear DNG from LibRaw (sharper detail, less false colour), with a JPEG from the same decode.
    case dng
    /// A merged frame (always DNG); recorded, never chosen in Settings. Stored as "hdr", its
    /// name before merges also averaged bursts.
    case merged = "hdr"

    public static let key = "saveFormat"
    public static let keepRAFKey = "keepRAF"

    /// The format chosen in Settings: RAF until DNG saves are checked on the phone.
    public static var current: SaveFormat {
        SaveFormat(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .raf
    }

    /// Settings › Also keep RAF files (with DNG saves).
    public static var keepsRAF: Bool { UserDefaults.standard.bool(forKey: keepRAFKey) }
}
