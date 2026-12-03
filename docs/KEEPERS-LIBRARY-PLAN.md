# Keepers owns the library (draft, Dec 3, 2026)

Today a keeper *is* a Photos asset: RAW+JPEG saved as one asset (`PhotoSaver.savePair`), edits
written back as a Photos edit (`PhotoEditor.commit`: `PHAdjustmentData` plus a full-size render).
Apple Photos handles that as one photo with history, but Google Photos backs up every new render
as another photo and never sees the RAF. Photos also allows one edit per photo, so there's no room
for variants.

This plan moves the library into Keepers. Originals live in a folder the owner chooses (Google
Drive, iCloud Drive or On My iPhone). Edits are recipes. Finished images leave the app only by
**exporting**, to Photos or the share sheet, with export settings.

## Decisions so far (from the owner)

- The library lives in Keepers. Photos becomes an export destination, not storage.
- Originals go in a **folder visible in Files** (option B). Google Drive is the owner's choice, so
  it's the first-class case, and Drive's own on-demand storage keeps the phone light.
- **Previews and edit recipes stay in Keepers permanently**, and are included in the phone's
  backup. Originals can be off the phone, or even missing, and the Library still works. It
  just shows that state.
- Existing keepers are migrated from Photos.
- The editor and Library load from files instead of `PHAsset`.

## The shape

```
┌───────────────── On the phone, always (Application Support, in device backup) ─┐
│ Catalog        one JSON record per keeper: name, date, moment, original ref,   │
│                variants (recipes), export history                              │
│ Previews       base preview (unedited, ~1920 px) + one per variant (edited)     │
│ Thumbnails     small, regenerable (excluded from backup)                       │
└────────────────────────────────────────────────────────────────────────────────┘
                 │ security-scoped bookmark            ▲ rebuild if the phone is lost
                 ▼                                     │
┌──────────────── Library folder (owner's choice: Google Drive / iCloud / phone) ─┐
│ Keepers Library/2026/2026-12-03/DSCF1234.RAF                                   │
│                                 DSCF1234.keepers.json   ← same record (sidecar) │
│                                 DSCF2729-merged.DNG                            │
└────────────────────────────────────────────────────────────────────────────────┘
                 │ render on demand
                 ▼
          Export: Photos (new asset) · Share sheet (Google Photos, AirDrop…) · Files
```

Three rules hold it together:

1. **The catalog is the truth on the phone.** The Library, viewer and editor never need the
   folder to *show* anything. They need it only to edit at full quality and to export at full
   size.
2. **The folder can rebuild everything.** Each original sits beside a sidecar with the same
   record the catalog keeps, so a new phone can point at the folder and rebuild the catalog
   and previews. Recipes therefore exist twice: in device backup and in Drive.
3. **Nothing in the folder is ever overwritten by an edit.** Edits change the sidecar only, so
   Drive stores one copy of each original, forever.

## UX

### Keeping (the old "Save")

- The save circle in Camera mode works as before, but it **keeps** into the library instead of
  saving to Photos. Photos access is no longer needed to keep anything. It's asked for on the
  first export to Photos.
- The SaveBar reads "Keeping 4 of 12". When a photo's original is still uploading to Drive, it
  counts as kept: it's safe on the phone in staging (see Technical) until Drive confirms the
  upload.
- First time: a short setup sheet, **Where should originals go?**, offering Google Drive (via
  the folder picker), iCloud Drive, or On My iPhone, with one line on each about backup and
  space. It can be changed later in Settings › Library (move or re-point).

### Library and viewer

Mostly unchanged: days → moments → viewer, with the edited look shown. New things:

- **Variant strip** under the photo in the viewer, shown only when a keeper has 2 or more
  variants. Tap to switch, long-press to rename, delete or **Make main**. The main variant is
  the one shown in the day and moment feeds.
- **Status dot** per variant: none = never exported, ✓ = exported, ● = changed since its last
  export. The same dot appears on the feed tile for the main variant.
- **Original status** appears in the viewer's info line, never as a badge in the feeds unless
  something is wrong:

| State | Shown | What works |
|---|---|---|
| On this phone | nothing | everything |
| In the cloud (Drive/iCloud, not downloaded) | ☁︎ in info line | everything; edit and full-size export download first, with progress ("Getting original · 18 of 34 MB") |
| Waiting to upload | ↑ in info line; Library header "3 originals waiting to upload" | everything (staging copy is used) |
| Missing (file gone or renamed) | ⚠︎ on tile and viewer: "Original missing" | view, export up to preview size, **edit on the preview** (banner: "Editing the preview, export limited to 1920 px"), **Find original…** (pick the file, relinks) |
| Folder unavailable (signed out of Drive, bookmark broken, offline and not cached) | one Library-wide banner with **Reconnect** | browsing, preview-size export |

### Editing, drafts and variants

- **There's no Save button: edits autosave.** The editor writes the recipe a moment after
  each change and when it closes. Undo and redo cover the session. Done closes the editor. A
  "draft" is simply a variant that hasn't been exported since its last change (●).
- The editor's menu has **Duplicate as variant**, which copies the current recipe into a new
  variant and keeps editing that one, and **Reset to original**.
- Default variant names come from the look ("Classic Chrome", "B&W"), falling back to
  "Edit 2" and so on.
- Each new keeper starts with one variant from Auto, as the editor opens today.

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
  - The last settings are remembered. Named presets ("Google Photos: full JPEG, no RAW") can
    come later if one remembered set isn't enough.
- **Share…** renders to temporary files and opens the share sheet. Google Photos' share
  extension uploads them directly, so a Google-only flow never touches Apple Photos.
- **Exporting again to Photos** when that variant already has a Photos export still in the
  library: ask **Add as new** (default) or **Replace** (deletes the old asset, and iOS confirms).
  The sheet notes that Google Photos keeps its own copy either way.
- Full-size export needs the original, so it downloads first. If the original is missing,
  export offers preview size only.
- Batch exports run in a queue with a bar, like the SaveBar, and the screen can be left.

### Removing

- **Delete keeper** removes the catalog record, previews, original and sidecar. (If only the
  catalog record were removed, a rebuild from the folder would bring it back.) Exports already
  in Photos or Google Photos aren't touched.
- *Open:* do we want a Keepers "Recently deleted" (originals moved to a `.trash` folder for 30
  days)? The Drive and iCloud trash may be enough.

## Technical

### Storage locations

| What | Where | Backup |
|---|---|---|
| Catalog records | `Application Support/Library/Items/<key>.json` | device backup, plus sidecar in folder |
| Base + variant previews (~1920 px HEIC, ~0.4 MB each) | `Application Support/Library/Previews/` | device backup (~1 GB per 1,000 keepers with one variant) |
| Thumbnails | `Caches/LibraryThumbs/` | excluded, regenerated from previews |
| Staging (new keeps until uploaded) | `Application Support/Library/Staging/` | excluded (`isExcludedFromBackup`) |
| Originals + sidecars | library folder (bookmark) | the folder's provider |

The existing caches (`RawCache`, `PreviewCache`, `MergeCache`) stay as they are: Caches,
purgeable, camera-session working files.

### Record (one format for catalog and sidecar)

```swift
struct LibraryItem: Codable {
    var version = 1
    let key: String                 // Shot.key, so "already kept" on the card still works
    var name: String                // DSCF1234 / DSCF2729-merged
    var captureDate: Date?
    var moment: String?             // first frame's key, as keepers.v1
    var original: Original
    var variants: [Variant]
    var mainVariant: UUID
}
struct Original: Codable {
    var relativePath: String        // "2026/2026-12-03/DSCF1234.RAF" under the library folder
    var kind: Kind                  // raf, dng, merged, jpeg
    var size: Int64
    var keptRAF: String?            // with DNG saves, the RAF kept beside it
}
struct Variant: Codable {
    let id: UUID
    var name: String
    var settings: EditSettings      // already Codable and versioned for PHAdjustmentData
    var modified: Date
    var exports: [ExportRecord]
}
struct ExportRecord: Codable {
    var date: Date
    var destination: Destination    // .photos(assetID) / .share / .files
    var preset: ExportPreset
    var settingsHash: String        // ● = current hash ≠ last export's
}
```

One small file per keeper keeps writes atomic and cheap. The in-memory index is built at
launch (a few thousand small files is fine; measure it). This replaces `saved.v1`,
`savedFormats` and `keepers.v1`.

### The library folder

- Picked with `UIDocumentPickerViewController(forOpeningContentTypes: [.folder])` and stored as
  a security-scoped bookmark. All reads and writes go through `NSFileCoordinator`. For a file
  that isn't downloaded, a coordinated read is what makes the provider (Drive or iCloud) fetch
  it. `LocalFiles` already handles iCloud placeholders and download status for phone imports,
  so we'll reuse that.
- **"Streaming" from Drive:** through Files, this is download-on-demand of the whole file, not
  byte-range streaming. That's enough here, because nothing in the Library needs the original
  until you edit or export at full size, and a 34 MB RAF takes a few seconds on decent
  internet. The Drive app manages its own local cache (Keepers can't evict a third-party
  provider's files). For iCloud Drive we *can* evict (`evictUbiquitousItem`), so Settings
  there can offer "Remove downloaded originals".
- **Real streaming** (byte ranges, Drive thumbnails, exact upload state) would need the Google
  Drive REST API: Google sign-in, an OAuth client and the `drive.file` scope, and it would
  only work with Drive. Keep this in reserve in case the Files route fails the spike.
- **Staging:** a new keep is written to Staging first, then copied into the folder with a
  coordinated write. The staged copy is deleted once the folder reports the file uploaded
  (`ubiquitousItemIsUploaded`, if Drive's provider sets it — spike), or after N days if the
  provider never reports. With On My iPhone, it's deleted straight away.
- **Rebuild:** "Open existing library" scans the folder for sidecars, recreates catalog records
  and queues preview renders. Those renders download originals, which is slow, so it runs in
  the background with progress.

### Code changes

- `FujiDropKit/Library`: new `KeepersLibrary` (catalog store, index, previews), `LibraryFolder`
  (bookmark, coordinated I/O, original status) and `Exporter` (render at size/format, Photos /
  share / Files). `PhotoSaver` is used only by `Exporter`.
- `SaveQueue.save`: the RAF/DNG/merge branches stay. `PhotoSaver.savePair` becomes
  `library.keep(original:, keptRAF:, previewJPEG:)`. The "Also keep RAF files" copy into
  `Documents/RAF` becomes `Original.keptRAF` in the folder.
- `PhotoEditor.Session` is replaced by an edit source made of the original's URL, or the base
  preview when the original is missing, plus the variant's `EditSettings`.
  `EditorModel.save/revert` (around lines 852–899) write the recipe and re-render the variant
  preview, with no `PHContentEditingOutput`. Autosave is debounced in the model.
- `LibraryModel` reads the catalog instead of `PHAsset.fetchAssets`. `AssetImageLoader` is
  replaced by preview files. The Photos change observer is only needed during migration.
- `ImportModel`: `saved`/`keepers`/`markSaved`/`forgetKeepers` go through the catalog, keyed by
  `Shot.key` as now.

### Migration from Photos

- When the update first launches, a Library banner reads **"Move your library into Keepers"**.
  It opens the folder setup, then runs in the background, can be resumed, and shows progress.
- For each asset in `saved.v1`:
  1. Copy the RAW resource out (as `PhotoEditor.open` does, with network allowed for iCloud
     Photos' optimized storage) into the folder.
  2. Read our adjustment data and make it variant "Edit". With no edit, the variant is plain
     Auto.
  3. Render the previews.
  4. Add an `ExportRecord(.photos(assetID))` with the current hash, so the photo already in
     Photos counts as exported, not ● (changed since export).
- Photos is left untouched. An Apple Photos edit on top of ours (`hasOtherEdit`) is skipped and
  logged. A keeper without a RAW in Photos imports its JPEG as the original.
- Migration ships **with** the switch, so the Library never has to read from two sources.

## Spikes before building

1. **Google Drive through Files** (on the phone; iCloud Drive as the baseline):
   - Pick a Drive folder and keep the bookmark across launches and reboots.
   - Write 34 MB files with a coordinator, then check they upload when the Drive app is in the
     background or closed.
   - Read a file that's been offloaded: how long does it take, and does it work if the Drive
     app hasn't run recently?
   - Do the resource keys report upload and download status?
   - Behaviour when offline or signed out.

   If any of these fails badly, look at the Drive API or recommend iCloud Drive.
2. **Editing on the preview** for missing originals: is a 1920 px base good enough for Auto and
   the masks to behave? Otherwise make it view-only.
3. **Export timings:** full size versus 2048 versus HEIC, batch of 20, memory.
4. **Launch cost** of reading the catalog from 2,000 item files.

## Order

1. Spikes 1 and 4.
2. Catalog, folder, staging, and keeping new frames into the library, plus migration. The
   Library and editor read files; the editor autosaves one variant. Export to Photos and Share
   at a fixed preset so nothing regresses.
3. Export sheet: sizes, formats, RAW, location, batch, export records and ● dots.
4. Variants: duplicate, strip, rename, main.
5. Original states: missing, relink, preview editing, folder reconnect, rebuild from folder,
   staging cleanup.

## Open questions for the owner

- Delete: is the provider's trash enough, or do we want a Keepers "Recently deleted"?
- Re-export to Photos: should the default be **Add as new** or **Replace**?
- Should the folder be organised by year/day (proposed) or flat?
- Keep the camera's in-camera JPEG as well? (Today's saves render their own JPEG from the RAF.
  The plan keeps only the RAW and regenerates everything else.)
- Merges: keep only the merged DNG (proposed), or also the source frames?
