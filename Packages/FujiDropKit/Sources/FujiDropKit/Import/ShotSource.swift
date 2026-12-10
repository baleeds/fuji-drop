import Foundation
import ImageCaptureCore

/// Where a shot's RAW lives: on a camera over USB, or in a file this device can open (a
/// folder in Files or Finder, an SD card reader, iCloud Drive). The culling model reads every
/// shot the same way through here, whatever it came from.
public enum ShotSource {
    case camera(ICCameraFile)
    case file(LocalFiles.File)

    /// The RAW's file name, e.g. DSCF1234.RAF or DSC_0089.NEF.
    public var fileName: String {
        switch self {
        case .camera(let file): return file.name ?? ""
        case .file(let file): return file.url.lastPathComponent
        }
    }

    /// A Fujifilm RAF: the only RAW the LibRaw paths (DNG saves, merges) take, as they're
    /// tuned for X-Trans.
    public var isRAF: Bool { (fileName as NSString).pathExtension.uppercased() == "RAF" }

    /// The JPEG preview embedded in the RAW. A camera read also returns how its time was spent,
    /// for the slow-preview log.
    func previewJPEG(camera: CameraSession) async throws -> (jpeg: Data, read: CameraSession.EmbeddedPreview?) {
        switch self {
        case .camera(let file):
            let preview = try await camera.embeddedPreview(of: file)
            return (preview.jpeg, preview)
        case .file(let file):
            let jpeg = try await Background.decode { Result { try LocalFiles.previewJPEG(of: file) } }.get()
            return (jpeg, nil)
        }
    }

    /// The whole RAW, downloaded or copied into `folder`.
    func download(camera: CameraSession, into folder: URL) async throws -> URL {
        switch self {
        case .camera(let file):
            return try await camera.download(file, to: folder)
        case .file(let file):
            return try await Task.detached(priority: .userInitiated) {
                try LocalFiles.copy(file, into: folder)
            }.value
        }
    }
}
