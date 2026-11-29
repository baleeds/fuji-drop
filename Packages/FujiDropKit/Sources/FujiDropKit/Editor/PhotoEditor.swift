#if os(iOS)
import Foundation
import Photos
import UniformTypeIdentifiers

/// Edits a saved photo in place as a Photos edit: the RAW (RAF or DNG) stays the original, the
/// rendered HEIC becomes the version Photos shows and shares, and the `EditSettings` ride along
/// as adjustment data so Keepers can reopen the edit. Photos' Revert undoes it.
public enum PhotoEditor {
    /// Fixed (not the bundle ID, which differs per developer account) so edits stay readable.
    public static let formatIdentifier = "fujidrop.keepers.edit"
    public static let formatVersion = "1"

    public enum EditError: LocalizedError {
        case assetMissing
        case noRAW
        case noEditingInput
        public var errorDescription: String? {
            switch self {
            case .assetMissing: return "The photo is no longer in Photos"
            case .noRAW: return "This photo has no RAW file in Photos"
            case .noEditingInput: return "Photos didn't allow editing this photo"
            }
        }
    }

    /// One opened photo: its RAW copied out of Photos, and the previous edit, if Keepers made one.
    public struct Session: @unchecked Sendable {
        public let asset: PHAsset
        public let input: PHContentEditingInput
        public let raw: URL
        public let settings: EditSettings?
        /// Edited in Photos (or another app) since: saving replaces that edit.
        public let hasOtherEdit: Bool
        /// The edit is Keepers' own, but from a newer version this one can't read: saving
        /// replaces it.
        public let hasNewerEdit: Bool
    }

    /// Copies the asset's RAW into `directory` and reads its Keepers edit.
    public static func open(assetID: String, into directory: URL) async throws -> Session {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject else {
            throw EditError.assetMissing
        }
        let resources = PHAssetResource.assetResources(for: asset)
        guard let rawResource = rawResource(in: resources) else { throw EditError.noRAW }

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let raw = directory.appendingPathComponent(rawResource.originalFilename)
        try? FileManager.default.removeItem(at: raw)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        // Independent: copy the RAW and fetch the editing input at the same time.
        async let copied: Void = PHAssetResourceManager.default().writeData(for: rawResource, toFile: raw, options: options)
        async let editing = editingInput(for: asset)
        try await copied
        let (input, ours, keepers) = try await editing
        let settings = ours ? input.adjustmentData.flatMap { EditSettings.decode($0.data) } : nil
        let edited = resources.contains { $0.type == .adjustmentData }
        let unreadable = edited && settings == nil
        return Session(asset: asset, input: input, raw: raw, settings: settings,
                       hasOtherEdit: unreadable && !keepers, hasNewerEdit: unreadable && keepers)
    }

    /// The asset's RAW (the alternate photo saved by Keepers, else any RAW resource).
    public static func rawResource(in resources: [PHAssetResource]) -> PHAssetResource? {
        func isRAW(_ r: PHAssetResource) -> Bool { UTType(r.uniformTypeIdentifier)?.conforms(to: .rawImage) ?? false }
        return resources.first { $0.type == .alternatePhoto && isRAW($0) } ?? resources.first(where: isRAW)
    }

    /// The editing input, whether its edit is ours in this format, and whether it's Keepers'
    /// in any format.
    private static func editingInput(for asset: PHAsset) async throws -> (PHContentEditingInput, Bool, Bool) {
        final class Flag: @unchecked Sendable { var ours = false, keepers = false }
        let flag = Flag()
        let options = PHContentEditingInputRequestOptions()
        options.isNetworkAccessAllowed = true
        options.canHandleAdjustmentData = { data in
            flag.keepers = data.formatIdentifier == formatIdentifier
            let ours = flag.keepers && data.formatVersion == formatVersion
            flag.ours = ours
            return ours
        }
        let input: PHContentEditingInput = try await withCheckedThrowingContinuation { cont in
            asset.requestContentEditingInput(with: options) { input, _ in
                if let input { cont.resume(returning: input) } else { cont.resume(throwing: EditError.noEditingInput) }
            }
        }
        return (input, flag.ours, flag.keepers)
    }

    /// An edit ready to render: write the image to `url` (HEIC if `heic`, else JPEG), then
    /// `commit` it. Split so the caller can render on its own queue.
    public struct PendingEdit: @unchecked Sendable {
        let output: PHContentEditingOutput
        public let url: URL
        /// False when Photos only takes JPEG for this photo.
        public let heic: Bool
    }

    public static func prepare(_ session: Session, settings: EditSettings) throws -> PendingEdit {
        let output = PHContentEditingOutput(contentEditingInput: session.input)
        output.adjustmentData = PHAdjustmentData(formatIdentifier: formatIdentifier, formatVersion: formatVersion,
                                                 data: try settings.encoded())
        let heic = output.supportedRenderedContentTypes.contains(.heic)
        let url = heic ? try output.renderedContentURL(for: .heic) : output.renderedContentURL
        return PendingEdit(output: output, url: url, heic: heic)
    }

    public static func commit(_ session: Session, _ edit: PendingEdit) async throws {
        let asset = session.asset, output = edit.output
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest(for: asset).contentEditingOutput = output
        }
    }

    /// Undoes every edit (Keepers' or Photos'), back to the saved RAW+JPEG.
    public static func revert(_ session: Session) async throws {
        let asset = session.asset
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest(for: asset).revertAssetContentToOriginal()
        }
    }
}
#endif
