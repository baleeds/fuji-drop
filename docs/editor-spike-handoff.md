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

## Open questions for the owner (unanswered)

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

## Next steps

1. Build FujiDropSpike to the iPhone, connect the X-T1, run check 5 on: foliage/fine texture,
   ISO 3200+, a DR400 shot, bright skies, the widest lens. Copy the report.
2. Fix anything that misbehaves on device (it has only been compiled, never run). Likely
   suspects: MakerNote tags, float render stats, crop coordinates, memory on full-res crops.
3. Record findings in `docs/spike-findings.md`. Decide: is Apple's X-Trans demosaic good
   enough, or is LibRaw needed? Does DR need manual compensation? Is lens correction applied?
4. Get answers to the open questions, then start stage 1 of the editor.
