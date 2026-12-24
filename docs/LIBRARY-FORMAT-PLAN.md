# Lightsmith owns the library (draft, Dec 3, 2026; storage reworked Dec 2)

Today a keeper *is* a Photos asset: RAW+JPEG saved as one asset (`PhotoSaver.savePair`), edits
written back as a Photos edit (`PhotoEditor.commit`: `PHAdjustmentData` plus a full-size render).
Apple Photos handles that as one photo with history, but Google Photos backs up every new render
as another photo and never sees the RAF. Photos also allows one edit per photo, so there's no room
for variants.

This plan moves the library into Lightsmith:

- Originals and edit recipes live in a **library store** the owner chooses: a **local folder**,
  **iCloud**, or **Google Drive**. Lightsmith talks to iCloud and Google Drive directly, with its
  own sync engine, not through a synced folder in Files.
- With iCloud or Google Drive, the **iPhone app and the coming Mac app share one library**.
- Finished images leave the app only by **exporting**, to Photos or the share sheet, with export
  settings.

## Decisions so far (from the owner)

- The library lives in Lightsmith. Photos becomes an export destination, not storage.
- **The owner picks one of three stores per library: Local folder, iCloud or Google Drive.**
  Everything in a library (originals, records, previews) goes to that one store; there's no
  splitting originals and records across services. (Dec 2, replacing "any synced folder,
  no Google-specific code", after the findings below.)
  - **Local folder:** a folder on this device (On My iPhone, or any folder on the Mac). Not
    shared between devices.
  - **iCloud:** CloudKit, in the owner's private database. Counts against their iCloud
    storage.
  - **Google Drive:** the Drive API with a Google sign-in. The library is a visible
    `Lightsmith Library` folder in My Drive. Counts against their Google storage.
- Google Drive is the owner's own setup (their iCloud has about 20 GB free, roughly 580
  keepers at ~34 MB each), so it gets built and proven first.
- A library can be **moved** between the three stores later.
- **Previews and edit recipes are always on the device** and included in the device's backup.
  Originals can be off the device, or missing, and the Library still works. It just shows
  that state.
- **A Mac app is coming soon.** Its UI will differ, but the **editor engine is identical**:
  the same `LightsmithKit` renders the same recipe the same way. Sharing the library is a goal,
  not a requirement: each app also works alone.
- **The Mac has the same import and culling flow**: camera over USB, card reader or folder,
  then moments, best-shot suggestions, compare, merges, and keep. The engine for that is
  shared as well, so a frame kept on either device shows as kept on the other.
- Existing keepers are migrated from Photos.
- The editor and Library load from files instead of `PHAsset`.

## Findings that changed the plan (Dec 2, owner's work iPhone)

- **Google Drive through Files doesn't work for this.** Files couldn't open Drive at all at
  first ("Content Unavailable"). Once Drive listed in Files, it was still **greyed out in the
  folder picker** (`UIDocumentPickerViewController(forOpeningContentTypes: [.folder])`), in
  both the spike and Lightsmith. The Drive app seems to let other apps open single files but not
  folders. The owner's other app that syncs to Drive "basically never fails"; it presumably
  uses the Drive API, which is what the Google Drive store now does.
- **iCloud Drive through Files is slow for many small files.** "Make 2,000 .keepers folders"
  (about 6,000 items) took a very long time to upload, and a 34 MB original queued behind them.
  A library of one folder plus two or three files per keeper would sync this slowly on a new
  device or after a move. CloudKit batches records instead (hundreds per request).
- **Storage:** the owner has ~20 GB of iCloud left. Each keeper costs about 34.4 MB
  (RAF + preview), so the store has to be a choice, with clear "store is full" handling.
- **What did work through Files (iCloud Drive, spike report 9:52 PM):** the folder bookmark came
  back after a relaunch (not stale, access granted), and the upload/download status keys
  reported correctly ("downloaded, uploaded") for two 34 MB originals and a record. Upload
  times weren't captured: the spike's log only covers the current launch.
- The work phone has a device-management profile. Nothing in its restrictions blocks Files or
  the Drive app, so it wasn't the cause above, but managed phones are worth keeping in mind.

## The shape

```
 iPhone                                              Mac
┌──────────────────────────────┐                   ┌──────────────────────────────┐
│ Local catalog (cache)        │                   │ Local catalog (cache)        │
│  index, previews, thumbnails │                   │  index, larger previews      │
│  analysis, pending writes    │                   │  analysis, pending writes    │
└──────────────┬───────────────┘                   └───────────────┬──────────────┘
               │   sync engine: outbox, change feed, merge by Stamp  │
               ▼                                                   ▼
┌──────── Library store: the truth (Local folder / iCloud / Google Drive) ─────────┐
│ Lightsmith Library/2026/2026-12-03/                                                 │
│   DSCF1234.RAF                       original, never rewritten                   │
│   DSCF1234.keepers/                                                              │
│     item.json                        name, date, moment, original, main variant  │
│     variant-7F3A….json               one recipe + its export history             │
│     variant-C21B….json                                                           │
│     preview.heic                     main variant, ~1920 px, ~0.2 MB             │
│     preview-small.heic               the same, 640 px, ~35 KB                    │
│   DSCF2729-merged.DNG                                                            │
│   DSCF2729-merged.keepers/…                                                      │
└──────────────────────────────────────────────────────────────────────────────────┘
               │ render on demand (LightsmithKit, same on both)
               ▼
   Export: Photos (new asset) · Share sheet (Google Photos, AirDrop…) · Files / Finder
```

Rules:

The diagram shows the local folder layout. iCloud and Google Drive hold the same things in
their own shape (see Technical › Stores).

1. **The store is the truth, and each device's catalog is a cache.** The catalog makes the
   app fast and lets it work offline. It's rebuilt from the store on first run, on a new
   device, and on a second device. Edits land in the local catalog first, then go to the
   store.
2. **The Library never needs the original to *show* anything.** The local catalog holds
   previews, and the store holds a shared preview of the main variant, so a new device can
   browse at once without downloading any RAWs. Originals are only needed to edit at full
   quality and to export at full size.
3. **Originals are never rewritten.** Edits change small JSON files only, so a cloud folder
   stores one copy of each original forever.
4. **Merging is per variant.** Every variant carries its own `Stamp`. Two devices only
   conflict when both change the *same* variant, and then the newest change wins. The sync
   engine merges; no store is trusted to resolve conflicts on its own.
5. **Recipes, not pixels or masks.** A recipe stores settings. Each device rebuilds masks and
   analysis itself from the original, so nothing generated by one device is trusted by
   another.

## Spike 8 results: Google Drive direct (Dec 2, owner's work iPhone, Wi-Fi)

- **Sign-in works** on the work phone: iOS OAuth client, `drive.file`, PKCE through
  `ASWebAuthenticationSession`. Access token valid ~60 min. Storage reads fine (1,039 of
  2,048 GB used). Whether refresh survives 7 days in "testing" is still to check.
- **Resumable upload in the background works.** A 34 MB original was cancelled at 3 MB,
  resumed from Google's reported offset (attempt 2) and finished with the app in the
  background, and it **keeps going with the phone locked**. Resuming works. A clean upload
  takes roughly 200 s (the owner's estimate: the 217 s run less about 20 s of pause), only
  ~0.17 MB/s against 15.8 MB/s down. **A foreground upload** (a normal `URLSession`, app open)
  took 111.9 s, 0.30 MB/s: about 1.8× the background session. A speed test on the same phone
  and network (the owner's home Wi-Fi) measured ~4 Mbps (0.5 MB/s) up, so the foreground
  upload used about 60% of it: the connection is the main limit, and iOS's background pacing
  roughly halves it again. Decision:
  the Drive store uploads originals in the foreground while Lightsmith is open and hands any
  unfinished upload to the background session (resuming from Google's offset) when it
  leaves.
- **Sign-in lasting a week** can only be checked by waiting: open the spike after Dec 10. If
  refresh fails, the OAuth app needs publishing (`drive.file` should keep review light).
- **Download is fast:** 34 MB in 2.2 s (15.8 MB/s).
- **Small records are slow to write one file at a time:** 100 in 32 s and 1,000 in 442 s with
  4 in flight, about 0.3–0.45 s each, or roughly 2–3 records a second. 5 of 1,000 failed
  with network errors (HTTP 0), likely when the app left the foreground, so writes need
  retrying (the outbox does this) and long runs need a background-safe approach.
- **Reading is fast:** listing 1,096 records took 1.3 s (2 pages); the change feed returned
  998 changes in 4.0 s.
- **What this means for the Google Drive store:**
  - Day-to-day use is fine: a keep or an edit writes one or two records.
  - Bulk writes are the problem: migrating 2,000 keepers from Photos, or moving a library to
    Drive, would take 15–25 minutes for the records alone, on top of the originals. So bulk
    jobs write `snapshot.json` first (one file holding every record, which is what a new
    device reads anyway) and trickle the per-keeper files after, and run as a resumable
    background job with a progress bar. Try 8 in flight before settling on 4.
  - New devices read the snapshot plus the change feed, as planned; per-file reads aren't
    needed.

## UX (iPhone; the Mac gets its own UI on the same model)

### First run and the library store

A setup sheet asks **Where should your library live?**

- **iCloud**: shares with the Mac app signed in to the same Apple Account. Nothing to sign
  in to. Shows the iCloud space left ("About 580 keepers fit in your 20 GB free").
- **Google Drive**: **Sign in with Google**, then shares with the Mac app signed in to the same
  Google account. The library appears in My Drive as `Lightsmith Library`. Shows the Drive space
  left.
- **On this iPhone** (Local folder): no sharing, and its only backup is the phone's backup.

Each option has one line on backup and phone space. Settings › Library shows the store and
account and offers **Move library…** (to another store, with progress, resumable) and
**Open existing library…** (a Google account or iCloud that already has one, or a folder with
Lightsmith in it from the Mac or an old phone). The Mac app has the same choices, with a Finder
folder picker for Local folder.

**Store full:** new keeps still go into staging on the device and count as kept. A Library
banner reads "Google Drive is full · 12 originals waiting" with **Manage storage** (the
service's own page) and **Move library…**.

### Keeping (the old "Save")

- The save circle in Camera mode works as before, but it **keeps** into the library instead of
  saving to Photos. Photos access is no longer needed to keep anything. It's asked for on the
  first export to Photos.
- The SaveBar reads "Keeping 4 of 12". When a photo's original is still uploading, it counts as
  kept: it's safe on the device in staging (see Technical) until the store confirms the upload.
- **Kept anywhere counts.** Plug the same card into the Mac after culling on the iPhone, and
  the frames already kept show as kept, with the same moments. Kept is matched by `Shot.key`
  (name + size), which is the same on every device.
- **Picks in progress stay on each device.** Selected-but-not-kept frames and per-card
  grouping settings are local, and only what's kept is shared. *Open:* share picks too?

### Library and viewer

Mostly unchanged: days → moments → viewer, with the edited look shown. New things:

- **Lightsmith from other devices** appear when the app comes to the foreground (keeps made on the
  Mac, edits, new variants). This happens quietly, with no banner.
- **Variant strip** under the photo in the viewer, shown only when a keeper has 2 or more
  variants. Tap to switch, long-press to rename, delete or **Make main**. The main variant is
  the one shown in the feeds, and its preview is the shared one in the store.
- **Viewer (built Dec 3):** pages through the whole day like Photos (`PhotoPager`, a paging
  collection view shared with the import viewer). The main actions float over the bottom of
  the photo; the day's keepers sit in one strip below, the shown one opened into its variants.
  Images go through `ImagePipeline` (kit): one decode per key, the photo on screen first,
  two neighbours each side fetched ahead.
- **Every variant's preview is stored (Dec 3).** Besides the keeper's shared preview (the main
  variant's), each variant's own preview is in the store, tagged with its recipe's hash
  (Drive: `Variant Previews/`; folder: `preview-<variant>.heic` beside its record). A device
  without the original shows any variant, and takes a preview only for the recipe as it is now.
  Which variants have one, and for which recipe, comes with each keeper from the store's change
  feed, so nothing is asked for that isn't there. A missing preview is made here from the
  original only once the original has reached the store, and not for a change another device
  made in the last 10 minutes (its preview comes with it).
- **Two sizes of preview (Dec 23).** Every variant has a small preview on every device
  (640 px long side, `PreviewTiers.smallPixels`; ~34 KB on average over 34 sample RAFs,
  against ~198 KB for the 1920 px one), which grids and tiles show. Full previews are kept for
  every variant on the Mac, and on the phone only for those looked at lately, the least
  recently used going past 100 MB (`PreviewTiers.capped`); the gallery, viewer and export fetch
  one from the store when it isn't here (`LightsmithLibrary.fullPreview`, `picture(of:…)`). The
  store holds a small copy of each shared preview beside it (Drive: `Small Previews/`, followed
  in the feed and kept in `snapshot.json`; folder: `preview-small.heic`), written before the
  shared preview; a device keeping only some full previews fetches the small copy where the
  store has one, else the full one, and makes its small one from it. The Mac sends the small
  copies of photos shared before them, up to 500 a sync. A library from before makes its small
  previews from its full ones once (`makeSmallPreviews`); until then the listing shows the full
  one.
- **Use Cellular Data (Dec 3).** Settings › Lightsmith Library, off by default. Off, originals'
  bytes (uploads, and downloads for making previews) wait for Wi-Fi; records and previews
  always sync, and an original the owner opens, edits or exports downloads on cellular too.
  Low Data Mode always waits. iOS refuses those requests at once on such networks
  (`allowsExpensiveNetworkAccess`), and coming back to Wi-Fi syncs straight away.
- **Status dot** per variant: none = never exported, ✓ = exported (from any device),
  ● = changed since its last export.
- **Original status** appears in the viewer's info line, never as a badge in the feeds unless
  something is wrong:

| State | Shown | What works |
|---|---|---|
| On this device | nothing | everything |
| In the cloud (not downloaded) | ☁︎ in info line | everything; edit and full-size export download first, with progress ("Getting original · 18 of 34 MB") |
| Waiting to upload | ↑ in info line; Library header "3 originals waiting to upload" | everything (staging copy is used) |
| Not arrived yet (sidecar synced, original still on its way from the other device) | ☁︎ with "Uploading from another device" | view and preview-size export |
| Missing (file gone or renamed) | ⚠︎ on tile and viewer: "Original missing" | view, export up to preview size, **edit on the preview** (banner: "Editing the preview, export limited to 1920 px"), **Find original…** (pick the file, relinks) |
| Store unavailable (signed out, token expired, bookmark broken, offline and not cached) | one Library-wide banner with **Reconnect** / **Sign in again** | browsing, preview-size export |

### Editing, drafts and variants

- **There's no Save button: edits autosave.** The editor writes the recipe a moment after each
  change and when it closes. Undo and redo cover the session. Done closes the editor. A "draft"
  is simply a variant that hasn't been exported since its last change (●).
- The editor's menu has **Duplicate as variant**, which copies the current recipe into a new
  variant and keeps editing that one, and **Reset to original**.
- Default variant names come from the look ("Classic Chrome", "B&W"), falling back to
  "Edit 2" and so on.
- Each new keeper starts with one variant from Auto, as the editor opens today.
- **The same variant changed on the other device while it's open in the editor:** a quiet bar
  reads "Changed on MacBook · Load theirs · Keep mine". Keep mine saves yours as the newest,
  and either way nothing is merged setting by setting. If the variant was deleted elsewhere,
  the bar offers **Keep as new variant**.

### Export

- **Export** in the viewer, plus **Export N** from multi-select in a day or moment. This also
  covers the Share follow-up from LIBRARY-PLAN.
- The sheet:
  - **To:** Photos · Share… · Files
  - **Size:** Full (4896 px for the X-T1) · 4096 · 2048
  - **Format:** JPEG · HEIC, with Quality High/Standard under More
  - **Include RAW:** for Photos, a RAW+JPEG asset as today; for Share and Files, the RAF as a
    second file
  - **Location:** on/off
  - **Which:** this variant · main variants · all variants (multi-select defaults to main)
  - The last settings are remembered per device. Named presets can come later.
- **Share…** renders to temporary files and opens the share sheet. Google Photos' share
  extension uploads them directly, so a Google-only flow never touches Apple Photos.
- **Exporting again to Photos** when that variant already has a Photos export made *on this
  device*: ask **Add as new** (default) or **Replace** (deletes the old asset, and iOS
  confirms). Replace isn't offered for exports made on another device. The sheet notes that
  Google Photos keeps its own copy either way.
- Full-size export needs the original, so it downloads first. If the original is missing,
  export offers preview size only.
- Batch exports run in a queue with a bar, like the SaveBar, and the screen can be left.

### Removing

- **Delete keeper** removes the original and its records from the store, so
  it's gone on every device. It also removes local previews. Exports already in Photos or
  Google Photos aren't touched.
- *Open:* is the provider's trash enough, or do we want a Lightsmith "Recently deleted"
  (originals moved to a `.trash` folder for 30 days)?

## Technical

### Where things live

| What | Where | Backup / sync |
|---|---|---|
| Originals | the store | the store (iCloud, Google Drive) or the device backup (Local folder) |
| Item and variant records, `preview.heic` | the store (shape per store, below) | as above, shared between devices |
| Local index + copies of the records | `Application Support/Library/` | device backup |
| Local previews (base + each variant) | `Application Support/Library/Previews/` | device backup (small: ~34 KB per variant; full: ~0.2 MB per variant on the Mac, up to 100 MB in all on the phone) |
| Thumbnails, analysis, masks | `Caches/Library/` | excluded; regenerated per device |
| Pending writes (records not yet in the store) | `Application Support/Library/Outbox/` | device backup |
| Sync state (CloudKit engine state, Drive page token and file IDs) | `Application Support/Library/Sync/` | device backup |
| Staging (new originals until uploaded) | `Application Support/Library/Staging/` | excluded (`isExcludedFromBackup`) |

The existing caches (`RawCache`, `PreviewCache`, `MergeCache`) stay as they are: Caches,
purgeable, camera-session working files.

### Records

```swift
/// <name>.keepers/item.json
struct LibraryPhotoItem: Codable {
    var version = 1
    let key: String                 // Shot.key (name + size): the same on every device
    var name: String                // DSCF1234 / DSCF2729-merged
    var captureDate: Date?
    var moment: String?             // first frame's key, as keepers.v1
    var original: Original
    var mainVariant: UUID
    var modified: Stamp
}
struct Original: Codable {
    var fileName: String            // beside the .keepers folder
    var kind: Kind                  // raf, dng, merged, jpeg
    var size: Int64
    var keptRAF: String?            // with DNG saves, the RAF kept beside it
}
/// <name>.keepers/variant-<id>.json
struct Variant: Codable {
    let id: UUID
    var name: String
    var settings: EditSettings      // already Codable and versioned for PHAdjustmentData
    var deleted: Bool               // marker so a sync doesn't bring it back
    var exports: [ExportRecord]
    var modified: Stamp
}
struct Stamp: Codable { var date: Date; var device: DeviceID }   // newest wins; device breaks ties
struct ExportRecord: Codable {
    var date: Date
    var device: DeviceID
    var destination: Destination    // .photos(localIdentifier) / .share / .files
    var preset: ExportPreset
    var settingsHash: String        // ● = current hash ≠ last export's (any device)
}
```

`DeviceID` is a UUID made on first launch, with a display name ("iPhone", "MacBook") for the
"Changed on…" bar. These records replace `saved.v1`, `savedFormats` and `keepers.v1`.

### Sync engine

There's no Lightsmith server. One engine in `LightsmithKit` does the bookkeeping, and a **store**
protocol does the moving. Each store implements the same small interface:

```swift
protocol LibraryStore {
    /// Changes since `token`, and a new token: records written, records deleted.
    func changes(since token: SyncToken?) async throws -> (StoreChanges, SyncToken)
    func write(_ records: [StoreRecord]) async throws -> [WriteResult]   // batched
    func delete(_ ids: [RecordID]) async throws
    /// Originals are written once and never changed. The store moves the bytes; this
    /// returns once the transfer is handed off, and `originalStatus` reports when it lands.
    func putOriginal(_ file: URL, for key: String) async throws
    func originalStatus(for key: String) async -> OriginalStatus
    func fetchOriginal(for key: String, progress: (Double) -> Void) async throws -> URL
    func space() async throws -> StoreSpace?                 // used / limit, when known
}
```

- **Write:** save the record to the local catalog and the Outbox. The engine drains the Outbox
  in batches; an entry is cleared once the store confirms it. Offline, signed out or full,
  the Outbox waits.
- **Read:** on launch, on foreground, on a push (CloudKit) and every so often while open, ask
  the store for changes since the saved token. Apply them to the catalog: newer `Stamp` wins
  per variant, a variant marked deleted removes it locally, changed variants re-render their
  local previews in the background.
- **Conflicts:** the engine always merges a record it's about to overwrite with the store's
  current copy (by variant, by `Stamp`), so two devices adding different variants to one
  keeper both survive. How each store detects "changed since I read it" is below.
- **Order of arrival:** a record can arrive before its original. That's the "Not arrived yet"
  state. When the original lands, the variant renders.
- **Previews in the store:** only the device that changes the main variant writes the
  shared `preview.heic`, at the next quiet moment. If two devices race, the newer one wins.
- **The same frame kept on both devices** before either has synced: records merge by key and
  variants from both survive, since their IDs differ. Originals are matched by key (name +
  size) and only one is kept. Keeping is idempotent: a key the store already has is adopted.
- **Staging:** a new keep is written to `Staging` first, and the staged copy is deleted once the
  store reports the original stored. For Local folder that's immediate.

### Stores

**Local folder** (On My iPhone; any folder on the Mac)

- The layout in the diagram: `<name>.keepers/` beside each original, with `item.json`,
  `variant-*.json` and `preview.heic`. Picked with the folder picker (`NSOpenPanel` on the
  Mac), kept as a security-scoped bookmark, read and written with `NSFileCoordinator`, writes
  as temporary file + replace.
- Changes: no feed. The catalog compares modification dates on launch and foreground, and uses
  `NSFilePresenter` on the Mac. Only one device uses it, so conflicts don't arise.
- Nothing to upload. If the owner points it at a folder that some other app syncs, it works as
  a folder, but sharing isn't supported (the Dec 2 findings are why).

**iCloud** (CloudKit, private database, one custom zone `Library`, `CKSyncEngine`)

- Record types: `Item` (the `LibraryPhotoItem` fields, plus the original and `preview.heic` as
  `CKAsset`s) and `Variant` (a reference to its `Item`, settings as JSON). One CloudKit record
  per variant keeps the per-variant merge natural.
- `CKSyncEngine` schedules sends and fetches, batches them, retries, receives pushes, and
  keeps its own state, which the engine saves in `Sync/`. Lightsmith handles what it reports
  back: `serverRecordChanged` (merge and resend), `quotaExceeded` (store full),
  `zoneNotFound` / account changes (reconnect).
- Originals upload through iOS's CloudKit daemon, so they continue after Lightsmith is
  suspended. Force-quitting stops them until next launch.
- Same container on the Mac (`iCloud.<prefix>.fujidrop`, same team), so both apps share it with
  no setup. The data isn't visible in Files or Finder: getting files out is Export.
- Needs the iCloud capability and a CloudKit schema deployed to production before release.

**Google Drive** (Drive API v3, `drive.file` scope)

- **Sign-in:** OAuth with PKCE through `ASWebAuthenticationSession` (or Google's sign-in
  library), refresh token in the Keychain. `drive.file` only lets Lightsmith see files it made
  (or the owner opened with it), which keeps Google's app review light. The OAuth app must be
  **published**: in "testing" status, refresh tokens can expire after 7 days (spike 8 checks).
- **Layout in My Drive:** `Lightsmith Library/` with `Originals/` (the RAF/DNG files, flat,
  `appProperties.key` = `Shot.key`), `Records/` (one JSON per keeper holding the item and all
  its variants: a few thousand small files, not three per keeper), `Previews/`, and
  `snapshot.json`. The owner can see and download originals in Drive. Files added to the folder
  by hand aren't seen (`drive.file`).
- **Changes:** the Drive change feed (`changes.list` with a saved page token) returns only what
  changed, so a launch doesn't list the library. A **new device** downloads `snapshot.json`
  (every record in one file, rewritten by whichever device has been quiet for a while, with the
  page token it was made at), then applies changes since. That avoids downloading thousands of
  record files one by one.
- **Conflicts:** Drive has no reliable compare-and-swap on writes. Before rewriting a record,
  the engine checks the file's `headRevisionId` against the one it last read; if it moved, it
  downloads, merges and writes. A race in the gap is caught by the next change-feed pass (the
  other device's change shows up and is merged back). Drive keeps revisions, so nothing is lost
  outright. Spike 8 measures how often this matters.
- **Originals:** Lightsmith manages these uploads. A resumable upload session is started with
  Google, the bytes go through a background `URLSession` (so they continue while Lightsmith is
  suspended, and iOS relaunches it in the background when they finish), and the session URI is
  saved. After a failure, a quit or a reboot, Lightsmith asks Google how much arrived and sends the
  rest from the staged file. Session URIs last about a week. Force-quitting stops transfers
  until next launch.
- **Downloads:** `files.get?alt=media`, with HTTP range requests available, so an original
  can be fetched with real progress (and resumed).
- **Rate limits:** batched writes, 4 in flight, exponential backoff on 403/429.

**Moving a library** between stores copies every original and record through the engine
(new store's `putOriginal` and `write`), resumable, with the old store left untouched until the
owner deletes it.

### One engine on iPhone and Mac

`LightsmithKit` already targets iOS 26 and macOS 15, and its tests run on the Mac. Only
`PhotoSaver`, `PhotoEditor` and `CameraSession` are iOS-only. Moment grouping, best shot,
scoring, faces, merges, DNG conversion, RAW rendering and the editor already live in the kit.

The **flow** for import and culling doesn't. `ImportModel` (about 1,350 lines) and
`SaveQueue` sit in the iPhone app target and use UIKit, mostly `UIImage` for thumbnails and
the current save. So:

- **Shared, in `LightsmithKit`, with no UIKit (images as `CGImage`):**
  - **Library:**
    - `LightsmithLibrary`: catalog, index, records, the sync engine (outbox, change
      feed, merge), staging.
    - `LibraryStore` and its three stores: `FolderStore`, `CloudKitStore`, `DriveStore`
      (Drive sign-in, REST calls, background uploads). All three build for iOS and macOS.
  - **Import:**
    - `CameraSession`: ImageCaptureCore exists on macOS, so lift its `#if os(iOS)` (spike 7).
    - The camera, card and folder sources behind one shot-source type (`LocalFiles` already
      covers folders).
    - The culling model split out of `ImportModel`: shots, moments, picks, scores, merges,
      the keep queue (`SaveQueue` without its UI).
  - **Edit and export:**
    - The edit render: `EditSettings` → image, masks, film, detail.
    - The variant preview renderer.
    - `Exporter`: render at a size and format, write files.

  All of it is testable with `swift test` on the Mac, including merge tests with two
  simulated devices against an in-memory store. Each real store gets a small integration
  test run by hand.
- **Per app:** UI, platform image wrappers, folder picking, the share sheet, Settings storage,
  haptics. Export to Photos also lives here: PhotoKit exists on macOS too, so `PhotoSaver`
  could drop its `#if os(iOS)` when the Mac wants it.
- **Extraction:** pulling the culling model out of `ImportModel` is the largest single piece
  of work in this plan. Do it as a straight refactor with no behaviour change, on its own
  branch, before or alongside the library switch. That way regressions in culling aren't
  mixed up with regressions in storage.
- **Performance on the Mac:** the phone's limits (two-at-a-time Vision gate, RAF cache of 6,
  thumbnail sizes) become settings each platform chooses, not constants.
- **The same recipe should look the same on both** (rule 5). Risks are Core Image differences
  between the GPUs, and Vision/Core ML returning slightly different masks on different OS
  versions. Masks are rebuilt per device, so a small difference stays small and is never
  stored in a recipe. Spike 3 measures it.
- **Versions:** a recipe written by a newer app (a higher `EditSettings` version) opens
  **read-only** on the older one ("Edited in a newer Lightsmith"). This is the existing
  `hasNewerEdit` idea, so an un-updated device never downgrades an edit.

### Code changes (iPhone)

- `SaveQueue.save`: the RAF/DNG/merge branches stay. `PhotoSaver.savePair` becomes
  `library.keep(original:, keptRAF:, previewJPEG:)`. The "Also keep RAF files" copy into
  `Documents/RAF` becomes `Original.keptRAF` in the store.
- `PhotoEditor.Session` is replaced by an edit source made of the original's URL, or the base
  preview when the original is missing, plus the variant's `EditSettings`.
  `EditorModel.save/revert` (around lines 852–899) write the variant and re-render previews,
  with no `PHContentEditingOutput`. Autosave is debounced in the model. The editor watches its
  open variant for remote changes.
- `LibraryModel` reads the catalog instead of `PHAsset.fetchAssets`. `AssetImageLoader` is
  replaced by preview files. The Photos change observer is only needed during migration.
- `ImportModel`: `saved`/`keepers`/`markSaved`/`forgetPhotos` go through the catalog, keyed by
  `Shot.key` as now.

### Migration from Photos (iPhone)

- When the update first launches, a Library banner reads **"Move your library into Lightsmith"**.
  It opens the library setup, then runs in the background, can be resumed, and shows progress.
- For each asset in `saved.v1`:
  1. Copy the RAW resource out (as `PhotoEditor.open` does, with network allowed for iCloud
     Photos' optimized storage) into the store.
  2. Read our adjustment data and make it variant "Edit". With no edit, the variant is plain
     Auto.
  3. Render the previews, and write the records and the shared preview.
  4. Add an `ExportRecord(.photos(assetID))` for this device with the current hash, so the
     photo already in Photos counts as exported, not ● (changed since export).
- Photos is left untouched. An Apple Photos edit on top of ours (`hasOtherEdit`) is skipped and
  logged. A keeper without a RAW in Photos imports its JPEG as the original.
- Migration ships **with** the switch, so the Library never has to read from two sources.
  Once it's done, a Mac signed in to the same iCloud or Google Drive sees the whole library.
- **Removed (Dec 13, owner):** with every keeper moved in, the iPhone no longer reads Photos as
  a source. Gone: the migration and its banner, keepers read from Photos (Remove from Lightsmith,
  the editor's Photos mode with Save and Revert, the `-editLatestRAW` debug launch), keeping
  into Photos, and `PhotoEditor`. Both apps keep through one `LibraryKeepDestination`: while
  the library isn't open nothing is kept, and the keep line says "Can't reach the Lightsmith
  Library" with Try Again. Export to Photos stays (`PhotoSaver`).

## Spikes before building

Spikes 1, 2 and 6 ran from the X-T1 Spike app's **6. Library folder** section (see the
Dec 2 findings: they're what moved the plan to direct stores). Spike 8 runs from its
**7. Google Drive direct** section. See the README for both. No camera needed.

1. **Folders through Files**, with Google Drive and iCloud Drive, on iPhone and Mac:
   - Pick a folder and keep the bookmark across launches and reboots.
   - Write 34 MB files with a coordinator, then check they upload when the provider's app is
     in the background or closed.
   - Read a file that's been offloaded: how long does it take?
   - Do the resource keys report upload and download status?
   - Behaviour when offline or signed out.
2. **Two devices, one folder:**
   - Edit the same variant on iPhone and Mac at nearly the same moment, with each provider.
     What conflict copies appear, and with what names?
   - How long until a change shows on the other device?
   - Does a record arriving before its original behave as planned?
3. **Render parity:** render the same recipes from the Auto reference set on an iPhone and a
   Mac, with the Mac using the same `LightsmithKit` path, and diff the results (mean and maximum
   ΔE, with masks on and off). This sets how much difference we accept.
4. **Editing on the preview** for missing originals: is a 1920 px base good enough for Auto and
   the masks to behave? Otherwise make it view-only.
5. **Export timings:** full size versus 2048 versus HEIC, batch of 20, memory.
6. **Launch and reconcile cost** with 2,000 keepers (local index load, folder listing).
7. **The X-T1 on the Mac:**
   - Does `CameraSession` (ImageCaptureCore, MTP/PTP) see the camera and download RAFs on
     macOS?
   - Do the PTP pass-through checks behave as on the phone?
   - Does the card reader path work through `LocalFiles`?
8. **Google Drive direct**, on the owner's work iPhone (spike app section 7):
   - Sign in with an iOS OAuth client and `drive.file`. Does the refresh token survive more
     than 7 days while the OAuth app is in testing?
   - Upload a 34 MB original through a background `URLSession`: does it finish with the app
     in the background or the phone locked? How long?
   - Cancel partway, and force-quit once: does resuming from Google's reported offset work?
   - Write 1,000 small records 4 at a time: time per record, any rate-limit refusals. List
     them: how long?
   - Change feed: how quickly do changes show, and what does a check cost?
   - Download an original: speed.
   - Later, with the Mac app: the same on macOS, and two devices racing on one record.
9. **CloudKit**, once the iCloud capability is set up: `CKSyncEngine` with 2,000 `Item` and
   `Variant` records and a few 34 MB assets. Upload time, behaviour in the background and
   after force-quit, fetch on a second device, `quotaExceeded` handling.

## Order

1. Spike 8 (Google Drive direct). Spikes 3 and 7 can run on the Mac at any point; spike 9
   (CloudKit) before the iCloud store is built.
2. **Done (Dec 2, `claude/library-integration`):** in `LightsmithKit`, `LightsmithLibrary`, records,
   the sync engine and `LibraryStore` (`Library/LibraryStore.swift`), with `MemoryStore` for
   tests and previews and `FolderStore` for Local folder. The culling model and keep queue are
   extracted from `ImportModel`/`SaveQueue` into the kit, with no behaviour change.
3. **Done (Dec 2):** `DriveStore`: sign-in, background original uploads, records, change feed,
   snapshot.
4. **Done (Dec 2):** iPhone: keep new frames into the library, migration, Library and editor
   reading files, autosave of one variant. Export to Photos and Share at a fixed preset so
   nothing regresses.
5. `CloudKitStore`, and Move library.
6. **Done (Dec 3):** Export sheet: sizes, formats, RAW, location, batch, export records.
   (The ● dots come with the variant strip in 7.)
7. **Done (Dec 3):** Variants: duplicate, strip with ✓/● dots, rename, main, the
   "Changed on…" bar, and previews rendered for variants changed on other devices.
8. **Done (Dec 3), in part:** Original states: missing, relink (Find original…), store
   reconnect and full banner, "N originals waiting to upload", preview-size export without
   the original. Not built: preview editing (see below) and opening an existing library.
- **Dec 3: the library is the app's only mode.** The Developer switch is gone: a first-run
  choice picks Google Drive (after signing in) or On this iPhone (with a warning that it isn't
  in the phone's backup), and Settings › Lightsmith Library can change it. Lightsmith still in Photos
  show until they're moved in. Signing out with originals waiting to upload asks first.
9. The Mac app on the shared engine: library, editor, import and culling. Its UI is a
   separate plan.

## Open questions for the owner

- Keep the camera's in-camera JPEG as well? (Today's saves render their own JPEG from the RAF.
  The plan keeps only the RAW and regenerates everything else. Nothing in Lightsmith reads a
  separate camera JPEG: import previews come from the JPEG embedded in each RAF, Library
  previews are Lightsmith' own renders.)

### Answered by the owner (Dec 3)

- **Delete:** the store's own trash is enough (Drive has one); no Lightsmith "Recently deleted".
- **Re-export to Photos:** Add as new by default.
- **Local folder:** organised by year/day, as proposed.
- **Merges:** keep only the merged DNG, not the source frames.
- **Picks in progress:** stay on each device; only what's kept is shared.

### Decided while building the engine (to confirm)

The library engine (`Packages/LightsmithKit/Sources/LightsmithKit/Library/LightsmithLibrary.swift` and
friends, merged from `claude/library-engine`) had to settle some things the plan left open.
Each is easy to change. It was built for the earlier "one synced folder" plan, so it reads and
wrote a folder directly. Since Dec 2 the folder parts live in `FolderStore` behind
`LibraryStore`, and the engine only talks to the store (`LibraryStoreTests` run it against
`MemoryStore` as two devices on one account). Items
marked *(folder)* only matter to the Local folder store now; the rest apply to every store.

- **Exports don't count as edits.** Recording an export doesn't move the variant's `Stamp`, and
  when two copies of a variant meet, their export histories are merged. So an export on the
  iPhone survives an edit made meanwhile on the Mac, and the dot shows ● on both.
- **A newer app's record always wins** over one this app wrote, whatever the stamps, and is
  kept byte for byte. An older device never downgrades a recipe, even with a newer edit of its
  own (that edit is dropped).
- **Edit versus delete is newest wins too.** A variant deleted on one device and edited later
  on another comes back. Tombstones stay in the folder for good (they're tiny).
- **No editing on the preview (Dec 3, step 8).** The editor decodes the RAW (`EditRenderer.Source`
  is `CIRAWFilter`), and a preview already has its variant's edit baked in. So with the
  original missing, Edit says "Original missing" and offers **Find original…** instead of
  "edit on the preview"; export still offers preview size.
- **The last variant can't be deleted.** Delete the keeper instead. Deleting the main variant
  makes the first remaining one main.
- **`LibraryItem` is called `LibraryPhotoItem`** in code: Apple's DeveloperToolsSupport has a
  `LibraryItem`, which SwiftUI and XCTest bring in, so the plan's name was ambiguous.
- **Variants carry a `created` date** (for the strip's order) and a `version`, beyond the
  plan's sketch.
- *(folder)* **Day folders use the device's time zone.** Two devices in different zones can file one frame
  under two days. Reconcile merges folders that hold the same key into one: a folder that isn't
  a provider's copy first, then the first by path, so every device picks the same one.
- *(folder)* **Name clashes** (another frame already called `DSCF1234` that day) get `DSCF1234-2`.
- **"Not arrived yet" versus "Missing":** an original this device has never seen, with a record
  less than 14 days old here, is on its way. After that, or once seen and then gone, it's
  missing.
- **Staging:** a staged original goes once the store reports it stored: at once for a Local
  folder, on the upload's confirmation for iCloud and Google Drive. (The engine's "provider
  says it's uploaded, or 7 days" rule was for synced folders.)
- **The catalog is saved** after each reconcile and when the app asks (going to the
  background), not after every change. Losing it costs only a full sync, since the store
  and the outbox hold everything.
- *(folder, and moot while a Local folder isn't shared)* **Not handled yet:** two *different*
  frames' records inside one `.keepers` folder (both
  devices kept different frames with the same name on the same day before syncing). That needs
  variants to name their item. For now it's logged and left alone.
- **Device IDs** are restored with a backup, so a new phone restored from the old one shares its
  ID. That only affects tie-breaks within the same millisecond.

Measured with `swift test` on the CI Mac (debug build, 2,000 keepers, tiny originals, a plain
folder, `testReconcileTwoThousandPhotos`): keeping all 2,000 took 43.6 s (about 22 ms each, mostly
coordinated writes), a first reconcile on a fresh catalog 13.3 s, an unchanged reconcile 1.1 s,
one change 1.0 s, and loading the catalog 0.7 s. Unchanged reconciles are the common case; a
first reconcile on a new device wants a progress bar. These are Local folder numbers. iCloud
and Google Drive don't list the library on launch (they ask for changes), and a new device
loads a snapshot, so their first sync is measured in spikes 8 and 9 instead.
