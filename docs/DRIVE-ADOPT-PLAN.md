# Bringing a Drive archive into the library in place (draft, Dec 23, 2026)

**Status: done and removed, Dec 24. The archive was brought in by copying (below, "Dec 23:
copy, not move"); the owner reported it all working. The tool (`DriveAdoption`, the Mac's
owner-only section behind `-library.driveAdoptTool`, the full-Drive sign-in) was then taken
out of the app. Its last state is commit 0549ae7 ("Drive archive import: copy in Drive, as it
was run"). Photos brought in still carry `adopted`, `adoptedFrom` and `adoptedSource` in their
`appProperties`; nothing reads them.**

The owner has about 2 TB of already-culled photos in Google Drive: a folder of folders, each
holding RAWs (mostly RAF, some Canon CR2/CR3 and Sony ARW from SLT bodies) with the JPEGs
exported from them alongside. They should become library photos without a single original
going down to a device and back up: at the owner's ~0.5 MB/s upload that would take about six
weeks, and copying inside Drive would need another 2 TB (about 1 TB is free).

## Decisions (from the owner)

- **Every RAW becomes a library photo**, with one variant named "Original" and no culling: they
  were culled when they were kept.
- **JPEGs are left out.** They are exports of the RAWs beside them. They, and anything else that
  isn't a RAW, stay where they are.
- **RAF, CR2, CR3 and ARW** (and NEF, DNG, ORF and RW2, which cost nothing extra) come in.
- **Full Drive access is fine for the owner**, for this one migration. Future users are a
  separate question (below).

## Why it needs the app's help

- Lightsmith signs in with `drive.file`: it only sees files it made. A photo dragged into
  `Lightsmith Library` in Drive's web page is invisible to it.
- The library is records, not files. The Drive store (`DriveStore`) counts an original only in
  `Originals/` with `appProperties.key`, and a photo only with its file in `Records/`.
  `appProperties` are private to the app that set them, so no outside script can tag files for
  Lightsmith.

## The shape

A move in Drive is a metadata change: no bytes travel, and nothing is stored twice. So each RAW
costs three small requests and one small download:

1. **Move** the file into `Originals/` (`files.update` with `addParents`/`removeParents`),
   renamed if the name is taken (Fujifilm numbers wrap at 9999, so `DSCF0001.RAF` is in many
   folders), and tagged with `appProperties`: `key`, plus `adoptedFrom` (the folder it came
   from), so the move can be undone and the folder can become an album one day.
2. **Read its embedded preview** with ranged downloads, through the same `RAWContainers` reader
   the camera path uses over USB: a RAF's header and its ~1920 px JPEG (about 1 MB), a TIFF
   RAW's IFDs and its JPEG. A HEIC of it becomes the photo's shared `preview.heic`, so no
   device needs the original to show it. Capture date comes from the preview's EXIF.
3. **Write its record file** (item and variant together, one create) in `Records/`.
4. **Upload its preview** to `Previews/`.

Order matters as in a keep: the original first, so no device sees a record without its file.
The records and previews are made through the store's own `drive.file` client, so every device
can read them; only the move uses the full-access client.

About 60,000 RAWs at ~34 MB each. With six photos in flight: a few hours of requests and about
60–100 GB of preview downloads (~1.5 hours at the measured 16 MB/s down).

### Formats

| Format | Preview | Notes |
| --- | --- | --- |
| RAF | `RAFHeader`, as over USB | |
| ARW (SLT bodies too) | `TIFFRAWHeader`: IFD0's JPEG (0x201/0x202), as a NEF's | no change |
| CR2 | `TIFFRAWHeader`: IFD0's JPEG strip (compression 6, StripOffsets) | small addition; a full-size JPEG, 2–4 MB |
| CR3 | Drive's own thumbnail (`thumbnailLink`, asked at 1920 px) | ISO-BMFF, no parser here yet |
| anything that fails | Drive's thumbnail, else none | the library renders it from the original later |

Editing works on all of them through Apple's RAW decoder. Fujifilm-only features (film
simulations, DR mode from the MakerNote) don't apply to the Canon and Sony files, as before.

### Keys and names

- **Key:** `Shot.key(camera:name:size:)` with the model from the RAW's header ("X-T1",
  "Canon EOS 5D Mark III", "SLT-A77V") and the file's own name. Devices match frames on the
  name and size (`Shot.fileIdentity`), so the same frame later found on a card shows as kept.
- **Already in the library** (same key): skipped, left where it is, and listed.
- **The same frame twice in the archive** (same name and size in two folders): the first comes
  in; the others are skipped and listed.
- **Names:** the store's own rule (`DSCF0001`, `DSCF0001-2`, …), from the names it knows after
  a sync, so the scan's plan and the store never disagree.

### Resuming

The job keeps no state of its own. Run again, it scans the folder for RAWs still there, and lists
`Originals/` for files it moved (`adoptedFrom` set) whose photo has no record yet (stopped
between the move and the record), and finishes those without moving them again. Stopping is
always safe.

## Dec 23: copy, not move

The first trial on the real Drive moved one RAF (DSCF0440.RAF) into `Originals/` and stopped at
step 0: the library's `drive.file` sign-in got "not found" for it. A file the app only moves
isn't the app's own.

The owner chose to copy instead (over signing the library in with full access, or Picker):

- The full-access sign-in copies each RAW into `Originals/` (`files.copy`, inside Drive: no
  bytes through the device). The copy is made by the app, so the library's `drive.file` sign-in
  should read it; step 0 now checks that on the first copy, and takes the copy back if not,
  leaving the archive as it was.
- Each copy is checked against its original (size and MD5) and tagged `adoptedSource` (the
  original's ID) beside `adoptedFrom`.
- After the photo's record and preview are written, the original goes to Drive's **trash**
  (owner's choice). The app never deletes anything for good; the owner empties the trash. Drive
  also empties its trash by itself after 30 days.
- Trashed files still count against storage, so a run stops before a copy would leave less than
  5 GB free (`spaceMargin`); the owner empties the trash and scans again. The owner estimates the
  archive at about 700 GB (not the 2 TB above), against about 1 TB free.
- Google limits each account to 750 GB of uploads a day, and copies count as far as is known;
  a run past it gets errors for the rest of the day, listed as failed, and a scan the next day
  finishes them.
- Resuming: a copy whose original is still in the archive is found again by its
  `adoptedSource`, and finished without copying again. The file the first trial moved is copied
  in place, and the moved file put in the trash.
- Already in the library: put in the trash too (owner, Dec 23); told by content since the second
  run (below). Second copies within the archive (the same content) are still left where they are.
- Second real run (Dec 23): 650 RAWs were taken as "already in the library" by name and size,
  but weren't (owner). Two frames can share both: Fujifilm numbers wrap at 9999, and
  uncompressed RAFs are all one size. Since then what's in the library is told by content: the
  scan lists every original in `Originals/` with its MD5. The same content: to the trash. The
  same name and size but other content: brought in as its own photo, its key taking its new
  name ("DSCF0001-2"), since two photos can't share a key. The same name and size as a photo
  whose original isn't in Drive yet: left and listed ("can't tell yet").
- After review (Dec 23): any failure of step 0's photo stops the run, not only "can't read"
  (a network error mustn't let the rest go unchecked); the library's own folders can't be
  scanned (their originals would match themselves and go to the trash); a scan waits for a full
  sync first, so photos kept elsewhere meanwhile aren't brought in twice; a stopped run keeps
  its report.
- The trial on one folder (Dec 23): 97 brought in, none failed, 2.54 GB of originals to the
  trash, one renamed (DSCF0272 → DSCF0272-2), 4 already in the library, 65 JPEGs left. Step 0
  passed: the library reads the copies. The owner checked the photos on the iPhone: they work.

## Step 0: check that moved originals stay readable

The open question: once the full-access client has moved a file, can the library's
`drive.file` sign-in (on the iPhone too) read it? Google's documentation covers files an app
*created* or the owner *opened with it*; a file moved by the same app under a wider scope may
or may not count.

So the job checks for itself: it brings in **one** photo, then asks for that original through
the store's own client. If it can't be read, it stops before the rest and says so. The way on
then is for the owner's devices to sign the library in with full access too (testing mode
allows it for the owner), which is a setting, not a format change.

## Where it runs

The Mac, in Library settings, behind a hidden switch so it never shows to anyone else:

```sh
defaults write <bundle id> library.driveAdoptTool -bool YES
```

1. **Sign in for the import** (a second Google sign-in, full Drive scope, kept apart from the
   library's own: tokens under their own Keychain account, so the library never runs on the
   wider scope).
2. **Paste the archive folder's link** (`drive.google.com/drive/folders/<id>`).
3. **Scan:** RAWs by type and size, what's left out (JPEGs and others, by extension), what's
   already in the library, duplicates, and renames.
4. **Bring In:** progress, Stop; the check in step 0 runs first. At the end the library syncs and
   writes `snapshot.json`, so a new device reads one file instead of 60,000.

## Costs on each device

The library keeps a ~0.4 MB preview of every photo on each device
(`Application Support/Library/Previews/`). For 60,000 photos that is about 24 GB, on the
iPhone too. That's beyond this migration; options for later: smaller previews for photos
never opened, or previews fetched on demand with a cap.

## Future users

- Full Drive access is a **restricted scope**. A published app that asks for it needs Google's
  verification and a yearly third-party security assessment. Not worth it for one import.
- So the tool stays owner-only, and the scope is asked for only by it. Before publishing, take
  `drive` off the OAuth consent screen; nothing else uses it.
- For a user with an archive already in Drive, the candidate is **Google Picker**: files the
  user picks there are granted to the app under `drive.file`, which needs no assessment. To
  check with a small spike before promising anything: whether picking a *folder* grants the
  files in it, and how Picker (a web page) works inside the iPhone and Mac apps.
- Everyone else uses the normal import, which uploads only what they keep.

## Order

1. This plan.
2. Engine in LightsmithKit, tested on `FakeDrive`: moves, scan, preview by ranged reads (CR2
   strip included), records, resuming, the visibility check. (`DriveAdoption`)
3. The Mac's owner-only section in Library settings.
4. Owner: a trial on one small folder; check the photos on the iPhone; then the rest.
5. Later, separately: per-device preview size; Picker spike for other users.
