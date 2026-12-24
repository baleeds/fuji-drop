import Foundation

/// Exports from the library, one variant at a time in the background, for both apps
/// (docs/LIBRARY-FORMAT-PLAN.md, "Export"; docs/LIBRARY-INDEX-PLAN.md, step 4). Each variant is
/// rendered from its original as the preset asks (fetched first, with its progress), or without
/// one from its preview at the preview's size; the RAW goes too if asked. What becomes of the
/// files (Photos, a folder, the share sheet) is the app's: `deliver` takes each variant's files
/// and says where they went, and that's recorded on the variant (✓, or ● once it changes).
@MainActor
public final class LibraryExportRunner: ObservableObject {
    /// One variant to export.
    public struct Job: Hashable, Sendable {
        public let key: String
        public let variant: UUID
        /// A Photos asset an earlier export made, for the app to replace.
        public var replacing: String?

        public init(key: String, variant: UUID, replacing: String? = nil) {
            self.key = key
            self.variant = variant
            self.replacing = replacing
        }

        public var ref: VariantRef { VariantRef(key: key, id: variant) }
    }

    /// One variant's files, as written.
    public struct Files: Sendable {
        public let job: Job
        public let item: LibraryPhotoItem
        public let picture: URL
        /// The original, linked or copied beside it, when the preset includes the RAW.
        public let raw: URL?
        public var all: [URL] { [picture] + (raw.map { [$0] } ?? []) }

        /// Saves the files to Photos as one asset, then removes them (each is its own
        /// temporary pair): where they went, for the runner to record.
        public func saveToPhotos() async throws -> Destination {
            let id = try await PhotoSaver.savePair(jpeg: picture, raw: raw, creationDate: item.captureDate, rawIsEditingBase: false)
            for file in all { try? FileManager.default.removeItem(at: file) }
            return .photos(localIdentifier: id)
        }
    }

    /// A new, empty temporary folder for a run whose files go elsewhere (Photos, the share
    /// sheet); the app removes it once they have.
    public static func temporaryFolder() -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Export-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    public struct Failure: Equatable, Sendable {
        public let name: String
        public let reason: String
    }

    public struct Progress: Equatable, Sendable {
        public enum Phase: Equatable, Sendable { case running, done, partial, stopped }
        public var phase = Phase.running
        public var total: Int
        public var done = 0
        /// The variant being exported, and its photo's name.
        public var current: VariantRef?
        public var currentName: String?
        /// "Getting the original · 40 %" while downloading.
        public var status: String?
        public var failures: [Failure] = []

        public var exported: Int { done - failures.count }
        /// "3" of "Exporting 3 of 12".
        public var position: Int { min(done + 1, total) }
    }

    @Published public private(set) var progress: Progress?
    public var isRunning: Bool { progress?.phase == .running }

    private let library: @MainActor () -> LightsmithLibrary?
    private let originalFile: @MainActor (_ key: String, _ progress: @escaping @Sendable (Double) -> Void) async throws -> URL
    private let changed: @MainActor () -> Void
    private var worker: Task<Void, Never>?
    /// Moves on at each start and stop: a stopped run still finishing its file can't touch the
    /// progress of the one after it.
    private var run = 0
    /// What failed in the last run, for the app to start again (`start` with its own folder:
    /// the last run's may be gone).
    public private(set) var failed: [Job] = []

    /// Takes one variant's files and says where they went (recorded on the variant), or nil to
    /// record nothing now (the share sheet: once shared).
    public typealias Deliver = @MainActor (Files) async throws -> Destination?
    /// The run ended (done, stopped, or with failures), with the variants whose files were
    /// delivered.
    public typealias Finished = @MainActor ([Files]) async -> Void
    /// Starts measuring a render (memory, say): the returned function ends it.
    public var measure: (@MainActor (_ job: Job, _ variant: Variant, _ preset: ExportPreset) -> () -> Void)?

    /// Exports from `session`'s library, its originals fetched as the session does.
    public convenience init(session: LibrarySession) {
        self.init(library: { [weak session] in session?.library },
                  originalFile: { [weak session] key, progress in
                      guard let session else { throw LibraryOriginalError.notInLibrary }
                      return try await session.originalFile(for: key, progress: progress)
                  },
                  changed: { [weak session] in session?.changed() })
    }

    /// `changed`: told once a run has recorded its exports, so the Library shows them.
    init(library: @escaping @MainActor () -> LightsmithLibrary?,
         originalFile: @escaping @MainActor (String, @escaping @Sendable (Double) -> Void) async throws -> URL,
         changed: @escaping @MainActor () -> Void) {
        self.library = library
        self.originalFile = originalFile
        self.changed = changed
    }

    /// Exports `jobs` into `folder` (one run at a time). A file already there is never
    /// overwritten: the next is "name 2", "name 3"…
    public func start(_ jobs: [Job], preset: ExportPreset, into folder: URL,
                      deliver: @escaping Deliver, finished: @escaping Finished = { _ in }) {
        guard !isRunning, !jobs.isEmpty, let library = library() else { return }
        progress = Progress(total: jobs.count)
        failed = []
        run += 1
        let current = run
        worker = Task {
            var delivered: [Files] = []
            for job in jobs {
                guard !Task.isCancelled, run == current else { break }
                let item = await library.item(job.key)
                let variant = await library.variant(job.variant, of: job.key)
                let name = await Self.fileName(job, item: item, variant: variant, in: library)
                progress?.current = job.ref
                progress?.currentName = name
                progress?.status = nil
                do {
                    guard let item, let variant, !variant.deleted else { throw LibraryOriginalError.notInLibrary }
                    let files = try await export(job, item: item, variant: variant, name: name, library: library,
                                                 preset: preset, into: folder, runID: current)
                    // Stopped while it rendered: the current one still goes (and is recorded), as
                    // `cancel` promises; a folder export would otherwise leave an unrecorded file.
                    if let destination = try await deliver(files) {
                        try await library.recordExport(of: job.key, variant: job.variant, destination: destination, preset: preset)
                    }
                    delivered.append(files)
                    // The rest belongs to this run only: a run started since has its own progress.
                    guard run == current else { break }
                } catch {
                    guard run == current else { break }
                    progress?.failures.append(Failure(name: name, reason: error.localizedDescription))
                    failed.append(job)
                }
                progress?.done += 1
            }
            // What it exported is recorded either way: the Library shows it once.
            changed()
            let ended = run == current
            if ended {
                progress?.current = nil
                progress?.currentName = nil
                progress?.status = nil
                if progress?.phase == .running {
                    progress?.phase = (progress?.failures.isEmpty ?? true) ? .done : .partial
                }
                worker = nil
            }
            await finished(ended ? delivered : [])
        }
    }

    /// Stops after the current one.
    public func cancel() {
        run += 1
        worker?.cancel()
        worker = nil
        if progress?.phase == .running {
            progress?.phase = .stopped
            progress?.status = nil
        }
    }

    public func dismiss() {
        guard !isRunning else { return }
        progress = nil
    }

    // MARK: One variant

    /// The photo's name; another variant than the main adds its own ("DSCF2731 B&W").
    private static func fileName(_ job: Job, item: LibraryPhotoItem?, variant: Variant?, in library: LightsmithLibrary) async -> String {
        let photo = item?.name ?? CullingModel.Shot.name(fromKey: job.key)
        guard let variant, await library.mainVariant(of: job.key)?.id != variant.id else { return photo }
        return "\(photo) \(variant.name)"
    }

    private func export(_ job: Job, item: LibraryPhotoItem, variant: Variant, name: String, library: LightsmithLibrary,
                        preset: ExportPreset, into folder: URL, runID: Int) async throws -> Files {
        let picture = Self.free(folder.appendingPathComponent(name).appendingPathExtension(preset.fileExtension))
        var raw: URL?
        if await library.originalStatus(of: job.key).isAvailable {
            let original = try await originalFile(job.key) { fraction in
                Task { @MainActor [weak self] in
                    guard let self, self.run == runID else { return }
                    let status = fraction < 1 ? "Getting the original · \(Int(fraction * 100)) %" : nil
                    // Only a new percentage redraws what follows the progress.
                    if self.progress?.status != status { self.progress?.status = status }
                }
            }
            if run == runID { progress?.status = nil }
            let masks = await library.masks(for: variant, of: job.key, original: original)
            // Without a brush's or smart selection's pixels the export would quietly leave its mask out.
            guard library.hasDrawn(variant) else { throw LightsmithLibrary.BrushesMissing() }
            let stop = measure?(job, variant, preset)
            defer { stop?() }
            try await LibraryExportRender.write(variant, job.ref, in: library, original: original, masks: masks,
                                                to: picture, preset: preset)
            if preset.includeRAW {
                // Named after the picture, as Photos and the share sheet show the file's name.
                let link = Self.free(folder.appendingPathComponent(picture.deletingPathExtension().lastPathComponent)
                    .appendingPathExtension(original.pathExtension))
                try FileManager.default.linkOrCopy(original, to: link)
                raw = link
            }
        } else {
            // From the preview, the edit already in it: no masks or brushes needed.
            try await LibraryExportRender.write(variant, job.ref, in: library, original: nil, masks: nil, to: picture, preset: preset)
        }
        return Files(job: job, item: item, picture: picture, raw: raw)
    }

    /// `url`, or "name 2.jpg", "name 3.jpg"… when a file is already there (never overwritten).
    static func free(_ url: URL) -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return url }
        let folder = url.deletingLastPathComponent(), name = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension
        var n = 2
        while true {
            let candidate = folder.appendingPathComponent("\(name) \(n)").appendingPathExtension(ext)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            n += 1
        }
    }
}
