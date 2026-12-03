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
    @Environment(\.openURL) private var openURL
    @State private var info: Loaded?

    struct Loaded {
        var item: KeeperItem?
        var variant: Variant?
        var variantCount = 0
        var status: OriginalStatus?
        /// Read from the original when it's on this iPhone and the record has none yet.
        var camera: CameraInfo?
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
                    header(info)
                    if let camera = info.camera ?? info.item?.camera { cameraSection(camera) }
                    else if info.item != nil { noCamera(info) }
                    if let asset = info.asset { photosSection(asset) }
                    if info.item != nil {
                        backupSection(info)
                        fileSection(info)
                        exportsSection(info)
                    }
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

    private func header(_ info: Loaded) -> some View {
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
            if let camera = [c.make?.capitalized(with: nil), c.model].compactMap({ $0 }).joined(separator: " ").nilIfEmpty {
                row("Camera", camera)
            }
            if let lens = c.lens { row("Lens", lens) }
            if let exposure = exposureLine(c) { row("Exposure", exposure) }
            if let film = c.filmSimulation { row("Film simulation", film) }
            if let dr = c.dynamicRange { row("Dynamic range", "DR\(dr)") }
            if let w = c.width, let h = c.height {
                row("Size", "\(w) × \(h) · \(String(format: "%.1f", Double(w * h) / 1_000_000)) MP")
            }
            if let lat = c.latitude, let lon = c.longitude {
                locationRow(CLLocationCoordinate2D(latitude: lat, longitude: lon))
            }
        }
    }

    /// No camera details in the record: read them from the original if it's here, or say how.
    @ViewBuilder private func noCamera(_ info: Loaded) -> some View {
        Section("Camera") {
            Text(info.status == .missing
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
            Text("Move it into the Keepers library to see its camera details here.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func backupSection(_ info: Loaded) -> some View {
        Section {
            row("Library", appLibrary.storeKind.title)
            row("Original", originalText(info.status))
        } header: {
            Text("Backup")
        } footer: {
            Text(backupNote(info.status))
        }
    }

    @ViewBuilder private func fileSection(_ info: Loaded) -> some View {
        if let item = info.item {
            Section("File") {
                row("Original", item.original.fileName)
                row("Kind", kindText(item.original.kind))
                row("Size", ByteCountFormatter.string(fromByteCount: item.original.size, countStyle: .file))
                if let raw = item.original.keptRAF { row("Source RAW", raw) }
                if let variant = info.variant {
                    row("Variant", info.variantCount > 1 ? "\(variant.name) (\(info.variantCount) in all)" : variant.name)
                }
            }
        }
    }

    @ViewBuilder private func exportsSection(_ info: Loaded) -> some View {
        if let variant = info.variant {
            Section {
                if variant.exports.isEmpty {
                    Text("Not exported yet").foregroundStyle(.secondary)
                }
                ForEach(Array(variant.exports.sorted { $0.date > $1.date }.enumerated()), id: \.offset) { _, record in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(destinationText(record.destination)) · \(presetText(record.preset))")
                        Text("\(record.date.formatted(date: .abbreviated, time: .shortened)) · \(record.device.name)"
                             + (record.settingsHash == variant.settingsHash ? "" : " · edited since"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Exports")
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
        if let a = c.aperture { parts.append("ƒ/\(a.formatted(.number.precision(.fractionLength(0...1))))") }
        if let t = c.exposureTime {
            parts.append(t >= 1 ? "\(t.formatted(.number.precision(.fractionLength(0...1)))) s" : "1/\(Int((1 / t).rounded())) s")
        }
        if let iso = c.iso { parts.append("ISO \(iso)") }
        if let ev = c.exposureBias, abs(ev) >= 0.05 {
            parts.append("\(ev > 0 ? "+" : "−")\(abs(ev).formatted(.number.precision(.fractionLength(0...1)))) EV")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func originalText(_ status: OriginalStatus?) -> String {
        let store = appLibrary.storeKind == .drive ? "Google Drive" : "the library folder"
        switch status {
        case .onDevice?: return appLibrary.storeKind == .drive ? "In Google Drive · also on this iPhone" : "In the library folder"
        case .inCloud?: return "In \(store)"
        case .waitingToUpload?: return "On this iPhone · waiting to upload"
        case .notArrivedYet?: return "Uploading from another device"
        case .missing?: return "Missing"
        case nil: return "—"
        }
    }

    private func backupNote(_ status: OriginalStatus?) -> String {
        switch status {
        case .waitingToUpload?: return "It's kept safe on this iPhone until \(appLibrary.storeKind == .drive ? "Google Drive" : "the library") has it."
        case .missing?: return "Use Find Original… to put it back."
        default:
            return appLibrary.storeKind == .drive
                ? "Edits and export records are in Google Drive too, so every device sees them."
                : "The library folder is on this iPhone and isn't in its iCloud backup."
        }
    }

    private func kindText(_ kind: Original.Kind) -> String {
        switch kind {
        case .raf: return "Fujifilm RAW (RAF)"
        case .dng: return "DNG"
        case .merged: return "Merged DNG"
        default: return "\(kind)"
        }
    }

    private func destinationText(_ d: Destination) -> String {
        switch d {
        case .photos: return "Photos"
        case .share: return "Shared"
        case .files: return "Files"
        case .other(let name): return name
        }
    }

    private func presetText(_ p: ExportPreset) -> String {
        var parts = [p.longEdge.map { "\($0) px" } ?? "Full size", p.format == .heic ? "HEIC" : "JPEG"]
        if p.includeRAW { parts.append("+ RAW") }
        if !p.includeLocation { parts.append("no location") }
        return parts.joined(separator: " ")
    }

    // MARK: Loading

    private func load() async -> Loaded {
        var loaded = Loaded()
        if let asset = keeper.asset {
            loaded.asset = AssetDetails(width: asset.pixelWidth, height: asset.pixelHeight, location: asset.location,
                                        files: PhotoSaver.resources(forAssetID: asset.localIdentifier).map(\.filename))
            return loaded
        }
        guard let library = appLibrary.library else { return loaded }
        loaded.item = await library.item(keeper.id)
        loaded.variant = if let variant { await library.variant(variant, of: keeper.id) } else { await library.mainVariant(of: keeper.id) }
        loaded.variantCount = await library.variants(of: keeper.id).count
        loaded.status = await library.originalStatus(of: keeper.id)
        // An older keeper whose original is here: read the details now (and record them).
        if loaded.item?.camera == nil, let item = loaded.item, let url = await library.originalURL(of: keeper.id),
           FileManager.default.fileExists(atPath: url.path) {
            loaded.camera = await Background.decode { CameraInfo.read(from: url) }
            appLibrary.fillCamera(item, from: url, in: library)
        }
        return loaded
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
