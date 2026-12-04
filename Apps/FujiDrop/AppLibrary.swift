import FujiDropKit
import Network
import Foundation
import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The Keepers Library on this iPhone (docs/KEEPERS-LIBRARY-PLAN.md): where keeps go. Always
/// on once the first-run choice is made (`LibraryChoiceView`); keepers still in Photos from
/// before show until they're moved in. One of two stores for now:
/// - **On this iPhone** (Local folder): On My iPhone › Keepers › Keepers Library, excluded from
///   the phone's backup (the owner's choice, Dec 2: their iCloud space is tight).
/// - **Google Drive**: `Keepers Library` in My Drive, through the Drive API (`DriveStore`), after
///   signing in with Google.
/// Each store has its own catalog (Application Support/Library/<store>), so switching never
/// mixes them.
@MainActor
final class AppLibrary: ObservableObject {
    static let shared = AppLibrary()

    enum StoreKind: String, CaseIterable {
        case local, drive
        var title: String { self == .local ? "On this iPhone" : "Google Drive" }
        /// Where originals are kept, in a sentence: "in Google Drive", "in the library folder".
        var placeName: String { self == .local ? "the library folder" : "Google Drive" }
        /// What choosing it means (the first-run choice and Settings).
        var detail: String {
            switch self {
            case .drive:
                return "Originals and edits go to a Keepers Library folder in your Google Drive, so they're backed up and other devices can use them. Each photo takes about 30–50 MB of Drive space."
            case .local:
                return "Originals and edits stay on this iPhone, in Files › On My iPhone › Keepers."
            }
        }
        /// The risk to say plainly when choosing it.
        var warning: String? {
            self == .local
                ? "Not in your iPhone's backup: if this iPhone is lost, broken or erased, these photos are gone. Photos you exported stay where you put them."
                : nil
        }
    }

    /// Set once the owner has chosen where the library lives (first run); the library is
    /// always on from then. (The key is from when it was a Developer switch.)
    static let enabledKey = "library.enabled"
    static let storeKey = "library.store"
    static let clientIDKey = "library.driveClientID"
    static let cellularKey = "library.cellular"
    /// "Use Cellular Data", read from any thread (the Drive store asks per chunk).
    nonisolated static var usesCellular: Bool { UserDefaults.standard.bool(forKey: cellularKey) }
    /// Read from any thread (the keep destination checks it per keep).
    nonisolated static var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }

    /// Open while the library is on (and, for Google Drive, signed in).
    @Published private(set) var library: KeepersLibrary?
    @Published private(set) var storeKind: StoreKind
    /// Why it couldn't open or sync, for Settings.
    @Published private(set) var openError: String?
    /// Bumped whenever the library changes here (a keep, a delete, a sync), for views.
    @Published private(set) var revision = 0
    /// An editor is open: the editor runs alone. No previews render from originals (any
    /// keeper's: `KeepersLibrary.holdPreviewRenders`) and the Library doesn't reload behind it
    /// (`LibraryModel`); both catch up when it closes.
    @Published private(set) var editorOpen = false
    /// Editors open (normally one; a second may open before the last finished closing).
    private var editorsOpen = 0
    private var renderHold: KeepersLibrary.PreviewRenderHold?
    @Published private(set) var driveSignedIn = false
    /// "Use Cellular Data": originals go up and down on cellular too. Off: they wait for
    /// Wi-Fi (records and previews always sync). Low Data Mode always waits.
    @Published var useCellular = AppLibrary.usesCellular {
        didSet {
            UserDefaults.standard.set(useCellular, forKey: Self.cellularKey)
            if useCellular { Task { await sync() } }
        }
    }
    /// The network as iOS describes it, for whether originals may go now.
    struct NetworkState: Equatable {
        var expensive = false
        var constrained = false
    }
    @Published private(set) var network = NetworkState()
    private let pathMonitor = NWPathMonitor()
    /// Originals are waiting because of the network: cellular with the setting off, or Low
    /// Data Mode.
    var waitingForWiFi: Bool {
        originalsWaiting > 0 && storeKind == .drive && (network.constrained || (network.expensive && !useCellular))
    }
    @Published private(set) var driveStatus: String?
    @Published var driveClientID: String {
        didSet { UserDefaults.standard.set(driveClientID, forKey: Self.clientIDKey); makeAuth() }
    }
    private(set) var driveAuth: DriveAuth?
    private var driveStore: DriveStore?
    private var syncing = false
    private var poller: Task<Void, Never>?
    /// Syncs that failed in a row. One failure isn't shown: right after unlocking or coming
    /// back, the network often isn't up yet, so it's tried again shortly (`retryDelays`).
    private var syncFailures = 0
    private var syncRetry: Task<Void, Never>?
    private var syncAgain = false
    private static let retryDelays: [Duration] = [.seconds(2), .seconds(6)]
    /// Leaving and coming back, one after the other: a hand-over to the background finishes
    /// before the take-back that follows it starts.
    private var lifecycle: Task<Void, Never>?
    /// When the last sync finished.
    @Published private(set) var lastSync: Date?
    /// What the last sync brought from other devices, for an open editor.
    struct RemoteChanges: Equatable {
        var serial = 0
        /// Keepers changed or removed.
        var keys: Set<String> = []
        var variants: Set<VariantRef> = []
    }
    @Published private(set) var remoteChanges = RemoteChanges()
    /// The library just opened hasn't finished its first sync yet: an empty Library may only
    /// mean its keepers are still coming (a new device, a reinstall).
    @Published private(set) var firstSyncPending = false

    /// Why the store can't take or give files right now, for the Library's banner.
    enum StoreProblem: Equatable {
        /// Google sign-in is missing or was refused.
        case signedOut
        /// Google Drive has no room: originals wait on this iPhone.
        case full
        /// Can't open or sync (offline, folder gone): the reason.
        case unavailable(String)
    }
    @Published private(set) var storeProblem: StoreProblem?
    /// Originals kept here that the store doesn't have yet.
    @Published private(set) var originalsWaiting = 0
    private var renderingPreviews = false
    /// Asked for while one ran (the editor closed): runs again after it.
    private var renderPreviewsAgain = false
    /// Previews that couldn't be made from an original that is here (a damaged file): not
    /// tried again until Keepers restarts or the recipe changes.
    private var failedRenders = Set<String>()
    private static func renderSlot(_ ref: VariantRef, _ variant: Variant) -> String {
        "\(ref.key)/\(ref.id)/\(variant.settingsHash)"
    }
    private var fetchingPreviews = false
    private var fetchPreviewsAgain = false
    /// A new store problem being checked again before the banner shows it.
    private var confirmingProblem: Task<Void, Never>?
    /// How often to look for other devices' changes while Keepers is open (Google Drive only:
    /// a folder on this iPhone has no other devices). One change-feed request each time.
    static let pollInterval: Duration = .seconds(60)

    /// While the app is in front: syncs now, then every `pollInterval`.
    func startPolling() {
        poller?.cancel()
        poller = Task { [weak self] in
            await self?.sync()
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pollInterval)
                guard !Task.isCancelled, let self, self.storeKind == .drive else { continue }
                await self.sync()
            }
        }
    }

    func stopPolling() {
        poller?.cancel()
        poller = nil
    }

    /// On My iPhone › Keepers › Keepers Library (Documents is shown in the Files app).
    nonisolated static var folderURL: URL {
        URL.documentsDirectory.appendingPathComponent("Keepers Library", isDirectory: true)
    }

    nonisolated static func catalogURL(_ kind: StoreKind) -> URL {
        URL.applicationSupportDirectory.appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent(kind == .local ? "Local" : "Drive", isDirectory: true)
    }

    private init() {
        storeKind = StoreKind(rawValue: UserDefaults.standard.string(forKey: Self.storeKey) ?? "") ?? .local
        // Pasted in Settings, else built in (GOOGLE_CLIENT_ID in Config/Local.xcconfig).
        let pasted = UserDefaults.standard.string(forKey: Self.clientIDKey) ?? ""
        let builtIn = (Bundle.main.object(forInfoDictionaryKey: "GoogleClientID") as? String) ?? ""
        driveClientID = pasted.isEmpty ? builtIn : pasted
        makeAuth()
        if Self.isEnabled { open() }
        watchNetwork()
    }

    /// Back on Wi-Fi (or out of Low Data Mode): sync now, so waiting originals go at once
    /// rather than at the next poll.
    private func watchNetwork() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let now = NetworkState(expensive: path.isExpensive, constrained: path.isConstrained)
            let up = path.status == .satisfied
            Task { @MainActor in
                guard let self, self.network != now else { return }
                let freed = (self.network.expensive || self.network.constrained) && !now.expensive && !now.constrained
                self.network = now
                if up, freed, UIApplication.shared.applicationState == .active { await self.sync() }
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "Keepers network"))
    }

    /// Where the library lives has been chosen. Until then (a new install) keeps go to Photos
    /// and the first-run choice is shown.
    var isEnabled: Bool { UserDefaults.standard.bool(forKey: Self.enabledKey) }

    /// The first-run choice: the library lives in `kind` from now on (Settings can change it).
    func choose(_ kind: StoreKind) {
        storeKind = kind
        UserDefaults.standard.set(kind.rawValue, forKey: Self.storeKey)
        UserDefaults.standard.set(true, forKey: Self.enabledKey)
        objectWillChange.send()
        open()
        revision += 1
    }

    func setStore(_ kind: StoreKind) {
        guard kind != storeKind else { return }
        close()
        storeKind = kind
        UserDefaults.standard.set(kind.rawValue, forKey: Self.storeKey)
        if isEnabled { open() }
        revision += 1
    }

    private func close(saving: Bool = true) {
        firstSyncPending = false
        syncRetry?.cancel()
        syncFailures = 0
        if saving, let library { Task { try? await library.save() } }
        library = nil
        renderHold = nil
        driveStore = nil
        openError = nil
    }

    private func makeAuth() {
        let id = driveClientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard id.hasSuffix(".apps.googleusercontent.com") else {
            driveAuth = nil
            driveSignedIn = false
            return
        }
        guard driveAuth?.clientID != id else { return }
        let storage = KeychainDriveTokenStorage()
        driveAuth = DriveAuth(clientID: id, storage: storage)
        // Read here, not from the actor: at launch the Drive library opens straight away, from
        // its catalog on this iPhone, instead of showing nothing until a hop says it can.
        driveSignedIn = storage.load() != nil
        if driveSignedIn, isEnabled, storeKind == .drive, library == nil { open() }
    }

    private func open() {
        guard library == nil else { return }
        defer { Task { await updateStoreState() } }
        do {
            let catalog = Self.catalogURL(storeKind)
            let device = try DeviceID.local(in: catalog, name: UIDevice.current.name)
            let store: LibraryStore
            switch storeKind {
            case .local:
                var folder = Self.folderURL
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                // Excluded with everything inside it: the originals aren't in the phone's backup.
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try folder.setResourceValues(values)
                store = FolderStore(folder: LibraryFolder(root: folder),
                                    stateDirectory: KeepersLibrary.syncDirectory(in: catalog))
            case .drive:
                guard let auth = driveAuth, driveSignedIn else {
                    openError = "Sign in with Google to use the library in Google Drive."
                    return
                }
                let drive = DriveStore(auth: auth, stateDirectory: KeepersLibrary.syncDirectory(in: catalog),
                                       cacheDirectory: Self.driveCacheURL,
                                       cellular: { AppLibrary.usesCellular })
                driveStore = drive
                store = drive
            }
            library = try KeepersLibrary(store: store, catalogDirectory: catalog, device: device)
            if editorsOpen > 0 { renderHold = library?.holdPreviewRenders() }
            firstSyncPending = true
            openError = nil
            // Opened in the background (iOS woke Keepers for a finished upload): iOS's
            // transfers carry the uploads, so the store's own stay stopped.
            let background = UIApplication.shared.applicationState == .background
            let drive = driveStore
            Task {
                if background, let drive { await drive.pauseUploads() }
                await sync()
            }
        } catch {
            openError = error.localizedDescription
        }
    }

    // MARK: Google sign-in

    /// Signs in through the web sheet (`authenticate` presents it), then opens the library.
    func signInWithGoogle(_ authenticate: (URL, String) async throws -> URL) async {
        guard let auth = driveAuth else { openError = "Paste Keepers' iOS client ID first."; return }
        do {
            let callback = try await authenticate(await auth.signInURL(), auth.callbackScheme)
            try await auth.finishSignIn(callback: callback)
            driveSignedIn = true
            openError = nil
            if isEnabled, storeKind == .drive { open() }
            await updateStoreState()
        } catch {
            openError = "Google sign-in: \(error.localizedDescription)"
        }
    }

    /// Signs out and forgets this account's library on the iPhone (catalog, sync state,
    /// downloaded originals), so another account starts clean. Uploads stop. Originals kept
    /// here and not yet in Drive stay in the catalog's Staging folder.
    func signOutOfGoogle() async {
        stopPolling()
        if let driveStore {
            await driveStore.pauseUploads()
            await driveStore.waitForUploads()
        }
        await BackgroundUploads.shared.takeBack()
        await driveAuth?.signOut()
        driveSignedIn = false
        driveStatus = nil
        if storeKind == .drive { close(saving: false) }
        Self.forgetDriveLibrary()
        UserDefaults.standard.removeObject(forKey: "library.migrated.\(StoreKind.drive.rawValue)")
        await updateStoreState()
        revision += 1
    }

    /// Removes the Google Drive library's local state, except staged originals.
    nonisolated static func forgetDriveLibrary() {
        let fm = FileManager.default
        let catalog = catalogURL(.drive)
        for url in (try? fm.contentsOfDirectory(at: catalog, includingPropertiesForKeys: nil)) ?? []
        where url.lastPathComponent != "Staging" {
            try? fm.removeItem(at: url)
        }
        try? fm.removeItem(at: driveCacheURL)
    }

    // MARK: Syncing

    /// Brings in other devices' changes, resumes uploads, and (Google Drive) refreshes the
    /// snapshot a new device starts from. On opening and each time the app comes forward.
    func sync() async {
        if library == nil, isEnabled { open() }
        guard let library else { return }
        // One at a time; one asked for meanwhile (a library just opened) runs straight after.
        guard !syncing else { syncAgain = true; return }
        syncing = true
        defer {
            syncing = false
            if syncAgain {
                syncAgain = false
                Task { await self.sync() }
            }
        }
        // Only while on screen: in the background, iOS's transfers carry the uploads.
        if let driveStore, UIApplication.shared.applicationState == .active { await driveStore.resumeUploads() }
        // The Library reloads only when something changed (a poll that found nothing doesn't).
        var changed = lastSync == nil
        syncRetry?.cancel()
        do {
            let report = try await library.reconcile()
            syncFailures = 0
            if openError != nil { openError = nil; changed = true }
            if !(report.added.isEmpty && report.updated.isEmpty && report.removed.isEmpty) {
                changed = true
                remoteChanges = RemoteChanges(serial: remoteChanges.serial + 1,
                                              keys: Set(report.updated + report.removed),
                                              variants: Set(report.changedVariants))
                if let driveStore { _ = try? await driveStore.writeSnapshot() }
            }
            fetchMissingPreviews(library)
            renderDuePreviews(library)
            lastSync = Date()
        } catch {
            openError = error.localizedDescription
            syncFailures += 1
            if syncFailures <= Self.retryDelays.count {
                let delay = Self.retryDelays[syncFailures - 1]
                syncRetry = Task { [weak self] in
                    try? await Task.sleep(for: delay)
                    guard !Task.isCancelled, let self else { return }
                    // Not cancelled by the sync it starts (which cancels any retry still waiting).
                    self.syncRetry = nil
                    await self.sync()
                }
            }
        }
        let waiting = originalsWaiting
        await updateDriveStatus()
        await updateStoreState()
        // Uploads that finished change the viewer's original status too.
        if changed || originalsWaiting != waiting { revision += 1 }
        // Still "getting your library" while a failed first sync is being tried again.
        if firstSyncPending, !syncIsRetrying, library === self.library { firstSyncPending = false }
    }

    /// The last sync failed and another try is coming: not a problem to show yet.
    private var syncIsRetrying: Bool { syncFailures > 0 && syncFailures <= Self.retryDelays.count }

    /// Works out the banner's problem and the waiting count from the last errors.
    func updateStoreState() async {
        let waiting = await library?.originalsWaitingToUpload ?? 0
        if originalsWaiting != waiting { originalsWaiting = waiting }
        let problem = await currentProblem()
        // Clearing (or changing) shows at once. A new problem waits a few seconds and must still
        // be there: coming back to the app, the last error is often from requests iOS cut off
        // in the background, and the sync that's already starting clears it.
        // Only "can't reach" can be a passing glitch; signed out or full show at once.
        guard case .unavailable? = problem, storeProblem == nil else {
            confirmingProblem?.cancel()
            confirmingProblem = nil
            if storeProblem != problem { storeProblem = problem }
            return
        }
        guard confirmingProblem == nil else { return }
        confirmingProblem = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            let still = await currentProblem()
            if storeProblem != still { storeProblem = still }
            confirmingProblem = nil
        }
    }

    /// The store problem the last errors point to, if any.
    private func currentProblem() async -> StoreProblem? {
        guard isEnabled else { return nil }
        let uploadError = await driveStore?.lastUploadError
        let syncError = await driveStore?.lastSyncError
        let writeError = await library?.lastWriteError
        let errors = [uploadError, syncError, writeError].compactMap { $0 as? DriveError }
        if storeKind == .drive, driveAuth != nil, !driveSignedIn || errors.contains(.signedOut) { return .signedOut }
        if errors.contains(.storageFull) { return .full }
        if let openError, library == nil || !syncIsRetrying { return .unavailable(openError) }
        return nil
    }

    func updateDriveStatus() async {
        guard let driveStore else { driveStatus = nil; return }
        let uploads = await driveStore.pendingUploads().count
        var parts: [String] = []
        if uploads > 0 { parts.append(uploads == 1 ? "1 original uploading" : "\(uploads) originals uploading") }
        if let error = await driveStore.lastUploadError { parts.append("Upload: \(error.localizedDescription)") }
        if let error = await driveStore.lastSyncError { parts.append("Sync: \(error.localizedDescription)") }
        driveStatus = parts.isEmpty ? "Up to date" : parts.joined(separator: " · ")
    }

    /// Find original: `file` (picked in Files) is the keeper's original; it goes back into the
    /// library and up to the store.
    func relinkOriginal(of key: String, from file: URL) async throws {
        guard let library else { throw LibraryExporting.ExportError.notInLibrary }
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        try await library.relinkOriginal(of: key, from: file)
        await updateStoreState()
        revision += 1
    }

    /// The library changed here. `originals`: a keep or delete, which changes what waits to upload.
    func changed(originals: Bool = false) {
        revision += 1
        if originals { Task { await updateStoreState() } }
    }

    /// Downloads the shared previews of keepers that have none here (a new device or a
    /// reinstall, keeps from another device), newest first, a few at once, refreshing the
    /// Library as they arrive.
    private func fetchMissingPreviews(_ library: KeepersLibrary) {
        guard !fetchingPreviews else { fetchPreviewsAgain = true; return }
        fetchingPreviews = true
        Task {
            // Previews this iPhone has but the store never got (a lost send): send them.
            await library.sendMissingSharedPreviews()
            _ = await fetchFew(await library.missingPreviews()) { await library.fetchSharedPreview(of: $0) }
            // Variants besides the main one: their own previews from the store when the feed
            // says it has them for their recipe as it is (no request otherwise); the rest are
            // made here (below).
            var refs = await fetchFew(await library.variantsMissingPreviews()) { await library.fetchVariantPreview($0) }
            // Previews only this iPhone can make, from the original (downloaded once per keeper),
            // sent up for other devices: keepers with none anywhere, and those variants.
            for key in await library.previewlessKeepers() {
                if let main = await library.mainVariant(of: key) { refs.append(VariantRef(key: key, id: main.id)) }
            }
            // Only once the original has reached the store, and not for a change another device
            // just made (its preview comes with it); never again this run for one that failed.
            let renderable = await library.renderableFromOriginal(refs).filter { !failedRenders.contains(Self.renderSlot($0.ref, $0.variant)) }
            render: for (key, group) in Dictionary(grouping: renderable, by: \.ref.key) {
                guard self.library === library, !library.previewRendersHeld, let item = await library.item(key) else { continue }
                let original: URL
                do {
                    original = try await originalFile(for: key, asked: false)
                } catch DriveError.waitingForWiFi {
                    break render   // the same for every one: the next sync on Wi-Fi does them
                } catch {
                    continue
                }
                for (ref, variant) in group {
                    // An editor may have opened since (`holdPreviewRenders`).
                    if library.previewRendersHeld { break render }
                    guard let data = try? await AppPreviewRenderer().preview(of: variant, item: item, original: original) else {
                        failedRenders.insert(Self.renderSlot(ref, variant))
                        continue
                    }
                    // Changed while rendering (the editor opened it, or a sync): it's still due.
                    guard await library.variant(ref.id, of: key) == variant else { continue }
                    _ = try? await library.storePreview(data, for: ref, version: variant.settingsHash)
                }
                revision += 1
            }
            fetchingPreviews = false
            if fetchPreviewsAgain {
                fetchPreviewsAgain = false
                fetchMissingPreviews(library)
            }
        }
    }

    /// Runs `fetch` on each, four at once, refreshing the Library every eight that arrive
    /// rather than for each. Returns the ones that didn't.
    private func fetchFew<T: Sendable>(_ items: [T], _ fetch: @escaping @Sendable (T) async -> Bool) async -> [T] {
        var arrived = 0
        var missed: [T] = []
        await withTaskGroup(of: (T, Bool).self) { group in
            var next = items.makeIterator()
            func start() { if let item = next.next() { group.addTask { (item, await fetch(item)) } } }
            for _ in 0..<4 { start() }
            for await (item, ok) in group {
                if ok { arrived += 1 } else { missed.append(item) }
                if ok, arrived % 8 == 0 { revision += 1 }
                start()
            }
        }
        if arrived % 8 != 0 { revision += 1 }
        return missed
    }

    /// Renders previews for variants other devices changed, one at a time in the background,
    /// from the original when it's on this iPhone (else they wait, showing the old preview).
    private func renderDuePreviews(_ library: KeepersLibrary) {
        guard !renderingPreviews else { renderPreviewsAgain = true; return }
        renderingPreviews = true
        Task {
            if await !library.previewsDue.isEmpty {
                await library.renderDuePreviews(with: AppPreviewRenderer())
                revision += 1
            }
            renderingPreviews = false
            if renderPreviewsAgain {
                renderPreviewsAgain = false
                renderDuePreviews(library)
            }
        }
    }

    /// An editor opened (`editorOpen`). Pair with `editorClosed`.
    func editorOpened() {
        editorsOpen += 1
        if renderHold == nil { renderHold = library?.holdPreviewRenders() }
        if !editorOpen { editorOpen = true }
    }

    /// An editor closed: once it's the last, the Library may reload. Previews stay held back
    /// until `catchUpPreviews` (the editor may still be storing its own: `storingPreview`).
    func editorClosed() {
        editorsOpen = max(0, editorsOpen - 1)
        if editorsOpen == 0 { editorOpen = false }
    }

    /// Closed editors still storing their previews: the hold lasts until every one has.
    private var previewsStoring = 0

    /// A closed editor is storing its preview. Pair with `previewStored`, then `catchUpPreviews`.
    func storingPreview() { previewsStoring += 1 }

    func previewStored() { previewsStoring = max(0, previewsStoring - 1) }

    /// The editors are done: the previews held back render now rather than at the next sync.
    func catchUpPreviews() {
        guard !editorOpen, previewsStoring == 0 else { return }
        renderHold = nil
        guard let library else { return }
        fetchMissingPreviews(library)
        renderDuePreviews(library)
    }

    // MARK: Originals

    /// The keeper's original as a file on this iPhone: the staged copy while it uploads, the
    /// downloaded copy, else fetched from Google Drive now (`progress` 0…1). A download cut
    /// short continues from what arrived next time.
    /// `asked`: the owner is waiting for it; otherwise (a missing preview) the download follows
    /// "Use Cellular Data".
    func originalFile(for key: String, asked: Bool = true,
                      progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> URL {
        guard let library, let item = await library.item(key) else { throw LibraryExporting.ExportError.notInLibrary }
        if let url = await library.originalURL(of: key), FileManager.default.fileExists(atPath: url.path) {
            recordCamera(item, from: url, in: library)
            return url
        }
        guard let driveStore else { throw LibraryExporting.ExportError.originalMissing }
        let url = try await driveStore.downloadOriginal(named: item.original.fileName, of: item, asked: asked, progress: progress)
        recordCamera(item, from: url, in: library)
        revision += 1
        return url
    }

    /// A keeper from before camera details were kept, its original here now: record them
    /// (in the background; the Library refreshes only if something was recorded).
    private func recordCamera(_ item: KeeperItem, from original: URL, in library: KeepersLibrary) {
        guard item.camera == nil else { return }
        Task {
            if await library.recordCamera(of: item.key, from: original) != nil { changed() }
        }
    }

    /// Where the Drive store keeps downloaded originals (Caches: iOS may clear it).
    nonisolated static var driveCacheURL: URL {
        URL.cachesDirectory.appendingPathComponent("LibraryDrive", isDirectory: true)
    }

    /// Developer: removes downloaded originals, as iOS does when it clears caches, to check
    /// they're fetched again. Originals still uploading are in staging, so they're untouched.
    func clearDownloadedOriginals() -> Int {
        let folder = Self.driveCacheURL.appendingPathComponent("Originals", isDirectory: true)
        let count = (FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.allObjects
            .compactMap { $0 as? URL }.filter { !$0.hasDirectoryPath && $0.pathExtension.lowercased() != "part" }.count) ?? 0
        try? FileManager.default.removeItem(at: folder)
        revision += 1
        return count
    }

    // MARK: Foreground and background

    /// Leaving the foreground: stop polling, hand Drive uploads to iOS (BackgroundUploads),
    /// and save, inside a background task so iOS gives it the few seconds it needs.
    func enterBackground() {
        stopPolling()
        let app = UIApplication.shared
        var id = UIBackgroundTaskIdentifier.invalid
        id = app.beginBackgroundTask(withName: "Keepers Library") { app.endBackgroundTask(id) }
        inOrder {
            if let driveStore = self.driveStore { await BackgroundUploads.shared.handOver(from: driveStore) }
            await self.save()
            app.endBackgroundTask(id)
        }
    }

    /// Back in front: take uploads back from the background (the store's own are faster),
    /// then sync now and every minute.
    func enterForeground() {
        inOrder {
            await BackgroundUploads.shared.takeBack()
            // Coming back gets the grace for a failure again, even after a long outage.
            self.syncFailures = 0
            self.startPolling()
        }
    }

    /// Runs `work` after whatever leaving or coming back is still under way.
    private func inOrder(_ work: @escaping @MainActor () async -> Void) {
        let previous = lifecycle
        lifecycle = Task {
            await previous?.value
            await work()
        }
    }

    /// A background upload finished (or failed), possibly with Keepers just launched in the
    /// background for it: ask Google what arrived (finished ones are recorded as stored, the
    /// rest stay paused for the background), clear staged copies Drive now has, and save, so
    /// it's remembered even if iOS ends the app straight after.
    func backgroundUploadEnded() async {
        if library == nil, isEnabled { open() }
        // At a background launch the Google sign-in is read asynchronously first.
        for _ in 0..<50 where driveStore == nil {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard let driveStore, let library else { return }
        let active = UIApplication.shared.applicationState == .active
        if active { await driveStore.resumeUploads() } else { _ = await driveStore.suspendUploads() }
        await library.cleanStaging()
        await save()
        await updateDriveStatus()
        await updateStoreState()
        revision += 1
    }

    /// Saves the catalog and the store's state (going to the background).
    func save() async {
        try? await library?.save()
    }
}

/// Keeps go to the Keepers library while it's on, else to Photos. Removing goes wherever the
/// keep went: library keys are `Shot.key`s, Photos ids are local identifiers.
struct AppKeepDestination: KeepDestination {
    let photos = PhotosKeepDestination()

    var name: String { AppLibrary.isEnabled ? "Keepers Library" : photos.name }

    func keep(_ frame: KeptFrame) async throws -> String {
        guard AppLibrary.isEnabled, let library = await AppLibrary.shared.library else {
            return try await photos.keep(frame)
        }
        return try await LibraryKeeping.keep(frame, into: library)
    }

    func remove(id: String, key: String) async -> Bool {
        // Kept in the library (its id is the key): only the library can remove it, never Photos.
        let libraryKeeper = id == key
        let library = AppLibrary.isEnabled ? await AppLibrary.shared.library : nil
        if let library, await library.item(key) != nil {
            // While the library is on, a keeper in it is removed there (Photos keeps any copy).
            do {
                try await library.deleteKeeper(key)
                await AppLibrary.shared.changed(originals: true)
                return true
            } catch {
                return false
            }
        }
        if libraryKeeper {
            // Gone from the library already (deleted on another device); unknown while it's closed.
            return library != nil
        }
        return await photos.remove(id: id, key: key)
    }

    func isAccessDenied(_ error: Error) -> Bool { photos.isAccessDenied(error) }
}

/// Putting a kept frame into the library.
enum LibraryKeeping {
    /// The long side of library previews (the plan's ~1920 px).
    static let previewPixels = 1920

    /// Keeps the frame's RAW as the original, with one unedited variant, and its JPEG
    /// (downscaled to a HEIC) as the main variant's preview, so the Library shows it at once.
    static func keep(_ frame: KeptFrame, into library: KeepersLibrary) async throws -> String {
        let kind: Original.Kind
        switch frame.format {
        case .raf: kind = .raf
        case .dng: kind = .dng
        case .merged: kind = .merged
        }
        let request = KeepRequest(key: frame.key, name: frame.name, captureDate: frame.date, moment: frame.moment,
                                  original: frame.raw, kind: kind, keptRAF: frame.keptRAF,
                                  settings: EditSettings(), variantName: "Original")
        let item = try await library.keep(request)
        if let preview = await Background.decode({ () -> Data? in previewHEIC(from: frame.jpeg) }) {
            _ = try? await library.storePreview(preview, for: VariantRef(key: item.key, id: item.mainVariant))
        }
        await AppLibrary.shared.changed(originals: true)
        return item.key
    }

    /// A ~1920 px HEIC of an image file (JPEG falls back if HEIC can't be written).
    nonisolated static func previewHEIC(from url: URL) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: previewPixels,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let data = NSMutableData()
        for type in [UTType.heic, .jpeg] {
            guard let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { continue }
            CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
            if CGImageDestinationFinalize(dest) { return data as Data }
            data.length = 0
        }
        return nil
    }
}

/// Export records from the Keepers library (the export itself is `LibraryExportQueue`). Each
/// export is recorded on the variant (✓, or ● once it changes).
@MainActor
enum LibraryExporting {
    enum ExportError: LocalizedError {
        case notInLibrary, originalMissing
        var errorDescription: String? {
            switch self {
            case .notInLibrary: return "It isn't in the Keepers Library any more."
            case .originalMissing: return "Its original isn't on this iPhone, and the library can't fetch it."
            }
        }
    }

    /// Records one export; the caller refreshes the Library (`AppLibrary.changed`) once for a batch.
    static func record(_ key: String, variant: UUID, destination: Destination, preset: ExportPreset) async throws {
        guard let library = AppLibrary.shared.library else { return }
        try await library.recordExport(of: key, variant: variant, destination: destination, preset: preset)
    }
}

/// The share sheet for exported files; reports whether they were actually shared.
struct ShareSheet: UIViewControllerRepresentable {
    let urls: [URL]
    let completed: (Bool) -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: urls, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, done, _, _ in completed(done) }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// Previews for variants changed on other devices: the recipe rendered from the original at
/// the preview size. Without the original it throws, and the preview stays due.
struct AppPreviewRenderer: LibraryPreviewRendering {
    struct NoOriginal: Error {}

    func preview(of variant: Variant, item: KeeperItem, original: URL?) async throws -> Data {
        guard let original else { throw NoOriginal() }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("Preview-\(UUID().uuidString).heic")
        defer { try? FileManager.default.removeItem(at: out) }
        let settings = variant.isUnedited ? nil : variant.settings
        let preset = ExportPreset(longEdge: LibraryKeeping.previewPixels, format: .heic, includeLocation: false)
        return try await Background.preview { () -> Result<Data, Error> in
            Result {
                try RecipeRender.write(original: original, settings: settings, to: out, preset: preset, quality: 0.8)
                return try Data(contentsOf: out)
            }
        }.get()
    }
}

extension LibraryKeeping {
    /// A HEIC (JPEG if HEIC can't be written) of an image, for library previews.
    nonisolated static func heic(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        for type in [UTType.heic, .jpeg] {
            guard let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { continue }
            CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
            if CGImageDestinationFinalize(dest) { return data as Data }
            data.length = 0
        }
        return nil
    }
}

/// Moving the keepers saved to Photos into the Keepers library (docs/KEEPERS-LIBRARY-PLAN.md,
/// "Migration from Photos"). One at a time, in the background; stops when asked or when the
/// library closes, and picks up where it left off (keys done are remembered per store).
/// Photos is only read, never changed.
///
/// Each keeper: its RAW copied out of Photos becomes the original; a Keepers edit becomes the
/// main variant's recipe ("Edit"); Photos' rendering of it (with the edit) becomes the preview;
/// and the photo already in Photos is recorded as an export of that variant, so it shows ✓.
/// An edit Keepers can't read (made in Photos, or by a newer Keepers) is left behind: the RAW
/// comes in unedited and it's counted in the summary.
@MainActor
final class LibraryMigration: ObservableObject {
    static let shared = LibraryMigration()

    @Published private(set) var running = false
    @Published private(set) var done = 0
    @Published private(set) var total = 0
    @Published private(set) var current: String?
    @Published private(set) var failures: [String] = []
    @Published private(set) var summary: String?
    private var task: Task<Void, Never>?

    private func doneKey(_ kind: AppLibrary.StoreKind) -> String { "library.migrated.\(kind.rawValue)" }

    private func migrated(_ kind: AppLibrary.StoreKind) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: doneKey(kind)) ?? [])
    }

    private func markMigrated(_ key: String, _ kind: AppLibrary.StoreKind) {
        var keys = migrated(kind)
        keys.insert(key)
        UserDefaults.standard.set(Array(keys), forKey: doneKey(kind))
    }

    /// Photos keepers not yet in the library, oldest first.
    func pending(_ model: CullingModel) -> [String] {
        let done = migrated(AppLibrary.shared.storeKind)
        // Library keeps (their id is the key) and keepers already in the library aren't in Photos
        // to move.
        return model.saved.filter { !done.contains($0.key) && $0.value != $0.key && !model.keptElsewhere.contains($0.key) }
            .map(\.key)
            .sorted { (model.keepers[$0]?.date ?? .distantPast, $0) < (model.keepers[$1]?.date ?? .distantPast, $1) }
    }

    func start(_ model: CullingModel) {
        guard !running, let library = AppLibrary.shared.library else { return }
        let kind = AppLibrary.shared.storeKind
        let todo = pending(model)
        guard !todo.isEmpty else { return }
        running = true
        failures = []
        summary = nil
        done = 0
        total = todo.count
        task = Task {
            var edits = 0, unedited = 0, leftBehind = 0
            for key in todo {
                guard !Task.isCancelled, AppLibrary.shared.library === library, let assetID = model.saved[key] else { break }
                current = model.keepers[key]?.name ?? CullingModel.Shot.name(fromKey: key)
                do {
                    switch try await migrate(key, assetID: assetID, model: model, library: library) {
                    case .edit: edits += 1
                    case .unedited: unedited += 1
                    case .editLeftBehind: leftBehind += 1
                    }
                    markMigrated(key, kind)
                } catch {
                    failures.append("\(current ?? key): \(error.localizedDescription)")
                }
                done += 1
                AppLibrary.shared.changed(originals: true)
            }
            var parts = ["Moved \(edits + unedited + leftBehind) of \(total)", "\(edits) with edits"]
            if leftBehind > 0 { parts.append("\(leftBehind) whose edit Keepers can't read came in unedited") }
            if !failures.isEmpty { parts.append("\(failures.count) failed") }
            if Task.isCancelled { parts.insert("Paused", at: 0) }
            summary = parts.joined(separator: " · ")
            model.camera.record("Migration: \(summary ?? "")" + (failures.isEmpty ? "" : ". " + failures.joined(separator: "; ")))
            current = nil
            running = false
            task = nil
        }
    }

    func stop() { task?.cancel() }

    private enum Outcome { case edit, unedited, editLeftBehind }

    private func migrate(_ key: String, assetID: String, model: CullingModel, library: KeepersLibrary) async throws -> Outcome {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Migrate-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = try await PhotoEditor.open(assetID: assetID, into: folder)
        let record = model.keepers[key]
        let kind: Original.Kind
        switch SaveFormat(rawValue: model.savedFormats[key] ?? "") ?? .raf {
        case .raf: kind = .raf
        case .dng: kind = .dng
        case .merged: kind = .merged
        }
        let request = KeepRequest(key: key, name: record?.name ?? CullingModel.Shot.name(fromKey: key),
                                  captureDate: record?.date ?? session.asset.creationDate, moment: record?.moment,
                                  original: session.raw, kind: kind, settings: EditSettings(), variantName: "Original")
        let item = try await library.keep(request)
        let main = item.mainVariant

        // The Keepers edit becomes the recipe (unless the variant was already edited here).
        let outcome: Outcome
        if let settings = session.settings {
            if await library.variant(main, of: key)?.isUnedited == true {
                try await library.updateVariant(main, of: key, name: "Edit", settings: settings)
            }
            outcome = .edit
        } else {
            outcome = session.hasOtherEdit || session.hasNewerEdit ? .editLeftBehind : .unedited
        }

        // Photos' rendering, edit included, as the preview.
        var rendered: UIImage?
        await AssetImageLoader.load(session.asset, pixels: CGFloat(LibraryKeeping.previewPixels), contentMode: .aspectFit) {
            rendered = $0
        }
        if let cg = rendered?.cgImage, let data = await Background.decode({ LibraryKeeping.heic(cg) }) {
            _ = try? await library.storePreview(data, for: VariantRef(key: key, id: main))
        }

        // The photo in Photos counts as an export of the variant as it is now (✓, not ●).
        let photos = Destination.photos(localIdentifier: assetID)
        if await library.variant(main, of: key)?.exports.contains(where: { $0.destination == photos }) != true {
            try await library.recordExport(of: key, variant: main, destination: photos, preset: .standard)
        }
        return outcome
    }
}
