# Library index

A searchable index of every photo in the library: what Vision sees in it, how good it is, and
what the camera recorded. It's built once, kept up to date as photos arrive, and shared between
devices. With about 10,000 photos in the library, finding things has started to fall apart. The
index is the base for library filters first, and later for other features that need to ask
questions of the whole library.

Status: **proposal** (Dec 24, 2026), with the owner's first decisions below. Anything else is
a proposal unless it says so. The open decisions are listed at the end.

## What the owner asked for (Dec 24)

- Run every photo through Apple Vision keywords and some other metrics, and filter on:
  - date
  - camera, lens and settings
  - Vision keywords
  - quality and focus
- A bonus: face search.
- Anything else that's easy to add.
- Sync the index between devices rather than analysing on each.
- **Shuffle** (a daily editing challenge on a random good RAW) stays a future idea. The index
  should be designed so Shuffle can sit on it, but Shuffle is its own enhancement and isn't
  part of this plan's work (see "Designed for later: Shuffle").

## Decisions (owner, Dec 24)

- **The library is about 10,000 photos.** Sizes and times are planned for that.
- **GRDB** for SQLite.
- **Either device can analyse any photo.** Rows from both are combined in each device's
  database.
- **The library moves into the kit as core functionality as far as possible**, with code
  shared between the apps (see "The library in the kit").
- **The indexer analyses the main variant as edited** (its preview), not the unedited photo.
  Scores follow the owner's edits.
- **The database mirrors what the screens need from the records** now, before the catalog
  itself moves (see "The library in the kit").
- **Feature prints go in the same month files** as keywords and scores: every device that
  runs a query needs them (duplicates, "more like this").
- **When two rows describe the same photo:** a row for the main variant's current edit beats
  one for an older edit; then the newer analysis version wins; within a version,
  the row made from the bigger preview; then the newer analysis date.
- **Start building without a measuring test first:** month files, and `catalog.plist` stays as
  it is for now. Measuring comes later.

## What the code has today (Dec 24)

**Analysis that already exists, used only by culling and Auto:**

- `ShotScorer.measure` (`Moments/ShotScorer.swift`) runs `VNDetectFaceCaptureQualityRequest`
  and attention-based saliency, then measures sharpness in the faces or the salient area.
  `ShotScorer.aesthetics` runs `CalculateImageAestheticsScoresRequest` (overall score, -1…1).
  The result is `ShotScore` (`Moments/BestShot.swift`): `sharpness`, `faceQuality`,
  `aesthetics`, `faces` (boxes and eye openness).
- `FeaturePrinter` (`Moments/FeaturePrinter.swift`) makes a `VNGenerateImageFeaturePrintRequest`
  print for grouping moments. Distances can only be compared between prints of the same request
  revision.
- `SceneClassifier` (`Editor/SceneClassifier.swift`) runs `VNClassifyImageRequest` and turns the
  labels into light classes (`AutoAdjust.SceneClass`) for Auto (`Editor/PhotoReading.swift`).
  The raw labels aren't kept.
- `SavedAnalysis` (`Library/SavedAnalysis.swift`) saves scores and prints as sidecar files
  beside import previews (`PreviewCache.Sidecar`: `score`, `print`), with versions
  (`scoreVersion` 3, `printVersion` 1). They're thrown away when the version or the OS
  changes. Previews and sidecars are pruned, so these results don't last for the library.

**What each photo's record already holds** (`LibraryPhotoItem`, `Library/LibraryRecords.swift`):
`captureDate`, `name`, `moment`, `camera` (`CameraInfo`: make, model, lens, focal length,
aperture, exposure time, ISO, exposure bias, size, camera settings, film simulation, dynamic
range, latitude and longitude), `measurements` (the auto masks), variants and edits. The X-T1
records no GPS.

**How the library is stored on a device:**

- The catalog is one file, `catalog.plist` (`LightsmithLibrary.swift`), holding copies of all
  records, presets included. It's read whole when the library opens and written whole on save
  (after each reconcile, and when the app asks). The library format plan measured loading
  2,000 keepers at 0.7 s (`swift test`, debug, a plain folder). **It hasn't been measured at
  10,000.**
- Culling keeps its state in UserDefaults (`Import/CullingStore.swift`): `keepers.v1` (one
  `LibraryPhotoRecord` per kept photo), `picks.v2`, `saved.v1`, `savedFormats.v1`.
- The library grid works on in-memory arrays. The Mac has a toolbar search by name (Dec 24,
  `LibrarySearch` in `LibraryBrowser.swift`), in every scope; there are no other filters.
- **Two sizes of preview** (Dec 23, `PreviewTiers`): every variant has a small preview
  (640 px long side, ~34 KB) on every device. Full previews (~1920 px, ~0.2 MB) are kept for
  every variant on the Mac, and on the phone only for those looked at lately, up to 100 MB in
  all. So for most photos the phone has only the 640 px preview.
- **The Drive archive** was brought into the library on Dec 23–24 (`DRIVE-ADOPT-PLAN.md`):
  mostly RAF, some Canon CR2/CR3 and Sony ARW. That plan estimated about 60,000 RAWs; the owner
  describes the library as about 10,000 photos. Sizes and times below are for 10,000 and scale
  with the count.
- The kit has no SQLite or other database, and no third-party packages for storage.

**Google Drive speeds** (Spike 8, `LIBRARY-FORMAT-PLAN.md`, owner's work iPhone, home Wi-Fi):
writing small files one at a time manages about 2–3 a second (1,000 in 442 s, 4 in flight).
Reading is fast: listing 1,096 records took 1.3 s, the change feed returned 998 changes in
4.0 s, and a 34 MB download took 2.2 s (15.8 MB/s). Uploads ran at 0.17–0.30 MB/s.

**How the library screens load** (Dec 24):

- Any change to the library bumps `LibrarySession.revision`, and both apps rebuild their whole
  listing. The Mac (`MacLibraryModel.reload()`) calls `LibraryListing.load`; the phone
  (`LibraryModel.reloadLibrary`, after a 250 ms pause) builds its own. Each rebuild makes
  every photo's entry again, reads each variant's preview file date from disk
  (`attributesOfItem`, in `LibraryListing.VariantEntry`), and groups all the days again. The
  Mac also builds months and runs the name search over everything in memory.
- Previews belong to variants: `<variant id>.small.heic` and `<variant id>.heic`
  (`LightsmithLibrary.previewURL(for:)`, `fullPreviewURL(for:)`). A variant's preview shows
  its edit. There's no separate unedited preview file. The archive's photos came in with one
  unedited variant named "Original".

**What's shared between the apps and what isn't:**

- In the kit: `LightsmithLibrary` (records, sync, previews, actions such as delete and
  rename), `LibraryListing` (used by the Mac only), `LibrarySelection`, `LibrarySession`,
  `LibraryBatchEdit`, `LibraryEditExport`, `DayGrouping`.
- In each app, written twice: building the listing and its day index, finding a photo's day,
  position and neighbours, saving and restoring where the library was (UserDefaults), the
  delete and variant actions' wrappers, and the export queue's runner (`LibraryExport.swift`
  on the phone, `MacExport.swift` on the Mac). Name search and months are Mac only.
- The app library code comes to about 4,700 lines (`Apps/Lightsmith/Library*.swift`,
  `PhotoSource.swift`, `Apps/LightsmithMac/Library/`).

## Proposed design

### Three kinds of data

| Kind | Examples | Where it lives | If it's lost |
|---|---|---|---|
| **Truth**: the owner's decisions | edits, variants, presets, picks and ratings, Auto Miss marks, names given to face clusters, later Shuffle history and skip reasons | store records, merged by `Stamp` (as now) | must never happen |
| **Shared derived** | Vision keywords, scores, feature prints, face embeddings | index files in the store, one writer per file | recompute (slow) |
| **Local derived** | search tables, summaries of each edit, which caches hold what | SQLite on the device only | rebuild in seconds |

The rule: **nothing goes in the index that can't be recomputed.** Anything the owner decides
is a record, even when the index refers to it.

### On each device: SQLite

One SQLite file per device. It holds a row per photo with the analysis, camera fields from
`CameraInfo`, the capture date, and full-text search over keywords. Filters and sorting run as
queries rather than over arrays. The database is a cache: deleting it costs a rebuild from the
store, not data.

### In the store: month files, one writer each

- Each device writes its own files: `index/<device>/<yyyy-mm>.json`, one per month of capture
  date, holding a row for each photo it analysed. A file has only one writer, so devices never
  overwrite each other.
- Readers combine rows for the same photo: the newer analysis version wins, then the row made
  from the bigger preview, then the newer analysis date (owner, Dec 24). Each row records the
  preview size it was made from. Analysis results are measured facts, not edits, so nothing needs merging by
  hand.
- The change feed says which month files changed. Writes go through the outbox.
- One file per month (owner, Dec 24: start with months). Years would mean fewer files and
  faster first loads, but a change to one photo would rewrite a bigger file.
- Devices don't keep copies of index files. After reading a file into SQLite they keep only
  its Drive file ID and modified time or checksum, and they build their own outgoing files
  from the database when uploading.

### Who analyses

Either device can analyse any photo (owner, Dec 24), and writes the rows to its own month
files. Analysis runs on previews, not RAWs. The Mac has a full preview of every photo; the
phone has only the 640 px one for most (see above), so a row made from the small preview can
differ from one made from the full preview, sharpness most of all. Within a version, the row
from the bigger preview wins (see Decisions).

### What a row holds, and sizes (estimates, not measured)

| Part | JSON size |
|---|---|
| key, versions, dates, camera fields | ~200 B |
| Vision keywords above a confidence cutoff (~10–30) | ~500 B |
| scores: aesthetics, sharpness, face quality, clipping | ~150 B |
| faces: count, boxes, eye openness | ~100 B |
| tone and colour: high/low key, near-monochrome, dominant hue | ~100 B |
| feature print (768 values in the current revision) | ~4 KB float32 base64, ~2 KB float16 |
| **total** | **~3–5 KB** |

- Index files for 10,000 photos: **about 30–50 MB** (about 25–35 MB gzipped).
- The SQLite database: **about 25–50 MB**.
- Face embeddings, if face search comes, add roughly 1–2 KB per face.
- Prints stay in the month files (owner, Dec 24). Separate files (`<yyyy-mm>.prints`) would
  bring the keyword and score files to about 10 MB, if size or load time ever matters.

### Rebuilding a device's database (estimates, not measured)

| Step | Estimate |
|---|---|
| list ~100–200 files | ~1 s |
| download 30–40 MB, 8 requests in flight | ~5–10 s, mostly per-request delay |
| parse JSON | ~1–2 s on an iPhone |
| write 10,000 rows in one transaction, with full-text search | under 1 s |
| **total** | **~10–20 s on Wi-Fi**, perhaps 30–60 s on weak cellular |

From files already on the device: about 2–3 s. Analysing 10,000 previews from scratch on the
phone would take far longer.

### Versions

- Each row records the analysis versions it was made with, like `SavedAnalysis`. Changing one
  analyser re-runs only rows with the old version, and rewrites the months those rows are in.
- Feature prints record their Vision revision. Where a device's revision differs from the
  rows', it uses the synced keywords and scores but makes its own prints for "more like this"
  and burst grouping. Keywords and scores may drift slightly between OS versions, which doesn't
  matter for filtering.

### The library in the kit

Owner, Dec 24: **the library should move into the kit as core functionality as far as
possible**, with code shared between the apps. Proposed shape:

- **`LibraryDatabase`** (GRDB), owned by `LightsmithLibrary`, one per library per device. It
  holds the index, and also a mirror of what the screens need from the records: each photo's
  key, name, capture date, camera fields, variants with their change and edit state, and each
  preview's version and aspect ratio (written when the preview is made, so nothing reads
  files to list the library). `LightsmithLibrary` updates the mirror row by row as records
  change. `catalog.plist` stays the device's copy of the records for now (owner, Dec 24); the
  mirror is the step towards moving the catalog later.
- **`LibraryQuery`**: scope (all, a month, a day), filters, search and sort, as one Codable
  value. A smart album is a saved `LibraryQuery`. Where each app was left (the phone's screens,
  the Mac's scope and layout) stays in the apps: the two save different things.
- **`LibraryFeed`**: a query being watched (GRDB `ValueObservation`). It gives the days and
  months to show, each photo's position, its neighbours and its day, and updates only what
  changed. Both apps' models become thin wrappers that publish it to their views.
- **`LibraryIndexer`**: the analysis queue. It decides what needs analysing (missing rows, old
  versions, a bigger preview now here), runs the analysers, writes rows and the device's
  month files. The apps only give it permission to run: the Mac when idle, the phone in a
  background task while charging.
- **Actions and exports**: delete, variants, paste and export already live in
  `LightsmithLibrary`, `LibraryBatchEdit` and `LibraryEditExport`; their queues and progress
  move into the kit too, leaving the apps with sheets, menus and file pickers.
- **The rule from here on:** a library feature is built in the kit first, with tests on
  `MemoryStore` and `FakeDrive`, and the apps only present it. What stays in the apps is
  views, image loading for their platform (`UIImage`, `NSImage`), and platform glue
  (pickers, menus, background tasks, notifications).

### Design notes (proposed)

1. **Which picture gets analysed** (owner, Dec 24): the main variant as edited, from its
   preview. Clipping, tone and aesthetics therefore change when the photo is edited. Each row
   records the variant and its change (`LibraryListing.VariantEntry.change`) it was made
   from; when the main variant's edit changes, or another variant becomes main, the row is out
   of date and the indexer analyses it again (one preview). A row for the current change
   beats one for an older change, before the version, size and date rule (owner, Dec 24).
2. **Culling's analysis is kept.** Import already scores and prints every shot
   (`ShotScore`, `FeaturePrint`), from the camera's own preview, and saves them as sidecars
   that are pruned. A kept photo's main variant starts unedited, so its scores and print go
   into its index row instead, so new
   keeps don't need analysing again. Culling's picks, saved photos and kept photos move from
   UserDefaults into the database at the same time.
3. **Indexing never slows the editor.** It pauses while a photo is open for editing (the Mac's
   render targets are 100–400 ms) and while the library is scrolling, and shows its progress
   ("Indexing 3,200 of 10,000") in the library footer.
4. **Deletes and date changes.** A deleted or forgotten photo's row is removed and its month
   file rewritten. A photo whose capture date changes moves to another month file.
5. **Mixed cameras.** Canon and Sony files have no film simulation and may lack fields; every
   camera filter allows "unknown".
6. **Keyword names.** Vision's labels are a fixed list of about 1,300 English ids
   (`structure`, `sky`, `people`). Search shows readable names and knows a few synonyms
   ("beach" finds `shore`), from a small table in the kit.
7. **The database is excluded from device backups.** It's a cache; the store and
   `catalog.plist` hold the truth. (`Application Support` is backed up by default.)
8. **Faces and privacy, later.** Face embeddings in the store are biometric data. Fine for the
   owner; a question to settle before other users get face search.
9. **Tests.** Index files get the same store contract tests as records, on `MemoryStore` and
   `FakeDrive`. Queries and feeds are tested in the kit without either app.
10. **First launch with the index.** The database is built from `catalog.plist` (the mirror,
    in seconds), the index starts empty, other devices' month files are read, and the indexer
    fills the rest in the background. Filters show how much of the library they cover until
    it's done.

### Considered and set aside

- **A file per photo in the store**, like measurement files: 10,000 writes at 2–3 a second is
  over an hour to fill, and a new device reads 10,000 files.
- **Analysing on each device without syncing:** the phone would have to work through 10,000
  previews.
- **Drive `appProperties`** (searchable tags on files): 124 bytes per key and value, one slow
  write per photo, and Drive only.
- **Google Sheets as a table:** slow, rate-limited, a second API, poor for binary data, Drive
  only.
- **A SQLite file stored in Drive:** every change re-uploads the whole file, and two writers
  silently overwrite each other.
- **Firestore and other hosted databases:** a separate service outside "the store is the truth".
- **CRDT sync libraries** (Automerge, cr-sqlite): files plus a change feed with a library doing
  the merging. A dependency for a conflict problem the index barely has.

Anything specific to Drive wouldn't carry over to the iCloud and local-folder stores.

## Filters

From the owner's list:

- **Date:** a range, and "on this day".
- **Camera, lens and settings:** camera, lens, focal length, aperture, shutter speed, ISO,
  film simulation, dynamic range.
- **Vision keywords:** full-text search.
- **Quality and focus:** aesthetics, sharpness ("sharp only"), clipping.

Easy additions, from what's already measured or cheap to measure:

- **Faces:** has faces, number of people, close-up portraits, eyes open (from `ShotScore`).
- **More like this:** nearest neighbours by feature print.
- **Bursts and duplicates:** fold near-identical frames into one, from feature prints.
- **Light:** golden hour, night and so on (`SceneClassifier`'s light classes).
- **Tone and colour:** high-key or low-key, near-monochrome, dominant hue.
- **Edit state:** edited or not, Auto only or hand-edited, has masks, Auto Miss marked,
  number of variants, preset used. Taken from records, so local derived data.
- **Smart albums:** saved filters.
- **Search in plain words:** Claude through `LightsmithMCP` turns a sentence into a filter.
  Apple's MobileCLIP, run on the device, would search by meaning rather than a fixed keyword
  list (a medium-sized job).

**Face search** ("find this person"): Vision doesn't identify faces, and Apple Photos' People
data isn't open to other apps. It would need a face-embedding Core ML model, clustering, and
the owner naming the clusters (names are records). A project of its own, after the rest.

**Places:** `CameraInfo` has latitude and longitude, but the X-T1 records no GPS. Matching
times against iPhone photos would need those photos, which live only in Google Photos. Parked.

### As built in step 2 (Mac)

- A Filter button in the Mac library's toolbar opens the filters: date from and to; camera,
  lens and film simulation (one each, from what the library has); ISO and aperture in a few
  ranges; keywords (with suggestions from the labels the library has, and a few synonyms:
  "beach" finds `shore`); quality (Good: aesthetics ≥ 0, Best: ≥ 0.3); sharp only; faces;
  receipts and screenshots hidden; edited or not.
- **Sharp only is relative**: `ShotScore.sharpness` has no absolute scale, so it leaves out the
  softest quarter of the photos measured, compared within each size of preview (full or small).
- Filters on what the index measured only match photos indexed so far; the panel says how many.
- The footer shows "Indexing 3,200 of 10,000" while the index catches up. It pauses while an
  editor is open.
- **A row per photo per device** (`analysis`, keyed by photo and device id). Each device
  rewrites only its own row; readers (filters, `analysis(of:)`) take the best by the owner's
  rule (the `best` view), so a row isn't lost when another device's wins, and the rule is
  applied against the current edit at read time. Each device's own rows are what its month
  files will hold (step 3).
- **Due**: no row of the main variant's current edit at the current version from this device,
  and none from another device made from at least this device's preview size (the Mac: 1920;
  the iPhone: 640). A photo that can't be measured (no preview, unreadable) is recorded in a
  local `failure` table and waits until the mirror rewrites it (a preview arrives, an edit).
- **Culling's seed** is the photo's first row (version 0) for its unedited main variant: filters
  use its score meanwhile, and the indexer uses its score and print if the photo is still at
  that change.
- **The feed holds the filters** (`LibraryFeed.filter`) and what they let through
  (`filtered`), asked again after every change it takes in and whenever the index is written:
  the apps only set the filter. ISO, aperture and quality choices are in the kit
  (`LibraryFilter.ISO`, `.Aperture`, `.Quality`).

### As built in step 3 (sync, iPhone)

- **Month files** are library-wide records (`SharedRecord.indexMonth`), next to presets:
  `index-<device id>-<yyyy-mm>.json` (UTC month; `undated` for photos without a date) rather
  than `index/<device>/<yyyy-mm>.json`, so every store syncs them as it already syncs presets.
  One writer each (`SharedRecord.hasOneWriter`: nothing to settle) and no copy of the bytes
  kept in a store's state (`keepsBytes`). Format 1: `IndexMonthFile` (JSON, prints base64).
  Later per-device files (step 6's prints, faces) can take the same policies. Drive lists them
  with the presets, so a re-listing of `Presets/` grows with them.
- **Sending**: after each sync's outbox, the months whose own rows differ from what was last
  sent (`indexSent`: row count and dates per month, worked out from the rows) are built from
  the database and written; a month whose rows all went is written empty. Nothing marks months
  as rows change, and a month whose rows didn't change isn't sent again.
- **Reading**: another device's file replaces that device's rows of the photos it holds; the
  photos its last copy held and this one doesn't lose theirs (`indexFile` remembers which
  file each row came from). A deleted photo loses every row with it.
- **A lost database** (or the first build with one) makes the store report its library-wide
  records once more (`LibraryStore.forgetSharedReads`, not the photos' records), so other
  devices' rows come back; this device's own come back from its files where it has nothing
  newer.
- **The iPhone** indexes while charging and not in Low Power Mode, from its small previews (or a
  full one it has); a Mac row from a full preview means it doesn't measure that photo. Its
  Library gets a Filter button and sheet with the same filters as the Mac.

### As built in step 4 (culling, export)

- **Culling's lists** (picks, saved, saved formats, remembered photos, merges) are in their own
  GRDB file, `Application Support/Culling.sqlite` (`DatabaseCullingStore`), not the library
  database: culling outlives a library that is switched or rebuilt. One `entry` table
  (kind, key, value); a change writes only the entries that differ. The first launch takes in
  what UserDefaults held and removes those keys. The Moments setting stays in UserDefaults.
- **Export** runs in the kit (`LibraryExportRunner`), shared by both apps: the queue, the
  original (with its progress), masks, the render, the RAW beside it, failures with a retry,
  cancel, and the export record. Each app keeps only where the files go (Photos, a folder,
  Share, Files). On the Mac, a photo with no original is now written from its preview without
  needing its drawn masks, as on the phone.
  Culling's file is WAL with NORMAL syncs (a pick commits on the main actor) and is backed up;
  a busy file is used in memory for that launch, never deleted.
- **Export** names a variant other than the main after it ("DSCF2731 B&W") in the runner, so
  both apps name files alike. Stop lets the current variant finish and be recorded. Retry
  starts the failed variants again as a new run (the last run's folder is gone).
- **Indexing pauses while the library scrolls** (grid or feed, each scroller counted on its
  own), as it does while an editor is open or previews are stored. Pausing only stops the
  run; resuming scans for work only if the last run left some or the library changed since.

### As built in step 5 (the catalog)

- **The catalog is in `Library.sqlite`**: `catalogEntry`, one row per photo (its records'
  bytes and this device's bookkeeping, a binary plist as `catalog.plist` held each), and
  `catalogList` for the presets', refined stocks' and stock versions' records and the key sets
  (shared previews due, mirror due). A save writes only the photos that changed or went since
  the last one, bookkeeping included, and the lists whole; it's still made after reconcile and
  when the app asks. The records are still all read when the library opens.
- **`catalog.plist`** is taken into the database on the first launch with this build, then
  deleted. If the database refuses it (or can't be read), the next save writes the whole
  catalog, replacing whatever rows are there, and then deletes the file; so does the first save
  after any catalog not read from the database.
- **A lost database** is now also a lost catalog: the next reconcile reads the store again,
  as a lost `catalog.plist` did. The outbox stays in its own files. The database is still kept
  out of device backups.

### As built in step 6 (first part: More Like This, edit state)

- **More Like This** is an action in the photo menu on both apps (`PhotoAction.moreLikeThis`,
  one photo). It sets a filter (`LibraryFilter.similar`) that lets through the 60 photos
  nearest it by feature print (the photo itself first), among those the other filters let
  through, shown in the library's usual order: All Photos on the Mac, the days on the iPhone.
  The filters show "Like DSCF2731" with Remove. A photo not indexed yet has no print, so it
  finds nothing until it is. Prints are compared with Vision's distance; decoded prints are
  kept between searches, so a search reads only rows written since the last.
- **Edit state** comes from the records, mirrored per variant (`variant.edit`, `hasMasks`,
  `autoMissed`): Edited gains Auto only (exactly as Auto set it) and By hand; and With masks
  (the main variant's edit), Marked Auto Miss (any variant), With variants.
- **Fixed on the way:** a migration that empties the mirror (v2, v5) now deletes its variants
  first. Migrations run without foreign keys, so the photos' variants were left behind, the
  check failed, and the whole database was made again (since step 5, the catalog and the index
  with it). Index month files aren't sent while the mirror is empty (they'd go out empty and
  other devices would drop this device's rows). The indexer passes over photos it can't
  measure yet, rather than stopping at the newest few, and gives up a run after four batches
  in a row write nothing.
- **Print revision pinned** (`FeaturePrinter.revision`, 2): Vision can't compare prints of
  different revisions, so every device makes revision 2 whatever its default. Existing prints
  were already revision 2, so nothing was measured again. A row whose print has another
  revision is due again and doesn't count as done; a culling print of another revision isn't
  used as the seed.
- **Preset used** isn't a filter, and won't be (owner, Dec 25: not needed). A variant
  doesn't record which preset was applied.
- **Closest first** (owner, Dec 25): More Like This shows its photos as one group, "Like
  DSCF2731", in ranked order, on both apps. Searches are fast enough (owner), so prints stay
  archived as they are.
- **Launch on the iPhone** (Dec 25, 11,230 photos): from 7 s to 2.8 s before the days show.
  Measured with a launch timeline in `render.log` (`LaunchTimeline`). The Drive store read a
  file per photo in `init` on the main thread (2.4 s, now on first use); the catalog decode
  (2.9 s, now 1.7 s) and the mirror's photos (1.6 s, now 0.8 s) run across the cores. Still on
  the main thread: the catalog read, before the days screen can show.

## Other uses of the database, long term

**Problems at 10,000 photos:**

1. **The catalog.** Done in step 5: records in the same SQLite file, a change writes its own
   rows. Opening the library still loads every record.
2. **Culling state** out of UserDefaults: done in step 4 (its own database file).
3. **The library grid:** paged, sorted queries.

**Features built on the index:**

4. **Shuffle** (later; see below).
5. **Summaries of each edit as columns:** has masks, white balance, film stock, preset,
   Auto vs hand-edited. Local derived, rebuilt from records.
6. **Auto training data as queries:** "every Auto Miss on a backlit scene". The owner's edits
   aren't ground truth one at a time, so this is for patterns across many.
7. **Preset suggestions** by scene.
8. **Claude through `LightsmithMCP`:** query similar photos the owner edited, as context for a
   proposal. Claude still only proposes; the owner applies.
9. **Batch edits** to a moment or to similar shots.
10. **Space on the phone:** choose which RAW backings and full-resolution caches to drop by
    last opened, score and edit state.
11. **Stats:** lens and focal-length use, keep rate, edits per month.

## Designed for later: Shuffle

A daily editing challenge on a random, good RAW, with a streak. **Not part of this plan's
work**; it will be its own enhancement. What the index should allow so Shuffle can sit on it:

- **The quality gate is one query:** unedited, sharp, no heavy clipping, aesthetics above a
  cutoff, not a burst duplicate, not a utility shot.
- **Rematches and comparisons** find past edits of the same photo or of similar scenes (feature
  prints, edit summaries).
- **The same pick on both devices:** rows are keyed by `Shot.key`, so a pick chosen from the
  date can be repeated on any device.
- **Skip reasons and Shuffle history are the owner's decisions**, so they'll be records, not
  index rows. The index only needs to be able to join to them.
- **Challenge briefs** can use keywords, light classes and capture date.

## The library as a data access layer (owner, Dec 25)

**Owner's direction:** not to be rushed. Eventually: jump quickly through the feed to a point
in time, like Google Photos' scrubber. That needs a very fast load of counts and the details
that arrange the feed (dates, shapes), with thumbnails pulled in as slots need them. The
library becomes the data access layer: it reads from the database and the other sources
(preview files, the store), behind a cache layer that can't go wrong.

**Where it stands (measured Dec 25, iPhone, 11,230 photos):**

- Opening the library decodes the whole catalog into memory: 1.7 s across the cores
  (2.9 s on one), on the main thread, before the days screen can show. Free memory fell
  ~175 MB while it loaded (3,282 to 3,107 MB in `render.log`).
- The screens already read only the mirror. Fetching every mirror row (photos and variants)
  took 0.09 s; building the listing from them 0.8 s across the cores.
- Each variant row already holds its picture's shape (`variant.aspect`), so a layout of the
  whole library needs only the mirror's dates and shapes.

**What reads the whole in-memory catalog today:** 85 places look up one photo by key; these
are the ones that read every photo, by the data they need:

| Need | Where (`LightsmithLibrary` unless named) | Data |
|---|---|---|
| Every key, the count, every item by date | `keys`, `count`, `items` (editor, edit export, `LibraryListing`), `sendIndexMonths` | key, capture date: in the mirror |
| Preview upkeep, each sync pass | `makeSmallPreviews`, `missingPreviews`, `variantsMissingPreviews`, `previewlessPhotos`, `sendMissingSharedPreviews`, `sendMissingSmallPreviews` | preview tags, main and other variants, then a file check per photo |
| What's in the edits | `autoMisses` (Export Auto Misses), `onOlderVersions` and `stockVersionsArrived` (refined stocks) | each variant's Auto Miss (in the mirror), its refined stock version (not) |
| Originals | `reconcile` (originals not seen yet), `originalsChanged` | `originalSeen` (not in the mirror) |
| Mirror upkeep | `updateMirror` (full check: every key against its row) | keys, original status |
| Saving | `save()`: only the changed entries; every entry only when rewriting | changed keys |

Some of these also run per sync pass over all 11,230 photos (the preview upkeep checks a file
for each), which this change would turn into queries.

**Settled (owner, Dec 25):**

- **Three levels of data.** The layout: every photo's key, date and shape, from the mirror,
  for the whole library at once. Photo details (name, variants, edit state): read for the
  slots on screen and near it. The full entry (the record, every variant's settings): read
  when acting on a photo, through the cache.
- **The cache.** Every write goes through the library, which updates the cache and the
  database together; anything cached is checked against the change token the records already
  carry (a variant's change, a preview's version); each cache has a size limit and one owner.
  Thumbnails keep the image cache, keyed by preview version.
- **Both apps, the same logic,** as much of it in the kit as possible, the scrubber included.
- **Order:** the columns the scans need; the catalog table backed by the database and the
  cache; the scans as queries; a first page at launch; then the scrubber. A commit each, with
  timings on the phone.

## Build plan (proposed)

1. **The library in the kit.** `LibraryDatabase` (GRDB) with the record mirror, `LibraryQuery`
   and `LibraryFeed`; both apps' library models moved onto the feed, so a change rewrites and
   reads only the photos it touched. Name search on the phone too; months in the kit (the
   Mac's sidebar). No index yet.
2. **Index and Mac filters.** `LibraryIndexer` and the analysers on the main variant,
   culling's analysis carried into rows, the filters in the Mac library.
3. **Index sync and phone filters.** Month files in the store; the phone reads them and
   analyses what it has.
4. **Culling state** out of UserDefaults; export queues into the kit.
5. **The catalog into the database** (owner, Dec 24: without measuring first, as the natural
   long-term home).
6. **Easy additions** above, then edit summaries, Auto queries, presets and Claude.
6b. **The library as a data access layer** (owner, Dec 25; above): entries read from the
   database when needed, behind a cache, not the whole catalog in memory; then a first page at
   launch, and later the scrubber. Not to be rushed.
7. **Face search** last.

Shuffle comes after step 3 at the earliest, as its own enhancement.

## Open decisions

- **Moving the catalog into the database:** settled Dec 24 (owner): move it, without
  measuring `catalog.plist` at 10,000 first.
