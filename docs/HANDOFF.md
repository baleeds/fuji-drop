# Handoff: continuing Fuji Drop (now Lightsmith) locally

Written Nov 27, 2026 when development moved from a cloud session (no Mac, builds via GitHub
Actions) to Claude Code running on the owner's Mac.

## Name and look (Nov 27, 2026)

The app is called **Lightsmith** (Keepers until Dec 13, 2026). The bundle IDs
(`$(BUNDLE_ID_PREFIX).fujidrop`) stay "fujidrop" on purpose: a new bundle ID would install as a
separate app and lose picks/saved state. Targets, the `LightsmithKit` module and the log subsystem
were renamed with the app. The icon
(stacked prints, the top one lifted out with a green check) is drawn in `tools/icon/icon.py`;
run `tools/icon/render.sh` after changing it. Accent colour is the icon's green (`AccentColor`).
The connect screen walks through the three plug-in steps; a TipKit tip on the moments feed
explains the save circle until the first save.

## What this is

An iPhone app (iPhone 16, iOS 27.2) that pulls a day's shots off a Fujifilm X-T1 over USB-C,
groups them into moments, suggests the best frame, lets the owner compare and pick, and saves
picks to Apple Photos as RAW+JPEG. Background: [leverage-research.md](leverage-research.md).
Measured results: [spike-findings.md](spike-findings.md). Read both first.

Branch: `main` (the trunk since Nov 27, 2026; it replaced `claude/optimistic-meitner-15tlsd`). Commit and push there.

## Owner's preferences

- Shoots **RAW only** (no in-camera JPEG); edits in Capture One / Apple Photos, so Fuji colors
  don't matter. The RAF must be the Photos editing base (done; shows as "RAW+JPEG").
- Wants a **photo-first UI**: big images, minimal metadata and controls.
- **Grouping defaults are confirmed** (burst 3 s, split Δ > 0.6, join 180 s / Δ < 0.3).
  They're the **Balanced** preset in Settings › Moments (Fewer / Balanced / More,
  `MomentGrouper.Preset`, kept in `grouping.v1`); Fewer and More are first guesses either side.
- Shown to people as **"saved"**, not "selected": tapping the circle saves to Photos. The day's
  toolbar "N saved" button filters the day to moments with saved frames.

## Build and run on the Mac

```sh
xcodegen generate            # after adding/removing files; Config/Local.xcconfig holds team + bundle prefix
xcodebuild -project Lightsmith.xcodeproj -scheme Lightsmith -destination 'generic/platform=iOS' build
swift test --package-path Packages/LightsmithKit
```

Install/launch on the iPhone over Wi-Fi with `xcrun devicectl` (list devices with
`xcrun devicectl list devices`). **Install Release builds on the phone**
(`-configuration Release`): Debug compiles Swift with `-Onone` and LibRaw with `-O0`, and the
pixel loops (sharpness, LibRaw, HDR merge, DNG writing) run many times slower, enough to heat
the phone. Debug is only for stepping through code in Xcode. The camera can only be tested on the phone, by the owner.
The app's log mirrors to the console under subsystem `Lightsmith`, and to Settings › Log in the app.

## Layout

- `Packages/LightsmithKit`: camera session (ImageCaptureCore), PTP + RAF header parsing, preview
  cache, moment grouping, time sampling, Vision feature prints, RAW→JPEG rendering, Photos saving.
  The import and culling flow lives here too (`Import/`), for the iPhone and the coming Mac:
  `CullingModel` (shots, days, moments, scores, merges, picks), `ShotSource` (camera or files),
  `KeepQueue` (saving one at a time) calling a `KeepDestination`, `PickBook` + `CullingStore`
  (picks and keeps; `UserDefaultsCullingStore` keeps the app's keys), and `ImportConfiguration`
  (the phone's limits). Pure-logic parts have XCTest tests.
- `Apps/Lightsmith`: the main app, a UI over the kit's `CullingModel` (`CullingModel+App.swift`
  adds Photos as the keep destination, the phone's limits and UIKit images). Opens on the **Library** (keepers still in Photos, by day →
  moments feed → viewer with Edit / Remove / Delete; `LibraryModel`, `LibraryViews`). With a
  camera session a Library | Camera switch shows the card: days → moments feed (one
  full-width photo per moment, save circle on each) → `MomentViewer`. See [LIBRARY-PLAN.md](LIBRARY-PLAN.md). Settings sheet has
  grouping, a "show grouping details" toggle, saving, preview storage, log, and disconnect.
- `Apps/Spike`: the X-T1 spike app used to answer the risk questions. Keep for reference.
- `.github/workflows/build.yml`: CI on GitHub's macOS runners (Xcode 26.6 / iOS 26.5 SDK only).

## Fixed: grey collages and moment photos

Day collages and moment photos stayed grey: the preview queue found cached previews instantly but
thumbnails never appeared. Cause: blocking ImageIO + Vision work in `Task.detached` starved Swift's
cooperative thread pool. Commit `10780b0` moved it to GCD queues (`Background`, now in
`Packages/LightsmithKit/Sources/LightsmithKit/Support/Background.swift`).
**Verified on device Nov 26, 2026:** cached previews decode in 0.03–0.04 s, Vision prints in
0.2–0.3 s, and collages fill in. Keep blocking work off the cooperative pool (use `Background`).

## Selecting and viewing (Nov 27, 2026, not yet checked on device)

- Navigation is Days → Moments → `MomentViewer`. The viewer replaces the old frame list, zoom
  sheet and compare screen: one zoomable frame, filmstrip below, swipe at fit zoom to step;
  Compare splits into two locked-zoom panes (RAW full resolution), the filmstrip fills the
  second pane, Swap exchanges them. Single-frame moments have no filmstrip.
- `SelectionCircle` (top-left of every photo; on a moment tile it toggles the tile's photo and
  shows the moment's count) replaces picks: any number per moment. Selecting saves to Photos
  automatically (`KeepQueue`); deselecting an unsaved frame unqueues it, a saved one asks iOS
  to delete it from Photos (stays selected if kept). Day collages and the moments toolbar
  show selected counts. Unsaved selections re-queue on every connect.

## Connection lifecycle (Nov 27, 2026, not yet checked on device)

- Unplugging mid-session keeps everything and shows `ReconnectOverlay` over the current screen
  (also over compare and the zoom sheet, via `.reconnectOverlay(model)`). Camera work stops;
  analysis of previews already on disk carries on.
- Reconnecting the same camera (`CameraSession.cameraID`: the model name; iOS has no serial) resumes:
  shots are rebuilt from the new catalog and keep their analysis when `Shot.key`
  (camera/name-size) matches; files gone from the card drop out ("Not on this card" screens);
  the open day re-queues. Late results only land if the key still matches.
- A different camera clears the session and pops to the day list. Settings › Disconnect ends
  the session and returns to Connect. Previews are cached per camera (`PreviewCache.scoped`).
- Picks are keyed by `Shot.key` (`picks.v2` in UserDefaults; earlier picks were dropped).

## Other Fujifilm bodies (Nov 27, 2026, only the X-T1 tested)

- Fuji only: shots are `.RAF` files, previews come from the RAF header. Other brands connect but
  show "No Fujifilm RAW files".
- `FujiCamera` (from `cameraID`, the model name) knows the sensor: Bayer bodies (X-A, X-T100/200,
  X100, XF10, GFX) get RAF saves only; DNG and Merge are hidden. Unknown names count as X-Trans.
  `XTransDecoder` refuses non-X-Trans files itself (`filters != 9`) as a backstop.
- 40 MP bodies (X-T5, X-T50, X-H2, X100VI, X-E5) decode to ~240 MB a frame: the merge sheet
  warns it may run out of memory. Not measured.
- Newer bodies call the USB mode USB CARD READER; check one connects before relying on it.

## Import from the phone (Dec 1, 2026, not yet checked on device)

The Connect sheet also offers **Choose RAFs on this iPhone**: a folder in the Files app (searched
with all its subfolders: On My iPhone, iCloud Drive, an SD card reader or a USB drive) or
individual files. It's a session like a camera's (`CullingModel.importFiles`, `cameraID` =
`CullingModel.filesID`, still "Phone"): days, moments, compare, the editor, saves and Merge all work the same.
- RAFs only, like the card: other formats count as skipped. Shots pair by folder + basename.
- Dates come from EXIF, else the file's modification date (iCloud files not yet downloaded use
  that, and download only when their preview or RAF is read).
- Shot ids stay flat file names (`DSCF0001`, `DSCF0001 (2)` when folders share one); the key
  carries the path below the picked folder.
- The RAF is copied into the RAF cache when needed (`LocalFiles.copy`, a coordinated read), so
  everything downstream reads a local file as it does after a camera download.
- Plugging in a camera replaces a phone session. Code: `LightsmithKit/Library/LocalFiles.swift`.

## Gotchas learned the hard way

- Apple's RAW engine renders X-T1 RAFs 1–2 stops dark when the camera used DR200/DR400 (Fuji
  underexposes the RAW and only lifts its own JPEG). `RAWRenderer.renderImage(matching:)`
  sets `CIRAWFilter.exposure` from a draft render vs the embedded preview (`Brightness`),
  for compare and saved JPEGs. The RAF itself is untouched; Photos/Capture One develop it.

- ImageCaptureCore callbacks can fire **more than once** (seen with
  `resetControlAuthorization`). Always bridge through `CameraSession.withTimeout` (resume-once).
- iOS **denies camera control** without prompting, so PTP commands (clock sync) get no answer.
  Contents access (files, partial reads, downloads) works.
- `xcodegen generate` wipes signing chosen in Xcode's UI; keep it in `Config/Local.xcconfig`.
- iOS 27 APIs (`originalResourceChoice`) are guarded with `#if compiler(>=6.4)` because CI only
  has the iOS 26.5 SDK. Local Xcode 27.2 compiles them.
- `.iOS(.v26)` in Package.swift needs `swift-tools-version: 6.2`.
- The X-T1's USB mode must be **MTP(PTP)**; cable is USB-C to micro-USB (data-capable).

## Next steps after the bug

1. ~~Best-shot scoring~~ (built Nov 27, 2026, **not yet checked on device**): `ShotScorer` measures
   focus (Laplacian variance, sharpest quarter of 64 px tiles on the faces or salient subject),
   face capture quality and aesthetics on each 1920 px preview; `BestShot` ranks within a moment
   (focus 55 %, aesthetics 25 %, faces 20 % when any frame has one). The feed's hero is the
   suggested pick once all frames are scored; the detail view stars it. Turn on "Show grouping
   details" to see each part of the score, and calibrate the weights on real bursts. Scores
   and feature prints are saved next to each cached preview (`PreviewCache` sidecars,
   `SavedAnalysis`), thrown away when iOS changes or its version is bumped: bump
   `scoreVersion` whenever what `ShotScorer` measures changes, `printVersion` for `FeaturePrinter`. The moment on screen is scored
   first (`prioritizeScoring`). Face close-ups (Faces button in the viewer) use the saved boxes.
2. ~~Compare screen~~ (built Nov 27, 2026, **not yet checked on device**): Compare in a moment's
   detail view (toolbar, or long-press a frame) opens two frames with zoom/pan locked together
   (`ZoomGroup` in `Zoomable.swift`). Winner stays: top/left is the favourite, bottom/right the
   challenger; tap the filmstrip to challenge, "Pick this" swaps, "Pick" saves. Picks persist in
   UserDefaults keyed by file name + size, one per moment; long-press a frame to pick/unpick.
   Frames show tips for likely flaws ("Soft focus", "Eyes closed", "Face unclear";
   `BestShot.Flaw`), which also cost 25 % of the score each. Eyes closed uses Vision landmark eye
   outline height/width < 0.15 on faces ≥ 6 % of frame width; "eyes" in the details label shows
   the value for calibration.
   **Full resolution** (built Nov 27, 2026, not yet checked on device): opening compare downloads
   both shown frames' RAFs (`CullingModel.rawURL`, kept in `RawCache`, last 6, cleared on
   disconnect) and decodes them with `RAWRenderer.renderImage` on a serial queue; each pane
   swaps the preview for the full image with the same viewport and shows a "RAW" badge.
   The preview queue pauses while a RAF downloads. Compare allows 8× zoom (100 % ≈ 4.2×
   stacked, ≈ 5.5× side by side). Saving a pick should reuse `rawURL` (cached after compare).
3. ~~Save picks~~ (built Nov 27, 2026, **not yet checked on device**): `KeepQueue` saves picks one
   at a time in the background (RAF via `CullingModel.rawURL`, full-size JPEG via
   `RAWRenderer.renderJPEG`, pair via `PhotoSaver` with the RAF as editing base and the camera's file
   names). Selecting a frame queues it. `SaveBar` sits
   under the whole navigation stack, above the reconnect overlay; unplugging pauses it
   (`rawURL` waits for the camera). The next pick's RAF downloads while one renders, and a
   RAF compare already decoded isn't decoded again.
   Saved picks are remembered by `Shot.key` (`saved.v1`) and shown with a green check.
   Still to do: location borrowed from nearby iPhone photos (estimate the camera clock offset).
4. Share: hand off to Instagram via the share sheet.
5. LibRaw decoding (built Nov 27, 2026, **not yet checked on device**), see `docs/HDR-PLAN.md`
   (status section first):
   - Settings › Saving › Save RAW as **DNG** converts each save on the phone (LibRaw decode,
     51 MB lossless-JPEG linear DNG, JPEG from the same decode); RAF stays the default. "Also
     keep RAF files" copies originals to Documents/RAF (Files app). `savedFormats.v1` records
     each save's format.
   - HDR: brackets get a "Bracket" label and skip ranking; Merge in the viewer adds an "HDR"
     frame that compares, selects and saves like any other (DNG + JPEG).
     Merges are disposable (`Caches/Merges`, 8 kept, iOS may clear them) and are **never
     started automatically**: only Merge, Retry and Merge again call `CullingModel.merge`. A
     merged frame whose files are gone shows dimmed with Merge again; a selected one waits
     to save until it's merged again (`SaveError.needsMerge`).
   - Settings › Acknowledgements has LibRaw's notice.
6. Noise in the editor (built Nov 29, 2026, **not yet checked on device**), see
   `docs/NOISE-PLAN.md`: a Noise tab with Apple's noise reduction tuned per ISO for RAFs
   (`NoiseTuning`, first-guess table: calibrate with the rawprobe Noise step).
7. **One Merge for noise and range** (built Nov 29, 2026, **not yet checked on device**), see
   `docs/STACK-PLAN.md`: brackets, bursts and bursts of brackets (up to 6 frames) merge with
   every frame weighted by the light it gathered, wherever it agrees with the reference
   (`FrameMerger`, `MergePipeline`, `MergeGroups`). Replaces the anchored HDR merge and editor
   burst stacking.
