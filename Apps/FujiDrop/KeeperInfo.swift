import CoreLocation
import FujiDropKit
import MapKit
import Photos
import SwiftUI

/// Info for the photo on screen (the viewer's Info): what the camera recorded, where the
/// original is backed up, the file, and where this variant has been exported. Camera details
/// come from the keeper's record, so they show without downloading the original.
struct KeeperInfoSheet: View {
    let keeper: LibraryModel.Keeper
    /// The variant shown (library keepers).
    let variant: UUID?
    @ObservedObject private var appLibrary = AppLibrary.shared
    @Environment(\.dismiss) private var dismiss
    @State private var info: Loaded?

    struct Loaded {
        var item: KeeperItem?
        var variant: Variant?
        var variantCount = 0
        var status: OriginalStatus?
        var asset: AssetDetails?
    }

    struct AssetDetails {
        var width: Int
        var height: Int
        var location: CLLocation?
        var files: [String]
    }

    var body: some View {
        NavigationStack {
            List {
                if let info {
                    header
                    if let item = info.item {
                        if let camera = item.camera { cameraSection(camera) } else { noCamera(info.status) }
                        backupSection(info.status)
                        fileSection(item, variant: info.variant, count: info.variantCount)
                        if let variant = info.variant { exportsSection(variant) }
                    }
                    if let asset = info.asset { photosSection(asset) }
                } else {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
            .navigationTitle("Info")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .task(id: appLibrary.revision) { info = await load() }
        }
    }

    // MARK: Sections

    private var header: some View {
        Section {
            VStack(alignment: .leading, spacing: 2) {
                Text(keeper.name).font(.headline)
                if let date = keeper.date {
                    Text(date.formatted(date: .complete, time: .shortened)).font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder private func cameraSection(_ c: CameraInfo) -> some View {
        Section("Camera") {
            let camera = Self.cameraName(c)
            if !camera.isEmpty { row("Camera", camera) }
            if let lens = c.lens { row("Lens", lens) }
            if let exposure = exposureLine(c) { row("Exposure", exposure) }
            ForEach(c.cameraSettings, id: \.self) { row($0.label, $0.value) }
            if let w = c.width, let h = c.height {
                row("Size", "\(w) × \(h) · \(String(format: "%.1f", Double(w * h) / 1_000_000)) MP")
            }
            if let lat = c.latitude, let lon = c.longitude {
                locationRow(CLLocationCoordinate2D(latitude: lat, longitude: lon))
            }
        }
    }

    /// "Fujifilm X-T1", "Nikon D7200" (EXIF says "NIKON CORPORATION", "NIKON D7200"); a make
    /// the app doesn't know as its file says.
    static func cameraName(_ c: CameraInfo) -> String {
        Cameras.profile(make: c.make, model: c.model).fullName
            ?? [c.make?.capitalized(with: nil), c.model].compactMap { $0 }.joined(separator: " ")
    }

    /// No camera details in the record: read them from the original if it's here, or say how.
    private func noCamera(_ status: OriginalStatus?) -> some View {
        Section("Camera") {
            Text(status == .missing
                 ? "Camera details come from the original, which is missing."
                 : "Camera details are added the next time the original is on this iPhone (when you edit or export it).")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func photosSection(_ a: AssetDetails) -> some View {
        Section("In Photos") {
            row("Size", "\(a.width) × \(a.height)")
            if let location = a.location { locationRow(location.coordinate) }
            ForEach(a.files, id: \.self) { row("File", $0) }
            Text("Move it into the Keepers Library to see its camera details here.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func backupSection(_ status: OriginalStatus?) -> some View {
        Section {
            row("Library", appLibrary.storeKind.title)
            row("Original", originalText(status))
        } header: {
            Text("Backup")
        } footer: {
            Text(backupNote(status))
        }
    }

    private func fileSection(_ item: KeeperItem, variant: Variant?, count: Int) -> some View {
        Section("File") {
            row("Original", item.original.fileName)
            row("Kind", kindText(item.original.kind))
            row("Size", ByteCountFormatter.string(fromByteCount: item.original.size, countStyle: .file))
            if let raw = item.original.keptRAF { row("Source RAW", raw) }
            if let variant { row("Variant", count > 1 ? "\(variant.name) (\(count) in all)" : variant.name) }
        }
    }

    private func exportsSection(_ variant: Variant) -> some View {
        Section("Exports") {
            if variant.exports.isEmpty {
                Text("Not exported yet").foregroundStyle(.secondary)
            }
            ForEach(Array(variant.exports.sorted { $0.date > $1.date }.enumerated()), id: \.offset) { _, record in
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(destinationText(record.destination)) · \(presetText(record.preset))")
                    Text("\(record.date.formatted(date: .abbreviated, time: .shortened)) · \(record.device.name)"
                         + (record.settingsHash == variant.settingsHash ? "" : " · changed since"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: Pieces

    private func row(_ label: String, _ value: String) -> some View {
        LabeledContent(label) {
            Text(value).multilineTextAlignment(.trailing).textSelection(.enabled)
        }
    }

    private func locationRow(_ coordinate: CLLocationCoordinate2D) -> some View {
        Button {
            let item = MKMapItem(location: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude),
                                 address: nil)
            item.name = keeper.name
            item.openInMaps()
        } label: {
            LabeledContent("Location") {
                Text(String(format: "%.4f, %.4f", coordinate.latitude, coordinate.longitude))
            }
        }
        .accessibilityHint("Opens it in Maps")
    }

    private func exposureLine(_ c: CameraInfo) -> String? {
        var parts: [String] = []
        if let f = c.focalLength { parts.append("\(Int(f.rounded())) mm") }
        if let a = c.aperture { parts.append(ExposureText.aperture(a)) }
        if let t = c.exposureTime { parts.append(ExposureText.shutter(t)) }
        if let iso = c.iso { parts.append("ISO \(iso)") }
        if let ev = c.exposureBias, abs(ev) >= 0.15 { parts.append(ExposureText.stops(ev)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func originalText(_ status: OriginalStatus?) -> String {
        let store = appLibrary.storeKind
        switch status {
        case .onDevice? where store == .drive: return "In \(store.placeName) · also on this iPhone"
        case .onDevice?, .inCloud?: return "In \(store.placeName)"
        case let status?: return status.label
        case nil: return "—"
        }
    }

    private func backupNote(_ status: OriginalStatus?) -> String {
        let store = appLibrary.storeKind
        switch status {
        case .waitingToUpload?: return "It's kept safe on this iPhone until \(store.placeName) has it."
        case .missing?: return "Use Find Original… to put it back."
        default:
            return store == .drive
                ? "Edits and export records are in Google Drive too, so every device sees them."
                : "The library folder is on this iPhone and isn't in its iCloud backup."
        }
    }

    private func kindText(_ kind: Original.Kind) -> String {
        switch kind {
        case .raf: return "Fujifilm RAW (RAF)"
        case .nef: return "Nikon RAW (NEF)"
        case .dng: return "DNG"
        case .merged: return "Merged DNG"
        default: return kind.rawValue.uppercased()
        }
    }

    private func destinationText(_ d: Destination) -> String {
        switch d {
        case .photos: return "To Photos"
        case .share: return "Shared"
        case .files: return "To Files"
        case .other(let name): return name
        }
    }

    private func presetText(_ p: ExportPreset) -> String {
        var parts = [p.sizeTitle, p.format.title]
        if p.includeRAW { parts.append("+ RAW") }
        if !p.includeLocation { parts.append("no location") }
        return parts.joined(separator: " ")
    }

    // MARK: Loading

    private func load() async -> Loaded {
        var loaded = Loaded()
        if let asset = keeper.asset {
            let id = asset.localIdentifier
            let files = await Background.decode { PhotoSaver.resources(forAssetID: id).map(\.filename) }
            loaded.asset = AssetDetails(width: asset.pixelWidth, height: asset.pixelHeight, location: asset.location,
                                        files: files)
            return loaded
        }
        guard let library = appLibrary.library else { return loaded }
        loaded.item = await library.item(keeper.id)
        loaded.variant = if let variant { await library.variant(variant, of: keeper.id) } else { await library.mainVariant(of: keeper.id) }
        loaded.variantCount = await library.variants(of: keeper.id).count
        loaded.status = await library.originalStatus(of: keeper.id)
        // An older keeper whose original is here: record its camera details now.
        if loaded.item?.camera == nil, let url = await library.originalURL(of: keeper.id),
           FileManager.default.fileExists(atPath: url.path) {
            loaded.item?.camera = await library.recordCamera(of: keeper.id, from: url)
        }
        return loaded
    }
}
