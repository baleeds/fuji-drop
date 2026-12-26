import Combine
import Foundation
import ImageIO
import Network
import UniformTypeIdentifiers

/// What the library session needs from the app it runs in (iPhone or Mac).
@MainActor
public protocol LibrarySessionHost: AnyObject {
    /// The app is in front: the store's own uploads run, and a network change syncs.
    var isActive: Bool { get }
    /// Running in the background (iOS woke Lightsmith for a finished upload).
    var isInBackground: Bool { get }
    /// This device's name, recorded on what it writes.
    var deviceName: String { get }
    /// The local store's folder, ready to use, or nil when there's none yet (on the Mac, until
    /// one is picked). Throws when it can't be made.
    func localFolder() throws -> URL?
    /// Leaving the foreground: hand unfinished Drive uploads to the system (iPhone).
    func handOverUploads(from store: DriveStore) async
    /// The name of the catalog folder for the local store at `folder` (Application Support/
    /// Library/<name>). One per folder when the owner can pick several (the Mac), so two
    /// libraries never share a catalog; "Local" on the iPhone, which has one folder.
    func localCatalogName(for folder: URL) -> String
    /// Back in front, or signing out: take them back.
    func takeBackUploads() async
    /// Asks for time to finish leaving the foreground; call what it returns when done.
    func beginBackgroundWork(_ name: String) -> () -> Void
    /// This device may measure photos for the index now (`LibraryIndexer`). Ask again with
    /// `LibrarySession.indexingChanged()` when it changes.
    var indexesLibrary: Bool { get }
}

public extension LibrarySessionHost {
    func localCatalogName(for folder: URL) -> String { "Local" }
    func handOverUploads(from store: DriveStore) async {}
    func takeBackUploads() async {}
    func beginBackgroundWork(_ name: String) -> () -> Void { {} }
    var indexesLibrary: Bool { false }
}

/// The Lightsmith Library open on this device (docs/LIBRARY-FORMAT-PLAN.md): where keeps go.
/// Always on once the first-run choice is made; one of two stores for now:
/// - **Local folder** (`FolderStore`): a folder on this device, from `LibrarySessionHost.localFolder()`.
/// - **Google Drive**: `Lightsmith Library` in My Drive, through the Drive API (`DriveStore`), after
///   signing in with Google.
/// Each store has its own catalog (Application Support/Library/<store>), so switching never
/// mixes them. The iPhone and the Mac each wrap this with what only they do (`LibrarySessionHost`).
@MainActor
public final class LibrarySession: ObservableObject {
    public enum StoreKind: String, CaseIterable, Sendable {
        case local, drive
    }

    /// Set once the owner has chosen where the library lives (first run); the library is
    /// always on from then. (The key is from when it was a Developer switch.)
    public nonisolated static let enabledKey = "library.enabled"
    public nonisolated static let storeKey = "library.store"
    public nonisolated static let clientIDKey = "library.driveClientID"
    public nonisolated static let cellularKey = "library.cellular"
    /// "Use Cellular Data", read from any thread (the Drive store asks per chunk).
    public nonisolated static var usesCellular: Bool { UserDefaults.standard.bool(forKey: cellularKey) }

    private let host: LibrarySessionHost

    /// Open while the library is on (and, for Google Drive, signed in).
    @Published public private(set) var library: LightsmithLibrary? {
        didSet {
            guard library !== oldValue else { return }
            feed.open(library)
            indexer.open(library)
        }
    }
    /// The library as the Library screens show it, from the database's mirror.
    public let feed = LibraryFeed()
    /// Measures the library's photos for the index.
    public let indexer = LibraryIndexer()
    @Published public private(set) var storeKind: StoreKind
    /// Why it couldn't open or sync, for Settings.
    @Published public private(set) var openError: String?
    /// Bumped whenever the library changes here (a keep, a delete, a sync), for views.
    @Published public private(set) var revision = 0 {
        didSet {
            feed.changed()
            indexer.changed()
        }
    }
    /// Goes up when a sync brings presets another device changed (the Presets lists reload).
    @Published public private(set) var presetsRevision = 0
    /// Goes up when a sync brings refined stocks another device made, changed or deleted (the
    /// editors' stock grids reload).
    @Published public private(set) var refinedStocksRevision = 0
    /// Goes up when a sync brings a Shuffle day another device wrote (the Shuffle card reloads).
    @Published public private(set) var shuffleRevision = 0
    /// An editor is open: the editor runs alone. No previews render from originals (any
    /// photo's: `LightsmithLibrary.holdPreviewRenders`) and the Library doesn't reload behind it
    /// (`LibraryModel`); both catch up when it closes.
    @Published public private(set) var editorOpen = false
    /// Editors open (normally one; a second may open before the last finished closing).
    private var editorsOpen = 0
    private var renderHold: LightsmithLibrary.PreviewRenderHold?
    @Published public private(set) var driveSignedIn = false
    /// "Use Cellular Data": originals go up and down on cellular too. Off: they wait for
    /// Wi-Fi (records and previews always sync). Low Data Mode always waits.
    @Published public var useCellular = LibrarySession.usesCellular {
        didSet {
            UserDefaults.standard.set(useCellular, forKey: Self.cellularKey)
            if useCellular { Task { await sync() } }
        }
    }
    /// The network as the system describes it, for whether originals may go now.
    public struct NetworkState: Equatable, Sendable {
        public var expensive = false
        public var constrained = false
    }
    @Published public private(set) var network = NetworkState()
    private let pathMonitor = NWPathMonitor()
    /// Originals are waiting because of the network: cellular with the setting off, or Low
    /// Data Mode.
    public var waitingForWiFi: Bool {
        originalsWaiting > 0 && storeKind == .drive && (network.constrained || (network.expensive && !useCellular))
    }
    @Published public private(set) var driveStatus: String?
    @Published public var driveClientID: String {
        didSet { UserDefaults.standard.set(driveClientID, forKey: Self.clientIDKey); makeAuth() }
    }
    public private(set) var driveAuth: DriveAuth?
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
    @Published public private(set) var lastSync: Date?
    /// What the last sync brought from other devices, for an open editor.
    public struct RemoteChanges: Equatable, Sendable {
        public var serial = 0
        /// Photos changed or removed.
        public var keys: Set<String> = []
        public var variants: Set<VariantRef> = []
    }
    @Published public private(set) var remoteChanges = RemoteChanges()
    /// The library just opened hasn't finished its first sync yet: an empty Library may only
    /// mean its photos are still coming (a new device, a reinstall).
    @Published public private(set) var firstSyncPending = false

    /// Why the store can't take or give files right now, for the Library's banner.
    public enum StoreProblem: Equatable, Sendable {
        /// Google sign-in is missing or was refused.
        case signedOut
        /// Google Drive has no room: originals wait on this device.
        case full
        /// Can't open or sync (offline, folder gone): the reason.
        case unavailable(String)
    }
    @Published public private(set) var storeProblem: StoreProblem?
    /// Originals kept here that the store doesn't have yet.
    @Published public private(set) var originalsWaiting = 0
    private var renderingPreviews = false
    /// Asked for while one ran (the editor closed): runs again after it.
    private var renderPreviewsAgain = false
    /// Previews that couldn't be made from an original that is here (a damaged file): not
    /// tried again until Lightsmith restarts or the recipe changes.
    private var failedRenders = Set<String>()
    private static func renderSlot(_ ref: VariantRef, _ variant: Variant) -> String {
        "\(ref.key)/\(ref.id)/\(variant.settingsHash)"
    }
    private var fetchingPreviews = false
    private var fetchPreviewsAgain = false
    /// The phone keeps a small preview of every photo and full ones only for the gallery; the
    /// Mac keeps every full one.
    public nonisolated static var previewTiers: PreviewTiers {
        #if os(iOS)
        .capped
        #else
        PreviewTiers()
        #endif
    }
    /// A new store problem being checked again before the banner shows it.
    private var confirmingProblem: Task<Void, Never>?
    /// How often to look for other devices' changes while Lightsmith is open (Google Drive only:
    /// a local folder has no other devices). One change-feed request each time.
    public static let pollInterval: Duration = .seconds(60)

    /// While the app is in front: syncs now, then every `pollInterval`.
    public func startPolling() {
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

    public func stopPolling() {
        poller?.cancel()
        poller = nil
    }

    /// Application Support/Library/<name>: the Drive store's catalog ("Drive"), or a local
    /// folder's (`LibrarySessionHost.localCatalogName`).
    public nonisolated static func catalogURL(_ kind: StoreKind, name: String? = nil) -> URL {
        URL.applicationSupportDirectory.appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent(name ?? (kind == .local ? "Local" : "Drive"), isDirectory: true)
    }

    public init(host: LibrarySessionHost) {
        self.host = host
        try? FileManager.default.removeItem(at: Self.heldOriginalsURL)
        storeKind = StoreKind(rawValue: UserDefaults.standard.string(forKey: Self.storeKey) ?? "") ?? .local
        // Pasted in Settings, else built in (GOOGLE_CLIENT_ID in Config/Local.xcconfig).
        let pasted = UserDefaults.standard.string(forKey: Self.clientIDKey) ?? ""
        let builtIn = (Bundle.main.object(forInfoDictionaryKey: "GoogleClientID") as? String) ?? ""
        driveClientID = pasted.isEmpty ? builtIn : pasted
        makeAuth()
        indexer.setAllowed(host.indexesLibrary)
        // Photos measured: the feed's filters on what the index knows ask again.
        indexer.written = { [weak feed] in feed?.indexChanged() }
        if isEnabled { open() }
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
                if up, freed, self.host.isActive { await self.sync() }
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "Lightsmith network"))
    }

    /// Where the library lives has been chosen. Until then (a new install) keeps go to Photos
    /// and the first-run choice is shown.
    public var isEnabled: Bool { UserDefaults.standard.bool(forKey: Self.enabledKey) }

    /// The first-run choice: the library lives in `kind` from now on (Settings can change it).
    public func choose(_ kind: StoreKind) {
        storeKind = kind
        UserDefaults.standard.set(kind.rawValue, forKey: Self.storeKey)
        UserDefaults.standard.set(true, forKey: Self.enabledKey)
        objectWillChange.send()
        open()
        revision += 1
    }

    public func setStore(_ kind: StoreKind) {
        guard kind != storeKind else { return }
        close()
        storeKind = kind
        UserDefaults.standard.set(kind.rawValue, forKey: Self.storeKey)
        if isEnabled { open() }
        revision += 1
    }

    /// The local folder changed (the Mac picked another): opens it in place of the last.
    public func reopenLocal() {
        guard storeKind == .local else { return }
        close()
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
        // its catalog on this device, instead of showing nothing until a hop says it can.
        driveSignedIn = storage.load() != nil
        if driveSignedIn, isEnabled, storeKind == .drive, library == nil { open() }
    }

    private func open() {
        guard library == nil else { return }
        defer { Task { await updateStoreState() } }
        do {
            var folder: URL?
            if storeKind == .local {
                folder = try host.localFolder()
                guard folder != nil else {
                    openError = "Choose a folder for the library."
                    return
                }
            }
            let catalog = Self.catalogURL(storeKind, name: folder.map { host.localCatalogName(for: $0) })
            let device = try DeviceID.local(in: catalog, name: host.deviceName)
            let store: LibraryStore
            switch storeKind {
            case .local:
                guard let folder else { return }
                store = FolderStore(folder: LibraryFolder(root: folder),
                                    stateDirectory: LightsmithLibrary.syncDirectory(in: catalog))
            case .drive:
                guard let auth = driveAuth, driveSignedIn else {
                    openError = "Sign in with Google to use the library in Google Drive."
                    return
                }
                let drive = DriveStore(auth: auth, stateDirectory: LightsmithLibrary.syncDirectory(in: catalog),
                                       cacheDirectory: Self.driveCacheURL,
                                       cellular: { LibrarySession.usesCellular })
                driveStore = drive
                store = drive
            }
            LaunchTimeline.mark("library opening")
            library = try LightsmithLibrary(store: store, catalogDirectory: catalog, device: device, tiers: Self.previewTiers)
            LaunchTimeline.mark("library open")
            if editorsOpen > 0 { renderHold = library?.holdPreviewRenders() }
            firstSyncPending = true
            openError = nil
            // Opened in the background (iOS woke Lightsmith for a finished upload): iOS's
            // transfers carry the uploads, so the store's own stay stopped.
            let background = host.isInBackground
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
    public func signInWithGoogle(_ authenticate: (URL, String) async throws -> URL) async {
        guard let auth = driveAuth else { openError = "Paste Lightsmith's iOS client ID first."; return }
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

    /// Signs out and forgets this account's library on this device (catalog, sync state,
    /// downloaded originals), so another account starts clean. Uploads stop. Originals kept
    /// here and not yet in Drive stay in the catalog's Staging folder.
    public func signOutOfGoogle() async {
        stopPolling()
        if let driveStore {
            await driveStore.pauseUploads()
            await driveStore.waitForUploads()
        }
        await host.takeBackUploads()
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
    public nonisolated static func forgetDriveLibrary() {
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
    public func sync() async {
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
        if let driveStore, host.isActive { await driveStore.resumeUploads() }
        // The Library reloads only when something changed (a poll that found nothing doesn't).
        var changed = lastSync == nil
        syncRetry?.cancel()
        do {
            // A long catch-up (another device's import) shows as it goes.
            let report = try await library.reconcile(arrived: { [weak self] _ in await self?.photosArrived(in: library) })
            syncFailures = 0
            if openError != nil { openError = nil; changed = true }
            if !(report.added.isEmpty && report.updated.isEmpty && report.removed.isEmpty) {
                changed = true
                remoteChanges = RemoteChanges(serial: remoteChanges.serial + 1,
                                              keys: Set(report.updated + report.removed),
                                              variants: Set(report.changedVariants))
                if let driveStore { _ = try? await driveStore.writeSnapshot() }
            }
            if !report.changedPresets.isEmpty { presetsRevision += 1 }
            if !report.changedRefinedStocks.isEmpty { refinedStocksRevision += 1 }
            if !report.changedShuffleDays.isEmpty { shuffleRevision += 1 }
            if report.indexRowsRead > 0 {
                // Another device's index rows: filters ask again, and fewer photos may be due here.
                feed.indexChanged()
                indexer.changed()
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
        if changed || originalsWaiting != waiting {
            feed.changed(everything: true)
            revision += 1
        }
        // Still "getting your library" while a failed first sync is being tried again.
        if firstSyncPending, !syncIsRetrying, library === self.library { firstSyncPending = false }
    }

    /// Photos a sync took in before it ended: the Library shows them, and their previews come.
    private func photosArrived(in library: LightsmithLibrary) {
        guard self.library === library else { return }
        revision += 1
        fetchMissingPreviews(library)
    }

    /// The last sync failed and another try is coming: not a problem to show yet.
    private var syncIsRetrying: Bool { syncFailures > 0 && syncFailures <= Self.retryDelays.count }

    /// Works out the banner's problem and the waiting count from the last errors.
    public func updateStoreState() async {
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

    public func updateDriveStatus() async {
        guard let driveStore else { driveStatus = nil; return }
        let uploads = await driveStore.pendingUploads().count
        var parts: [String] = []
        if uploads > 0 { parts.append(uploads == 1 ? "1 original uploading" : "\(uploads) originals uploading") }
        if let error = await driveStore.lastUploadError { parts.append("Upload: \(error.localizedDescription)") }
        if let error = await driveStore.lastSyncError { parts.append("Sync: \(error.localizedDescription)") }
        driveStatus = parts.isEmpty ? "Up to date" : parts.joined(separator: " · ")
    }

    /// Find original: `file` (picked by the owner) is the photo's original; it goes back into
    /// the library and up to the store.
    public func relinkOriginal(of key: String, from file: URL) async throws {
        guard let library else { throw LibraryOriginalError.notInLibrary }
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        try await library.relinkOriginal(of: key, from: file)
        await library.originalChanged(of: key)
        await updateStoreState()
        revision += 1
    }

    /// The library changed here. `originals`: a keep or delete, which changes what waits to upload.
    public func changed(originals: Bool = false) {
        revision += 1
        if originals { Task { await updateStoreState() } }
    }

    /// Downloads the shared previews of photos that have none here (a new device or a
    /// reinstall, keeps from another device), newest first, a few at once, refreshing the
    /// Library as they arrive.
    private func fetchMissingPreviews(_ library: LightsmithLibrary) {
        guard !fetchingPreviews else { fetchPreviewsAgain = true; return }
        fetchingPreviews = true
        Task {
            // Previews this device has but the store never got (a lost send): send them.
            await library.sendMissingSharedPreviews()
            // A library from before small previews: made from the full ones here, once.
            if await library.makeSmallPreviews() > 0 { revision += 1 }
            _ = await fetchFew(await library.missingPreviews()) { await library.fetchSharedPreview(of: $0) }
            // Variants besides the main one: their own previews from the store when the feed
            // says it has them for their recipe as it is (no request otherwise); the rest are
            // made here (below).
            var refs = await fetchFew(await library.variantsMissingPreviews()) { await library.fetchVariantPreview($0) }
            // Previews only this device can make, from the original (downloaded once per photo),
            // sent up for other devices: photos with none anywhere, and those variants.
            for key in await library.previewlessPhotos() {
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
                    let masks = await library.masks(for: variant, of: key, original: original, background: true)
                    if library.previewRendersHeld { break render }
                    // The masks it needs aren't to be had (the renderer would measure its own): later
                    // when the photo's saved ones aren't here yet; not again this session when
                    // measuring them failed.
                    if masks == nil, library.needsMasks(variant, original: original) {
                        if item.measurements == nil { failedRenders.insert(Self.renderSlot(ref, variant)) }
                        continue
                    }
                    // Nor its brushes' pixels (not fetched yet): later.
                    if !library.hasDrawn(variant) { continue }
                    // After the masks: measuring or baking them may have saved the photo's record.
                    let version = await library.previewVersion(variant, of: key)
                    guard let data = try? await LibraryPreviewRenderer().preview(of: variant, item: item, original: original,
                                                                                  masks: masks) else {
                        failedRenders.insert(Self.renderSlot(ref, variant))
                        continue
                    }
                    // Changed while rendering (the editor opened it, a sync, or Regenerate's new
                    // masks): it's still due.
                    guard await library.variant(ref.id, of: key) == variant,
                          await library.previewVersion(variant, of: key) == version else { continue }
                    _ = try? await library.storePreview(data, for: ref, version: variant.settingsHash)
                }
                revision += 1
            }
            // Photos shared before small previews were: their small copies, a batch at a time.
            await library.sendMissingSmallPreviews()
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
    /// from the original when it's on this device (else they wait, showing the old preview).
    private func renderDuePreviews(_ library: LightsmithLibrary) {
        guard !renderingPreviews else { renderPreviewsAgain = true; return }
        renderingPreviews = true
        Task {
            if await !library.previewsDue.isEmpty {
                await library.renderDuePreviews(with: LibraryPreviewRenderer())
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
    public func editorOpened() {
        editorsOpen += 1
        pauseIndexing()
        if renderHold == nil { renderHold = library?.holdPreviewRenders() }
        if !editorOpen { editorOpen = true }
    }

    /// An editor closed: once it's the last, the Library may reload. Previews stay held back
    /// until `catchUpPreviews` (the editor may still be storing its own: `storingPreview`).
    public func editorClosed() {
        editorsOpen = max(0, editorsOpen - 1)
        if editorsOpen == 0 {
            editorOpen = false
            pauseIndexing()
        }
    }

    /// Whether this device may index changed (`LibrarySessionHost.indexesLibrary`).
    public func indexingChanged() {
        indexer.setAllowed(host.indexesLibrary)
    }

    /// Closed editors still storing their previews: the hold lasts until every one has.
    private var previewsStoring = 0

    /// A closed editor is storing its preview. Pair with `previewStored`, then `catchUpPreviews`.
    public func storingPreview() {
        previewsStoring += 1
        pauseIndexing()
    }

    public func previewStored() {
        previewsStoring = max(0, previewsStoring - 1)
        pauseIndexing()
    }

    /// A Library grid or feed (`scroller`, one per view) started or stopped scrolling: indexing
    /// waits while any scrolls, so it never costs a frame.
    public func libraryScrolling(_ scrolling: Bool, scroller: UUID) {
        let changed = scrolling ? scrollers.insert(scroller).inserted : scrollers.remove(scroller) != nil
        if changed { pauseIndexing() }
    }

    private var scrollers = Set<UUID>()

    /// Indexing waits while an editor is open, while a closed one stores its preview (the
    /// photo's preview isn't yet its edit's), and while a Library grid scrolls.
    private func pauseIndexing() {
        indexer.setPaused(editorsOpen > 0 || previewsStoring > 0 || !scrollers.isEmpty)
    }

    /// The editors are done: the previews held back render now rather than at the next sync.
    public func catchUpPreviews() {
        guard !editorOpen, previewsStoring == 0 else { return }
        renderHold = nil
        guard let library else { return }
        fetchMissingPreviews(library)
        renderDuePreviews(library)
    }

    // MARK: Originals

    /// The photo's original as a file on this device: the staged copy while it uploads, the
    /// downloaded copy, else fetched from Google Drive now (`progress` 0…1). A download cut
    /// short continues from what arrived next time.
    /// `asked`: the owner is waiting for it; otherwise (a missing preview) the download follows
    /// "Use Cellular Data". `holding`: read for as long as an editor is open, so a staged copy
    /// comes as a link that outlives it (`held`). `refreshing` false: a download doesn't refresh
    /// the Library (a paste or preset fetching many, which refreshes once when done).
    public func originalFile(for key: String, asked: Bool = true, holding: Bool = false, refreshing: Bool = true,
                             progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> URL {
        guard let library, let item = await library.item(key) else { throw LibraryOriginalError.notInLibrary }
        if let (url, staged) = await library.originalLocation(of: key), FileManager.default.fileExists(atPath: url.path) {
            recordCamera(item, from: url, in: library)
            return staged && holding ? Self.held(url, key: key) : url
        }
        guard let driveStore else { throw LibraryOriginalError.originalMissing }
        let url = try await driveStore.downloadOriginal(named: item.original.fileName, of: item, asked: asked, progress: progress)
        recordCamera(item, from: url, in: library)
        await library.originalChanged(of: key)
        if refreshing { revision += 1 }
        return url
    }

    /// A photo from before camera details were kept, its original here now: record them
    /// (in the background; the Library refreshes only if something was recorded).
    private func recordCamera(_ item: LibraryPhotoItem, from original: URL, in library: LightsmithLibrary) {
        guard item.camera == nil else { return }
        Task {
            if await library.recordCamera(of: item.key, from: original) != nil { changed() }
        }
    }

    /// A staged original is removed once its upload is done (`LightsmithLibrary.cleanStaging`),
    /// which would pull it from under an editor that opened it (every decode after failing):
    /// handed out instead as a hard link in `heldOriginalsURL`, which outlives it (no copy, no
    /// extra space until the staged one goes). The link already there is kept if it's to this
    /// very file. The staged file itself if the link fails.
    nonisolated static func held(_ url: URL, key: String) -> URL {
        let fm = FileManager.default
        let folder = heldOriginalsURL.appendingPathComponent(LibraryCoding.digest(key), isDirectory: true)
        let target = folder.appendingPathComponent(url.lastPathComponent)
        func file(_ u: URL) -> Int? { (try? fm.attributesOfItem(atPath: u.path))?[.systemFileNumber] as? Int }
        if let held = file(target), held == file(url) { return target }
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try? fm.removeItem(at: target)
            try fm.linkOrCopy(url, to: target)
            return target
        } catch {
            return url
        }
    }

    /// Where `held` links go: temporary, emptied at each launch.
    nonisolated static var heldOriginalsURL: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("HeldOriginals", isDirectory: true)
    }

    /// Where the Drive store keeps downloaded originals (Caches: the system may clear it).
    public nonisolated static var driveCacheURL: URL {
        URL.cachesDirectory.appendingPathComponent("LibraryDrive", isDirectory: true)
    }

    /// Developer: removes downloaded originals, as iOS does when it clears caches, to check
    /// they're fetched again. Originals still uploading are in staging, so they're untouched.
    public func clearDownloadedOriginals() -> Int {
        let folder = Self.driveCacheURL.appendingPathComponent("Originals", isDirectory: true)
        let count = (FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.allObjects
            .compactMap { $0 as? URL }.filter { !$0.hasDirectoryPath && $0.pathExtension.lowercased() != "part" }.count) ?? 0
        try? FileManager.default.removeItem(at: folder)
        if let library { Task { await library.originalsChanged(); revision += 1 } }
        revision += 1
        return count
    }

    // MARK: Foreground and background

    /// Leaving the foreground: stop polling, hand Drive uploads to the system (iPhone), and
    /// save, inside a background task so the system gives it the few seconds it needs.
    public func enterBackground() {
        stopPolling()
        let end = host.beginBackgroundWork("Lightsmith Library")
        inOrder {
            if let driveStore = self.driveStore { await self.host.handOverUploads(from: driveStore) }
            await self.save()
            end()
        }
    }

    /// Back in front: take uploads back from the background (the store's own are faster),
    /// then sync now and every minute.
    public func enterForeground() {
        inOrder {
            await self.host.takeBackUploads()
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

    /// A background upload finished (or failed), possibly with Lightsmith just launched in the
    /// background for it: ask Google what arrived (finished ones are recorded as stored, the
    /// rest stay paused for the background), clear staged copies Drive now has, and save, so
    /// it's remembered even if iOS ends the app straight after.
    public func backgroundUploadEnded() async {
        if library == nil, isEnabled { open() }
        // At a background launch the Google sign-in is read asynchronously first.
        for _ in 0..<50 where driveStore == nil {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard let driveStore, let library else { return }
        if host.isActive { await driveStore.resumeUploads() } else { _ = await driveStore.suspendUploads() }
        await library.cleanStaging()
        await save()
        await updateDriveStatus()
        await updateStoreState()
        feed.changed(everything: true)
        revision += 1
    }

    /// Saves the catalog and the store's state (going to the background).
    public func save() async {
        try? await library?.save()
    }
}

/// A photo's original can't be had.
public enum LibraryOriginalError: LocalizedError {
    case notInLibrary, originalMissing
    public var errorDescription: String? {
        switch self {
        case .notInLibrary: return "It isn't in the Lightsmith Library any more."
        #if os(iOS)
        case .originalMissing: return "Its original isn't on this iPhone, and the library can't fetch it."
        #else
        case .originalMissing: return "Its original isn't on this Mac, and the library can't fetch it."
        #endif
        }
    }
}

/// Putting a kept frame into the library.
public enum LibraryKeeping {
    /// The long side of library previews (the plan's ~1920 px).
    public static let previewPixels = 1920

    /// Keeps the frame's RAW as the original, with one unedited variant, and its JPEG
    /// (downscaled to a HEIC) as the main variant's preview, so the Library shows it at once.
    /// The caller tells the session (`LibrarySession.changed(originals: true)`).
    public static func keep(_ frame: KeptFrame, into library: LightsmithLibrary) async throws -> String {
        let kind: Original.Kind
        switch frame.format {
        case .raf: kind = .cameraRAW(frame.raw)
        case .dng: kind = .dng
        case .merged: kind = .merged
        }
        let request = KeepRequest(key: frame.key, name: frame.name, captureDate: frame.date, moment: frame.moment,
                                  original: frame.raw, kind: kind, keptRAF: frame.keptRAF,
                                  settings: EditSettings(), variantName: "Original")
        let item = try await library.keep(request)
        // What culling measured, as the index's first row of the photo.
        if let seed = frame.seed, let main = await library.variant(item.mainVariant, of: item.key),
           let row = PhotoAnalysis.seed(key: item.key, change: LibraryListing.VariantEntry.change(of: main),
                                        device: library.device.id.uuidString, score: seed.score, print: seed.print) {
            try? library.database.write(row)
        }
        if let preview = await Background.decode({ () -> Data? in previewHEIC(from: frame.jpeg) }) {
            _ = try? await library.storePreview(preview, for: VariantRef(key: item.key, id: item.mainVariant))
        }
        return item.key
    }

    /// A HEIC of an image file, `pixels` on its long side (JPEG falls back if HEIC can't be written).
    public nonisolated static func previewHEIC(from url: URL, pixels: Int = previewPixels) -> Data? {
        CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { previewHEIC(of: $0, pixels: pixels) }
    }

    /// `previewHEIC(from:)` of an image's bytes.
    public nonisolated static func previewHEIC(from data: Data, pixels: Int = previewPixels) -> Data? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap { previewHEIC(of: $0, pixels: pixels) }
    }

    private nonisolated static func previewHEIC(of source: CGImageSource, pixels: Int) -> Data? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return heic(image)
    }

    /// A HEIC (JPEG if HEIC can't be written) of an image, for library previews.
    public nonisolated static func heic(_ image: CGImage) -> Data? {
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

/// Previews for variants changed on other devices: the recipe rendered from the original at
/// the preview size. Without the original it throws, and the preview stays due.
public struct LibraryPreviewRenderer: LibraryPreviewRendering {
    public struct NoOriginal: Error {}

    public init() {}

    public func preview(of variant: Variant, item: LibraryPhotoItem, original: URL?, masks: EditMasks?) async throws -> Data {
        guard let original else { throw NoOriginal() }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("Preview-\(UUID().uuidString).heic")
        defer { try? FileManager.default.removeItem(at: out) }
        let settings = variant.isUnedited ? nil : variant.settings
        let preset = ExportPreset(longEdge: LibraryKeeping.previewPixels, format: .heic, includeLocation: false)
        return try await Background.preview { () -> Result<Data, Error> in
            Result {
                try RecipeRender.write(original: original, settings: settings, masks: masks, to: out, preset: preset, quality: 0.8)
                return try Data(contentsOf: out)
            }
        }.get()
    }
}
