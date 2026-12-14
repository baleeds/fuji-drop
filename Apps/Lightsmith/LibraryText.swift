import LightsmithKit
import Foundation

/// Words for library states, shared by the viewer's marks and Info.
extension OriginalStatus {
    /// Worth a mark on the photo: not yet safe in the store, still on its way, or gone. (Not
    /// downloaded to this iPhone is normal: it downloads when needed.)
    var needsAttention: Bool { self == .waitingToUpload || self == .notArrivedYet || self == .missing }

    var label: String {
        switch self {
        case .onDevice: return "Downloaded"
        case .inCloud: return "Not downloaded"
        case .waitingToUpload: return "Waiting to upload"
        case .notArrivedYet: return "Uploading from another device"
        case .missing: return "Original missing"
        }
    }

    var symbol: String {
        switch self {
        case .onDevice: return "checkmark.circle"
        case .inCloud: return "arrow.down.circle"
        case .waitingToUpload: return "arrow.up.circle"
        case .notArrivedYet: return "clock.arrow.circlepath"
        case .missing: return "exclamationmark.triangle.fill"
        }
    }
}

/// Exposure as photographers write it, shared by Info and the import viewer's brackets.
enum ExposureText {
    /// "1/250 s", "2 s", "2.5 s".
    static func shutter(_ seconds: Double) -> String {
        seconds >= 1 ? "\(seconds.formatted(.number.precision(.fractionLength(0...1)))) s"
            : "1/\(Int((1 / seconds).rounded())) s"
    }

    /// "ƒ/2", "ƒ/5.6".
    static func aperture(_ f: Double) -> String { "ƒ/\(f.formatted(.number.precision(.fractionLength(0...1))))" }

    /// "+⅓ EV", "−1 EV", "+1⅔ EV": stops to the nearest third, as cameras show them.
    static func stops(_ s: Double) -> String {
        let thirds = Int((s * 3).rounded())
        let whole = abs(thirds) / 3, rest = abs(thirds) % 3
        let fraction = rest == 0 ? "" : rest == 1 ? "⅓" : "⅔"
        let number = whole == 0 && !fraction.isEmpty ? fraction : "\(whole)\(fraction)"
        return "\(thirds < 0 ? "−" : "+")\(number) EV"
    }
}

extension ExportPreset.Format {
    var title: String { self == .heic ? "HEIC" : "JPEG" }
}

extension ExportPreset {
    /// "Full size", "2048 px".
    var sizeTitle: String { longEdge.map { "\($0) px" } ?? "Full size" }
}
