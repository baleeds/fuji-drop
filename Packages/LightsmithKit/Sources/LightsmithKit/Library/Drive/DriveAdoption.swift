import Foundation
import ImageIO
import os

/// Brings RAWs already in the owner's Google Drive into the library without downloading or
/// uploading them (docs/DRIVE-ADOPT-PLAN.md): each is copied into `Originals/` inside Drive and
/// checked against it, its embedded preview is read with ranged downloads, its record file and
/// shared preview are written, as a keep's would be, and then the archive's file goes to Drive's
/// trash (the owner empties it). Copied, not moved: the library's `drive.file` sign-in can't read
/// a file the app only moved (the first trial, Dec 23), but can read a copy the app made.
///
/// Two clients: `mover`, signed in with full Drive access, which can see the owner's own files,
/// copies them, reads their previews and trashes them; the store's own (`drive.file`) writes the
/// records and previews, so every device can read them.
///
/// Keeps no state of its own: a run stopped part way is finished by scanning again (each copy
/// names the file it's of, `Found.copy`). Sync the library (`DriveStore.changes()`) before
/// `scan`, so names and what's already kept are current; sync again after `run`.
public struct DriveAdoption: Sendable {
    public let mover: DriveClient
    public let store: DriveStore
    /// The device the records are stamped with (the library's).
    public let device: DeviceID
    /// Photos worked on at once.
    public var inFlight = 6
    /// Free space in Drive left alone: a run stops before a copy would take it.
    public var spaceMargin: Int64 = 5 << 30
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
        /// Its copy in `Originals/`, made by an earlier run that stopped before this went to the trash.
        public var copy: DriveFile?
        /// Another frame in the library (or earlier in the scan) has its name and size, but not
        /// its content: it comes in under a name of its own ("DSCF0001-2"), which its key takes.
        public var sharesNameAndSize = false
        public var size: Int64 { file.size ?? 0 }
        /// Where it is below the folder scanned ("2019/Iceland/DSCF0001.RAF", or the name alone).
        public var path: String { folder.isEmpty ? file.name : "\(folder)/\(file.name)" }
        /// Name and size, as devices match frames (`Shot.fileIdentity`). Not unique: uncompressed
        /// RAFs are all one size, and camera numbers wrap at 9999. What's in the library is told
        /// by content (MD5).
        public var identity: String {
            let base = (file.name as NSString).deletingPathExtension
            return "\(base)-\(size)"
        }
    }

    public struct Scan: Sendable {
        /// RAWs to bring in, folder by folder.
        public var toAdopt: [Found] = []
        /// Moved into `Originals/` by the first trial (before copying), which the library can't
        /// read: copied in place (`Found.copy`, if a stopped run made it), and the moved file put
        /// in the trash.
        public var resumable: [Found] = []
        /// RAWs already in the library: an original in `Originals/` has the same content (MD5).
        /// Put in the trash (`Report.trashedKept`).
        public var alreadyInLibrary: [Found] = []
        /// The same name and size as a photo whose original isn't in Drive yet (a keep still
        /// uploading): can't tell if it's the same, so left where they are; scan again later.
        public var cantTellYet: [Found] = []
        /// Second copies of a RAW found earlier in the scan (the same content), left where they are.
        public var duplicates: [Found] = []
        /// Originals in `Originals/` whose photo isn't in the library (deleted since: the library
        /// can't remove what the first trial moved; its record is in Drive's trash), left where
        /// they are: never counted as kept, nor brought back.
        public var strays: [Found] = []
        /// What isn't brought in, by extension ("JPG": 12000), left where it is.
        public var leftOut: [String: Int] = [:]
        public var folders = 0
        /// Drive's free space when scanned; nil: no limit.
        public var free: Int64?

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
        /// Photos to bring in.
        public var total: Int { toAdopt.count + resumable.count }
        /// Anything for `run` to do.
        public var hasWork: Bool { total > 0 || !alreadyInLibrary.isEmpty }
    }

    /// Everything under `folder` (a Drive folder ID), and what an earlier run left half done.
    /// `progress` gets the folders looked at so far.
    public func scan(folder root: String, progress: @Sendable (Int) -> Void = { _ in }) async throws -> Scan {
        let (originals, own) = try await store.adoptionFolders()
        guard !own.contains(root) else { throw AdoptionError.libraryFolder }
        var scan = Scan()
        let quota = try await mover.storageQuota()
        scan.free = quota.limit.map { $0 - quota.used }

        // Every original in the library, by content: what's already in it is told by MD5, not
        // by name and size, which two frames can share. And what earlier runs left: copies, by
        // the archive file each is of (finished when the scan finds that file still there), and
        // what the first trial moved.
        var inLibrary: [String: String] = [:]
        var withOriginal = Set<String>()
        var copies: [String: DriveFile] = [:]
        for file in try await mover.list(DriveQuery().inParent(originals).notTrashed()).sorted(by: { $0.name < $1.name }) {
            guard let key = file.appProperties["key"] else { continue }
            withOriginal.insert(key)
            let adopted = file.appProperties[DriveStore.adoptedProperty] == "1"
            // A copy an earlier run made, its records perhaps not written yet: finished with its file.
            if adopted, let source = file.appProperties[DriveStore.adoptedSourceProperty] {
                copies[source] = file
            }
            let movedByTrial = adopted && file.appProperties[DriveStore.adoptedSourceProperty] == nil
            // What the trial moved for a photo deleted since (the library can't remove it):
            // neither counted as kept nor brought back. (Any other original without its record
            // is a keep still arriving, or this tool's own unfinished copy.)
            if movedByTrial, await !store.hasPhoto(key), try await store.wasRemoved(key) {
                scan.strays.append(Found(file: file, folder: ""))
                continue
            }
            if let md5 = file.md5Checksum { inLibrary[md5] = key }
            // What the trial moved, its records perhaps never written (it stopped at step 0).
            if movedByTrial { scan.resumable.append(Found(file: file, folder: "")) }
        }
        for i in scan.resumable.indices { scan.resumable[i].copy = copies[scan.resumable[i].file.id] }
        // The library's frames by name and size, and those this scan brings in.
        var kept: [String: [String]] = [:]
        for key in await store.keys() { kept[CullingModel.Shot.fileIdentity(key), default: []].append(key) }
        var named = Set<String>()
        var seen = Set<String>()

        // Breadth first, each folder's files by name, so photos come in folder by folder.
        var queue: [(id: String, path: String)] = [(root, "")]
        while !queue.isEmpty {
            try Task.checkCancellation()
            let (id, path) = queue.removeFirst()
            // The library itself, if the owner pointed at a folder that holds it.
            guard !own.contains(id) else { continue }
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
                var found = Found(file: child, folder: path)
                let md5 = child.md5Checksum
                if let copy = copies[child.id] {
                    found.copy = copy
                    scan.toAdopt.append(found)
                } else if let md5, inLibrary[md5] != nil {
                    scan.alreadyInLibrary.append(found)
                } else if let md5, seen.contains(md5) {
                    scan.duplicates.append(found)
                } else if md5 == nil || (kept[found.identity] ?? []).contains(where: { !withOriginal.contains($0) }) {
                    scan.cantTellYet.append(found)
                } else {
                    found.sharesNameAndSize = kept[found.identity] != nil || named.contains(found.identity)
                    named.insert(found.identity)
                    if let md5 { seen.insert(md5) }
                    scan.toAdopt.append(found)
                }
            }
        }
        return scan
    }

    // MARK: Running

    public enum AdoptionError: LocalizedError, Equatable {
        /// Step 0 failed: the library's own sign-in can't read the copy of this file.
        case copiesNotVisible(String)
        /// The folder scanned is the library's own, or one of its folders.
        case libraryFolder

        public var errorDescription: String? {
            switch self {
            case .copiesNotVisible(let name):
                return "Lightsmith's usual Google Drive access can't read the copy of \(name) either. "
                    + "Stopped before the rest; the archive is as it was (docs/DRIVE-ADOPT-PLAN.md, step 0)."
            case .libraryFolder:
                return "That's the Lightsmith Library folder, or one of its own. Paste the link of the archive's folder."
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
        /// The archive's originals put in Drive's trash, in bytes: they count against the
        /// owner's storage until the trash is emptied.
        public var inTrash: Int64 = 0
        /// Stopped before Drive filled (`spaceMargin`): empty the trash, then scan again.
        public var stoppedForSpace = false
        /// Stopped by the owner part way (cancelled): what's here was done.
        public var stopped = false
        /// Step 0 failed (or couldn't finish), and why: nothing after it was started.
        public var checkFailed: String?
        /// Already in the library (an original with the same content): put in the trash.
        public var trashedKept: [String] = []
        public var renamed: [(from: String, to: String)] { adopted.filter { $0.from != $0.to } }

        public init() {}
    }

    /// One photo's outcome.
    enum Outcome: Sendable {
        case adopted(from: String, to: String, preview: PreviewSource, trashed: Int64)
        /// Step 0 failed: the run stops (`Report.checkFailed`).
        case checkFailed(String)
        case failed(name: String, reason: String)
    }

    enum PreviewSource: Sendable { case embedded, drive, none }

    /// Brings in everything `scan` found: the archive's RAWs already in the library to the
    /// trash first (when the library's original is the same file), what the first trial moved,
    /// then one photo alone and the check that the library can read its copy (step 0), then the
    /// rest, `inFlight` at a time, while Drive has room for the copies. Cancelling stops between
    /// photos; scanning again finds the rest. Throws only before anything is done.
    public func run(_ scan: Scan, progress: @escaping @Sendable (Progress) -> Void = { _ in }) async throws -> Report {
        var jobs: [Job] = scan.resumable.map { .recopy($0) } + scan.toAdopt.map { .copy($0) }
        // Drive's free space, for the copies: read before anything is done, as nothing after it
        // throws, so a stopped or failed run always reports what it did. The originals stay in
        // the trash, still counted, so it only shrinks.
        let quota = try await mover.storageQuota()
        var report = Report()
        var state = Progress(total: jobs.count + scan.alreadyInLibrary.count)
        progress(state)
        /// Stopped (cancelled) or step 0 failed: nothing more is started.
        func halted() -> Bool {
            if Task.isCancelled { report.stopped = true }
            return report.stopped || report.checkFailed != nil
        }

        for found in scan.alreadyInLibrary {
            if halted() { return report }
            do {
                try await mover.trash(found.file.id)
                report.trashedKept.append(found.path)
                report.inTrash += found.size
            } catch {
                report.failed.append((found.file.name, "not put in the trash: \(DriveStore.describe(error))"))
            }
            state.done += 1
            state.current = found.file.name
            progress(state)
        }
        func take(_ outcome: Outcome) {
            switch outcome {
            case .adopted(let from, let to, let preview, let trashed):
                report.adopted.append((from, to))
                report.inTrash += trashed
                state.done += 1
                state.current = to
                if preview == .drive { report.driveThumbnails.append(to) }
                if preview == .none { report.noPreview.append(to) }
            case .failed(let name, let reason):
                report.failed.append((name, reason))
                state.failed += 1
                state.current = name
                Self.log.error("Not brought in: \(name, privacy: .public): \(reason, privacy: .public)")
            case .checkFailed(let message):
                report.checkFailed = message
                Self.log.error("Step 0: \(message, privacy: .public)")
            }
            progress(state)
        }

        var room = quota.limit.map { $0 - quota.used - spaceMargin }
        func fits(_ job: Job) -> Bool {
            guard job.makesCopy, let left = room else { return true }
            guard job.size <= left else { report.stoppedForSpace = true; return false }
            room = left - job.size
            return true
        }

        // Step 0, on the first photo copied: can the library's own sign-in read the copy? Any
        // failure stops the run, so nothing more is copied or trashed unchecked.
        if let first = jobs.firstIndex(where: \.makesCopy) {
            let job = jobs.remove(at: first)
            if halted() || !fits(job) { return report }
            take(await adopt(job, check: true))
        }

        var next = jobs.makeIterator()
        func nextJob() -> Job? {
            guard !halted(), !report.stoppedForSpace, let job = next.next(), fits(job) else { return nil }
            return job
        }
        // Stopping lets the photos under way finish (or fail), so the report has each.
        await withTaskGroup(of: Outcome.self) { group in
            for _ in 0..<max(1, inFlight) {
                guard let job = nextJob() else { break }
                group.addTask { await self.adopt(job) }
            }
            while let outcome = await group.next() {
                take(outcome)
                if let job = nextJob() { group.addTask { await self.adopt(job) } }
            }
        }
        _ = halted()
        return report
    }

    enum Job: Sendable {
        /// A RAW in the archive (with the copy an earlier run made of it, if any).
        case copy(Found)
        /// Moved into `Originals/` by the first trial: copied in place, the moved file then trashed.
        case recopy(Found)

        var found: Found {
            switch self {
            case .copy(let found), .recopy(let found): return found
            }
        }

        var file: DriveFile { found.file }

        var size: Int64 { file.size ?? 0 }

        /// Makes a new copy (not one an earlier run made).
        var makesCopy: Bool { found.copy == nil }
    }

    /// One photo, start to finish: the copy, then its record and preview, then the archive's
    /// file to the trash (last, so a run stopped part way leaves it where it was). A failure is
    /// reported, and the next run picks it up again; with `check` (step 0), any failure is
    /// `.checkFailed`, which stops the run.
    func adopt(_ job: Job, check: Bool = false) async -> Outcome {
        let file = job.file
        do {
            try Task.checkCancellation()
            let preview = await readPreview(file)
            let ext = (file.name as NSString).pathExtension
            let size = file.size ?? 0
            let key: String
            let fileName: String
            var existing: DriveFile?
            switch job {
            case .copy(let found):
                if let copy = found.copy, let known = copy.appProperties["key"] {
                    (key, fileName, existing) = (known, copy.name, copy)
                } else {
                    let base = (file.name as NSString).deletingPathExtension
                    let camera = preview.camera ?? "Drive"
                    let name: String
                    if found.sharesNameAndSize {
                        (name, key) = await store.reserveDistinctName(base, ext: ext, camera: camera, size: size)
                    } else {
                        key = CullingModel.Shot.key(camera: camera, name: base, size: size)
                        name = await store.reserveName(base, ext: ext, key: key)
                    }
                    fileName = ext.isEmpty ? name : "\(name).\(ext)"
                }
            case .recopy(let found):
                guard let known = file.appProperties["key"] else { throw DriveError.malformed("no key on \(file.name)") }
                (key, fileName, existing) = (known, file.name, found.copy)
            }
            let copy = try await store.copyOriginal(file, as: fileName, key: key, existing: existing, mover: mover)
            if check, try await store.canRead(copy.id) == false {
                try await mover.trash(copy.id)
                return .checkFailed(AdoptionError.copiesNotVisible(file.name).localizedDescription)
            }
            let name = (fileName as NSString).deletingPathExtension
            let stamp = Stamp(date: now(), device: device)
            let variant = Variant(name: Self.variantName, settings: EditSettings(), modified: stamp)
            let item = LibraryPhotoItem(key: key, name: name, captureDate: preview.date, moment: nil,
                                        original: Original(fileName: fileName, kind: .cameraRAW(URL(fileURLWithPath: fileName)),
                                                           size: size),
                                        mainVariant: variant.id, modified: stamp)
            let encoder = LibraryCoding.encoder()
            let resuming: Bool
            if case .recopy = job { resuming = true } else { resuming = existing != nil }
            let full = preview.heic
            let small = await Background.decode { full.flatMap(PreviewTiers.small(from:)) }
            try await store.adoptRecords(item: item, itemData: try encoder.encode(item), variant: variant.id,
                                         variantData: try encoder.encode(variant), preview: full, smallPreview: small,
                                         checkExisting: resuming)
            try await mover.trash(file.id)
            return .adopted(from: file.name, to: fileName, preview: preview.source, trashed: size)
        } catch {
            if check {
                return .checkFailed("Couldn't check that Lightsmith can read the copy of \(file.name): \(DriveStore.describe(error)). "
                                    + "Stopped before the rest; scan again to retry.")
            }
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
            let heic = await Background.decode { LibraryKeeping.previewHEIC(from: embedded) }
            return ReadPreview(heic: heic, camera: model.isEmpty ? nil : model, date: Self.captureDate(of: embedded),
                               source: heic == nil ? .none : .embedded)
        } catch {
            Self.log.info("No embedded preview read from \(file.name, privacy: .public): \(DriveStore.describe(error), privacy: .public)")
        }
        if let thumb = try? await mover.thumbnail(file.id, size: LibraryKeeping.previewPixels),
           let heic = await Background.decode({ LibraryKeeping.previewHEIC(from: thumb) }) {
            return ReadPreview(heic: heic, camera: nil, date: Self.captureDate(of: thumb), source: .drive)
        }
        return ReadPreview(heic: nil, camera: nil, date: nil, source: .none)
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
