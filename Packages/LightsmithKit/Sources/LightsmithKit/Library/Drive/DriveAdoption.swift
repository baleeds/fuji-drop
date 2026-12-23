import Foundation
import ImageIO
import os

/// Brings RAWs already in the owner's Google Drive into the library without downloading or
/// uploading them (docs/DRIVE-ADOPT-PLAN.md): each is moved into `Originals/` (a metadata
/// change), its embedded preview is read with ranged downloads, and its record file and shared
/// preview are written, as a keep's would be.
///
/// Two clients: `mover`, signed in with full Drive access, which can see the owner's own files,
/// moves them and reads their previews; the store's own (`drive.file`) writes the records and
/// previews, so every device can read them.
///
/// Keeps no state of its own: a run stopped part way is finished by scanning again
/// (`Scan.resumable`). Sync the library (`DriveStore.changes()`) before `scan`, so names and
/// what's already kept are current; sync again after `run`.
public struct DriveAdoption: Sendable {
    public let mover: DriveClient
    public let store: DriveStore
    /// The device the records are stamped with (the library's).
    public let device: DeviceID
    /// Photos worked on at once.
    public var inFlight = 6
    public var now: @Sendable () -> Date = { Date() }

    static let log = Logger(subsystem: "LightsmithKit", category: "DriveAdoption")

    /// The extensions brought in (upper case): the RAWs the app reads.
    public static let rawExtensions = LocalFiles.rawExtensions
    /// The variant every photo starts with, as a keep's.
    public static let variantName = "Original"

    public init(mover: DriveClient, store: DriveStore, device: DeviceID) {
        self.mover = mover
        self.store = store
        self.device = device
    }

    // MARK: Scanning

    /// A RAW found in the archive.
    public struct Found: Sendable, Equatable {
        public var file: DriveFile
        /// The folders it's in, below the one scanned ("2019/Iceland").
        public var folder: String
        public var size: Int64 { file.size ?? 0 }
        /// Name and size, as devices match frames (`Shot.fileIdentity`).
        public var identity: String {
            let base = (file.name as NSString).deletingPathExtension
            return "\(base)-\(size)"
        }
    }

    public struct Scan: Sendable {
        /// RAWs to bring in, folder by folder.
        public var toAdopt: [Found] = []
        /// Moved into `Originals/` on an earlier run that stopped before their record was written.
        public var resumable: [DriveFile] = []
        /// RAWs already in the library (the same name and size), left where they are.
        public var alreadyInLibrary: [Found] = []
        /// Second copies of a RAW found earlier in the scan (the same name and size), left where
        /// they are.
        public var duplicates: [Found] = []
        /// What isn't brought in, by extension ("JPG": 12000), left where it is.
        public var leftOut: [String: Int] = [:]
        public var folders = 0

        public init() {}

        /// RAWs to bring in by extension: how many and their bytes.
        public var byExtension: [String: (count: Int, bytes: Int64)] {
            toAdopt.reduce(into: [:]) { out, found in
                let ext = (found.file.name as NSString).pathExtension.uppercased()
                out[ext, default: (0, 0)].count += 1
                out[ext, default: (0, 0)].bytes += found.size
            }
        }

        public var bytes: Int64 { toAdopt.reduce(0) { $0 + $1.size } }
        public var total: Int { toAdopt.count + resumable.count }
    }

    /// Everything under `folder` (a Drive folder ID), and what an earlier run left half done.
    /// `progress` gets the folders looked at so far.
    public func scan(folder root: String, progress: @Sendable (Int) -> Void = { _ in }) async throws -> Scan {
        let (library, originals) = try await store.adoptionFolders()
        var scan = Scan()
        let kept = await store.fileIdentities()
        var seen = Set<String>()

        // Moved on an earlier run: never found again in the archive; those without a record
        // are finished first.
        let moved = try await mover.list(DriveQuery().inParent(originals).property(DriveStore.adoptedProperty, "1").notTrashed())
        for file in moved.sorted(by: { $0.name < $1.name }) {
            guard let key = file.appProperties["key"] else { continue }
            seen.insert(CullingModel.Shot.fileIdentity(key))
            if await store.hasPhoto(key) == false { scan.resumable.append(file) }
        }

        // Breadth first, each folder's files by name, so photos come in folder by folder.
        var queue: [(id: String, path: String)] = [(root, "")]
        while !queue.isEmpty {
            try Task.checkCancellation()
            let (id, path) = queue.removeFirst()
            // The library itself, if the owner pointed at a folder that holds it.
            guard id != library else { continue }
            scan.folders += 1
            progress(scan.folders)
            let children = try await mover.list(DriveQuery().inParent(id).notTrashed())
            for child in children.sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) {
                if child.isFolder {
                    queue.append((child.id, path.isEmpty ? child.name : "\(path)/\(child.name)"))
                    continue
                }
                let ext = (child.name as NSString).pathExtension.uppercased()
                guard Self.rawExtensions.contains(ext), (child.size ?? 0) > 0 else {
                    scan.leftOut[ext.isEmpty ? "(none)" : ext, default: 0] += 1
                    continue
                }
                let found = Found(file: child, folder: path)
                if kept.contains(found.identity) {
                    scan.alreadyInLibrary.append(found)
                } else if !seen.insert(found.identity).inserted {
                    scan.duplicates.append(found)
                } else {
                    scan.toAdopt.append(found)
                }
            }
        }
        return scan
    }

    // MARK: Running

    public enum AdoptionError: LocalizedError, Equatable {
        /// Step 0 failed: the library's own sign-in can't read an original once moved.
        case originalsNotVisible(String)

        public var errorDescription: String? {
            switch self {
            case .originalsNotVisible(let name):
                return "\(name) was brought in, but Lightsmith's usual Google Drive access can't read it once moved. "
                    + "Stopped before the rest (docs/DRIVE-ADOPT-PLAN.md, step 0)."
            }
        }
    }

    public struct Progress: Sendable, Equatable {
        public var done = 0
        public var failed = 0
        public var total = 0
        /// The file being worked on last.
        public var current: String?

        public init(done: Int = 0, failed: Int = 0, total: Int = 0, current: String? = nil) {
            self.done = done
            self.failed = failed
            self.total = total
            self.current = current
        }
    }

    public struct Report: Sendable {
        /// Original file name → the name it has in the library, for every photo brought in.
        public var adopted: [(from: String, to: String)] = []
        public var failed: [(name: String, reason: String)] = []
        /// Brought in with Drive's thumbnail as their preview (no embedded one read here: CR3).
        public var driveThumbnails: [String] = []
        /// Brought in with no preview at all: rendered from the original later.
        public var noPreview: [String] = []
        public var renamed: [(from: String, to: String)] { adopted.filter { $0.from != $0.to } }

        public init() {}
    }

    /// One photo's outcome.
    enum Outcome: Sendable {
        case adopted(from: String, to: String, preview: PreviewSource)
        case failed(name: String, reason: String)
    }

    enum PreviewSource: Sendable { case embedded, drive, none }

    /// Brings in everything `scan` found: the half-done ones first, then one photo alone and
    /// the check that the library can read it (step 0), then the rest, `inFlight` at a time.
    /// Cancelling stops between photos; scanning again finds the rest.
    public func run(_ scan: Scan, progress: @escaping @Sendable (Progress) -> Void = { _ in }) async throws -> Report {
        var jobs: [Job] = scan.resumable.map { .resume($0) } + scan.toAdopt.map { .move($0) }
        var report = Report()
        var state = Progress(total: jobs.count)
        progress(state)
        func take(_ outcome: Outcome) {
            switch outcome {
            case .adopted(let from, let to, let preview):
                report.adopted.append((from, to))
                state.done += 1
                state.current = to
                if preview == .drive { report.driveThumbnails.append(to) }
                if preview == .none { report.noPreview.append(to) }
            case .failed(let name, let reason):
                report.failed.append((name, reason))
                state.failed += 1
                state.current = name
                Self.log.error("Not brought in: \(name, privacy: .public): \(reason, privacy: .public)")
            }
            progress(state)
        }

        // Step 0, on the first photo that moves: can the library's own sign-in read it?
        if let first = jobs.firstIndex(where: { if case .move = $0 { return true }; return false }) {
            let job = jobs.remove(at: first)
            let outcome = await adopt(job)
            take(outcome)
            // A move keeps the file's ID.
            if case .adopted(_, let to, _) = outcome, try await store.canRead(job.file.id) == false {
                throw AdoptionError.originalsNotVisible(to)
            }
        }

        var next = jobs.makeIterator()
        try await withThrowingTaskGroup(of: Outcome.self) { group in
            for _ in 0..<max(1, inFlight) {
                guard let job = next.next() else { break }
                group.addTask { await self.adopt(job) }
            }
            while let outcome = try await group.next() {
                take(outcome)
                try Task.checkCancellation()
                if let job = next.next() { group.addTask { await self.adopt(job) } }
            }
        }
        return report
    }

    enum Job: Sendable {
        /// A RAW in the archive.
        case move(Found)
        /// Already in `Originals/`, without its record.
        case resume(DriveFile)

        var file: DriveFile {
            switch self {
            case .move(let found): return found.file
            case .resume(let file): return file
            }
        }
    }

    /// One photo, start to finish; never throws (a failure is reported, and the next run picks
    /// it up again).
    func adopt(_ job: Job) async -> Outcome {
        let file = job.file
        let resuming: Bool
        if case .resume = job { resuming = true } else { resuming = false }
        do {
            try Task.checkCancellation()
            let preview = await readPreview(file)
            let ext = (file.name as NSString).pathExtension
            let size = file.size ?? 0
            let key: String
            let fileName: String
            let name: String
            switch job {
            case .move:
                let base = (file.name as NSString).deletingPathExtension
                key = CullingModel.Shot.key(camera: preview.camera ?? "Drive", name: base, size: size)
                name = await store.reserveName(base, ext: ext, key: key)
                fileName = ext.isEmpty ? name : "\(name).\(ext)"
                try await store.adoptOriginal(file, as: fileName, key: key, mover: mover)
            case .resume:
                guard let known = file.appProperties["key"] else { throw DriveError.malformed("no key on \(file.name)") }
                key = known
                fileName = file.name
                name = (file.name as NSString).deletingPathExtension
                try await store.adoptOriginal(file, as: fileName, key: key, mover: mover)
            }
            let stamp = Stamp(date: now(), device: device)
            let variant = Variant(name: Self.variantName, settings: EditSettings(), modified: stamp)
            let item = LibraryPhotoItem(key: key, name: name, captureDate: preview.date, moment: nil,
                                        original: Original(fileName: fileName, kind: .cameraRAW(URL(fileURLWithPath: fileName)),
                                                           size: size),
                                        mainVariant: variant.id, modified: stamp)
            let encoder = LibraryCoding.encoder()
            try await store.adoptRecords(item: item, itemData: try encoder.encode(item), variant: variant.id,
                                         variantData: try encoder.encode(variant), preview: preview.heic,
                                         checkExisting: resuming)
            return .adopted(from: resuming ? fileName : file.name, to: fileName, preview: preview.source)
        } catch {
            return .failed(name: file.name, reason: DriveStore.describe(error))
        }
    }

    // MARK: Previews

    /// What reading a RAW's preview found.
    struct ReadPreview: Sendable {
        var heic: Data?
        var camera: String?
        var date: Date?
        var source: PreviewSource
    }

    /// The RAW's embedded preview, read with ranged downloads (a RAF's header and JPEG, a TIFF
    /// RAW's IFDs and JPEG), as a library preview; else Drive's thumbnail; else none. Never
    /// throws: a photo without a preview still comes in.
    func readPreview(_ file: DriveFile) async -> ReadPreview {
        let size = Int(file.size ?? 0)
        let mover = mover
        func read(_ offset: Int, _ length: Int) async throws -> Data {
            let end = min(offset + length, size)
            guard offset < end else { return Data() }
            return try await mover.download(file.id, range: Int64(offset)..<Int64(end))
        }
        do {
            let head = try await read(0, RAWContainers.readLength)
            let header = try await RAWContainers.read(head: head, read)
            let jpeg = try await read(header.jpegOffset, header.jpegLength)
            guard jpeg.count == header.jpegLength else { throw RAWContainers.ReadError.truncated }
            let embedded = header.preview(from: jpeg)
            let model = header.cameraModel.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
            let heic = await Background.decode { Self.previewHEIC(from: embedded) }
            return ReadPreview(heic: heic, camera: model.isEmpty ? nil : model, date: Self.captureDate(of: embedded),
                               source: heic == nil ? .none : .embedded)
        } catch {
            Self.log.info("No embedded preview read from \(file.name, privacy: .public): \(DriveStore.describe(error), privacy: .public)")
        }
        if let thumb = try? await mover.thumbnail(file.id, size: LibraryKeeping.previewPixels),
           let heic = await Background.decode({ Self.previewHEIC(from: thumb) }) {
            return ReadPreview(heic: heic, camera: nil, date: Self.captureDate(of: thumb), source: .drive)
        }
        return ReadPreview(heic: nil, camera: nil, date: nil, source: .none)
    }

    /// A ~1920 px HEIC of an image's bytes (`LibraryKeeping.previewHEIC`, from memory).
    static func previewHEIC(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: LibraryKeeping.previewPixels,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return LibraryKeeping.heic(image)
    }

    /// EXIF DateTimeOriginal (else DateTimeDigitized, else TIFF DateTime) of an image's bytes.
    static func captureDate(of data: Data) -> Date? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return nil }
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let text = (exif?[kCGImagePropertyExifDateTimeOriginal] as? String)
            ?? (exif?[kCGImagePropertyExifDateTimeDigitized] as? String)
            ?? (tiff?[kCGImagePropertyTIFFDateTime] as? String)
        return text.flatMap(LocalFiles.parseExifDate)
    }
}
