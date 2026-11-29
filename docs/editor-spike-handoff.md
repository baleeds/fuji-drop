# Handoff: in-app RAW editor + spike check 5

Context for continuing this work in a local Claude Code session. Read this, then
`docs/HANDOFF.md` and `docs/spike-findings.md` for the rest of the project.

Branch: `claude/serene-brahmagupta-j1gcwp` (pushed). CI (unit tests + both iOS builds) passes
on commit `db1762b`. Nothing has been run on a real device yet.

## What the owner wants

An in-app editor, applied before saving to Photos, with:

- **Adjustments:** exposure, white balance (temperature/tint), highlights, shadows, whites,
  blacks, saturation, vibrance. Bonus: **dehaze** and **smart contrast** (owner's idea: boost
  contrast inside clusters ("globs") of histogram values).
- **Scopes:** the owner uses a **vectorscope** for white balance and exposure in their main
  workflow and hasn't seen one in phone photo editors. That's the differentiator. A luma
  waveform alongside it (vectorscope shows chroma only).

The owner said: "If I do it, I need basically all adjustments", so a three-slider editor
isn't worth building on its own.

## Already established (don't re-litigate)

- **Edits can't travel to other apps on the RAW.** Photos adjustment data is only readable by
  the app that wrote it; Lightroom/Capture One importing from Photos get the bare RAF. XMP
  sidecars work only for folder-based imports, and Apple vs Adobe colour science differ.
  The owner found this unhelpful as a direction; don't push it.
- Photos on iOS 27 already edits from the RAF (`originalResourceChoice = .raw` in
  `PhotoSaver`), so Photos' own sliders work on RAW after saving. The in-app editor's value is
  doing it before saving, with scopes, and getting the shared JPEG right.
- Owner shoots RAW only and edits in Capture One / Photos (from `HANDOFF.md`).

## Proposed design (agreed in outline, not started)

| Adjustment | Approach |
|---|---|
| Exposure, WB | `CIRAWFilter.exposure`, `neutralTemperature`/`neutralTint` (RAW domain); tap-to-neutralise via `neutralLocation` |
| Saturation, vibrance | `CIColorControls`, `CIVibrance` |
| Whites, blacks | Tone curve end points (custom colour kernel / LUT) |
| Highlights, shadows | Start with `CIHighlightShadowAdjust`; better: custom edge-aware local tone operator (halo risk) |
| Smart contrast | Clip-limited histogram equalisation as a global curve, blended by slider. CLAHE (tiled) later if needed |
| Dehaze | Dark channel prior from CI min/blur filters + custom kernel |
| Vectorscope / waveform | Downsample preview to ~256 px, bin CbCr / luma with Accelerate, log-intensity plot, skin-tone line + target boxes |

Pipeline: RAW decode (exposure/WB) → linear half-float, extended range (no clamping) → tone →
colour → output. Staging: (1) editor + scopes, (2) smart contrast, (3) dehaze + better
highlights/shadows.

Quality traps to design for: preview/final mismatch (scale local-operator radii with
resolution), banding in 8-bit JPEG (consider 10-bit HEIC P3), halos, scopes must read the
output-space image, SDR preview on the HDR screen, version the stored settings.

## Owner's answers (Nov 28, 2026)

- **Role: final.** The in-app edit is often the only edit, so the bar is high: no banding, halos
  or preview/final mismatch.
- **Output: 10-bit P3 HEIC.**
- **Placement: after saving a pick**, from the viewer; not on the compare screen.
- **Crop and straighten: yes**, in stage 1.
- **Phone check:** Apple's default about 1 stop darker than the camera; Apple vs LibRaw detail
  comparable; LibRaw colour "a lot different", so the final renders through `CIRAWFilter`.

- **Scopes: the owner's tool is "Scopes 2" (Jakub Fober).** Build its two panels they use:
  - **Vectorscope** (the big one): hue ring around the edge, target circles for R, Mg, B, Cy, G,
    Yl, a skin-tone line (between R and Yl), log-scaled density, and a zoom (theirs shows ×1:2).
  - **Luma waveform**: image x across, luma 0–100 % up, gridlines every 10 %, white dots.
  - Skip its RGB waveform/parade (16–235 scale, bottom left): not used.

Still open (defaults proposed): starting look = Apple's, matched to the camera JPEG's
brightness; copy/paste settings later.

## Open questions for the owner (original list)

1. Is the in-app edit the final, or a share copy while Capture One stays master? Sets the
   quality bar.
2. Output: 8-bit sRGB JPEG or 10-bit P3 HEIC?
3. Starting look: Apple default or a flatter base? (Fuji film sims can't be reproduced.)
4. Copy/paste settings across a moment or day?
5. Crop/straighten needed?
6. Edit on the compare screen or only after picking?
7. Scope conventions: which app (Resolve, Premiere, FCP), waveform scale.

## What was built: spike check 5

**`Packages/FujiDropKit/Sources/FujiDropKit/Camera/FujiMakerNote.swift`**: bounds-checked
EXIF → Fuji MakerNote parser over the RAF's embedded JPEG. Exposes `effectiveDynamicRange`
(DevelopmentDynamicRange 0x1403, else AutoDynamicRange 0x140B) and `dynamicRangeStops`.
Tag numbers are from ExifTool's FujiFilm table and **unverified on real X-T1 files**; the
report prints raw values so they can be checked. Tests: `FujiMakerNoteTests.swift`
(synthetic JPEG, truncation fuzz).

**`Apps/Spike/RAWProbe.swift`**: runs on the selected RAF, steps in order:
1. `metadata`: EXIF, ImageIO `{MakerFuji}` dump, parsed MakerNote, CIRAWFilter support flags
   and defaults (decoder version, lens correction, NR, etc.).
2. `lookAndBrightness`: Apple default render vs camera's embedded JPEG; log-average luminance
   EV gap, interpreted against DR stops (does Apple ignore DR200/DR400?).
3. `highlights`: % clipped at 0 vs −2 EV; float render (EDR 0 and 1) → % above 1.0, max.
4. `lensCorrection`: on/off render + mean difference, if supported.
5. `detail`: 640 px 100% crops (busiest area + centre), default vs NR/sharpening off, to
   expose X-Trans demosaic artifacts.
6. `previewSpeed`: 1290 px re-render times: RAW re-decode per change, draft mode, and a
   CI adjustment chain on a cached decode (target < 33 ms).

**`Apps/Spike/SpikeModel.swift`**: check 5, `testRAWRendering()`, results appended to the
report. **`Apps/Spike/SpikeView.swift`**: section 5 with comparison thumbnails and a
`CompareView` that flips between versions (100% / fit). README "Running the spike" updated.

## Editor status (Nov 28, 2026)

**Stage 1 done and working on the phone** (owner: "works amazing"). Code: `FujiDropKit/Editor/`
(`EditSettings`, `ToneCurve`, `EditRenderer`, `Scopes`, `PhotoEditor`) and the app's
`EditorModel`, `EditorView`, `ScopeViews`, `CropOverlay`; Edit button in `MomentViewer`.
Saves are Photos edits (RAW stays original, 10-bit P3 HEIC rendered, settings as adjustment
data `fujidrop.keepers.edit` v1). Zoom/pan with scopes of the visible area and a full-res
re-render of the zoomed region. Launch with `-editLatestRAW` (devicectl) to open the editor on
the newest RAW in Photos without the camera.

**Stages 2 and 3 built Nov 28, 2026 (not yet checked on the phone).** `EditAnalysis` measures
a 512 px copy of a 1500 px decode (the preview's own decode, so no extra RAW decode; the save
decodes at 1500 px to measure identically): luminance histogram, airlight, haze map (eroded dark
channel) and a base layer (self-guided filter on log luminance). Small maps are laid over the
image with `CIEdgePreserveUpsampleFilter`. Pipeline in `EditRenderer.finish`: dehaze → global
curve → local highlights/shadows (gain in stops by region brightness, `ToneCurve.localStops`) →
smart contrast (clip-limited histogram equalisation after the global curve, blended) → colour →
geometry. Settings version 2: Highlights/Shadows mostly local (30 % global); version-1 edits
render as before. Checked on the Mac with the owner's RAFs: no halos at tree/sky edges after
switching the base layer to a guided filter; dehaze no longer blotches thin twigs (each pixel's
own dark channel caps the map; gain ≤ 2.9×); preview vs full mean difference 1.3–4.6/255 (1.3–3.4
of it is Apple's decode at different sizes). Known: Highlights −1 turns sky that's clipped in
the RAW flat grey.

**Exposure shoulder and People tool (Nov 28–29, 2026).** Raising Exposure rolls the top off
filmically (extended Reinhard from a knee, 78 % at +1.5 EV, meeting white at the decode's
measured peak). People tab: Vision person segmentation (accurate, from a fixed decode so it
doesn't move with exposure/WB), skin = person mask × skin-colour likelihood around the
vectorscope's skin line. Sliders: People Exposure/Contrast, Skin Warmth/Saturation/Hue; Show
Mask tints people white and skin warm. Masks kept at 1500 px so adjustments don't spill past
outlines. Known: hair close to skin colour (reddish) counts as skin.

**Masks tab (Nov 29, 2026).** The People tab became **Masks**, with targets People, Sky, Greenery
and Water. Scene targets come from a bundled Core ML scene model (SegFormer-B0, ADE20K) and get
Exposure/Contrast/Warmth/Saturation/Hue; the person mask is subtracted from each so the targets
work together. Settings version 4 (with Noise). Details: [scene-masks-spike.md](scene-masks-spike.md).

**Noise (Nov 29, 2026):** Noise tab with ISO-tuned RAF noise reduction and burst stacking;
see `docs/NOISE-PLAN.md`. Stacking needs the camera session (it downloads the burst's RAFs),
so it's offered only when the editor opens from the moment viewer.

**Stage 4 (owner, later): split import from editing.** Editing only needs a saved Photos asset,
so it shouldn't need the camera plugged in. Keep the editor modular (it takes only an asset ID)
so it can move to its own place in the app.

## Next steps

Updated Nov 28, 2026 (local session). The spike branch is merged into `main`. Check 5 was run on
the Mac against the owner's own RAFs (`tools/rawprobe`); results and fixes are in
`docs/spike-findings.md` under "Check 5". MakerNote tags, DR behaviour, lens correction,
highlight headroom and demosaic are answered.

1. ~~Phone timings~~ done Nov 28, 2026 (see `spike-findings.md`): RAW re-decode 45–50 ms, cached
   chain 2–4 ms, LibRaw fits in memory. Sliders run on a cached decode; re-decode on release.
2. Get answers to the open questions above, then start stage 1 of the editor. Design inputs from
   check 5: starting exposure = match to the embedded JPEG (`RAWRenderer.matchExposure`), not DR
   stops; decode with `CIRAWFilter` for preview (EDR 1 to keep highlight headroom); no lens
   correction available.
