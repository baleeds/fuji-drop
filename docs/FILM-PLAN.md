# Film engine

Written Nov 30, 2026. Every photo is rendered through a **film stock**: a physically based film
model (negative or slide, then print or scan) that does all the tone mapping. Picking the stock
is the first step of an edit. The Light sliders change the light reaching the stock, so they
reshape the stock's own tone curve instead of bending a finished picture. Read
`docs/HANDOFF.md` and `docs/NOISE-PLAN.md` first.

## Status: M0–M7 done (owner review on the phone pending for M5–M7); M8 next

Proven in Python on the owner's X-T1 RAFs (`samples/`, plus five high-contrast frames kept
outside the repo) and on CI with Core Image (`FilmPathProbeTests`). The Python is in
`tools/film-stocks/prototype/` (setup and how to reproduce every number: its README).

## Decisions

| Topic | Decision |
| --- | --- |
| First step of an edit | Pick the film stock (the **Stock** tab, first in the editor). |
| Default stock | **Standard**: today's look (Apple's default render) baked as a stock (M2), so an edit opens looking as it does now. Film stocks are one tap away. |
| Stock names | Real names (Portra 400, Kodachrome 64, …) for now; renamed if the app is ever distributed. |
| Intensity | In the **Stock** tab under the picker: mixes the chosen stock with Standard. Hidden when Standard is selected. |
| Grain, halation, vignette | The stock's effects, in the Stock tab. Grain and halation get subtle per-stock defaults (set in the stock's header); vignette starts at 0. All adjustable. Standard has no grain or halation by default. |
| Looks and effects | Hand-tuned looks (Chrome, Vivid Slide, Soft Slide, Portrait, Negative, Pastel Neg, Retro Slide, Golden, Cine, Bleach, Mono, Mono Red, Sepia) are **removed**; looks people want come back as stocks. Follow-ups: a chrome stock, black-and-white stocks (need more thought: spektrafilm has no B&W profiles). Grain, halation and vignette stay, as the stock's effects. |
| Imported `.cube` LUTs | Kept for now as **custom stocks**: listed in the stock picker after the bundled ones. A `.cube` expects a finished Rec.709/sRGB picture, so a custom stock is the Standard stock followed by the imported table; Intensity mixes it with Standard as for any stock. (A LUT made for log input would need its own input setting: not now.) |
| Before (press and hold) | Shows the **Standard stock with no edits**, keeping the current crop and straighten (Before stops showing crop changes). |
| Existing edits | Simplest for the code: no second pipeline. Older edits decode into the new settings (keeping crop, straighten, white balance, noise, masks; tone sliders reset) and open on Standard; their saved Photos renders are untouched until re-saved. |
| Highlights / Shadows | A blend of a **global** lift (by each pixel's tone) and a **local** one (by each region's brightness), applied to the light before the stock. |
| Local share | Exposed for now as two sliders, **Shadows · Local** and **Highlights · Local**, defaulting to **20 %** and **40 %**. Whether they stay visible is decided at the end, after the owner has used them for a while. |
| Black protection | Shadows fades out toward black. Protected black = the darker of the photo's darkest 1 % (on the smoothed region map) and **−6 stops** below mid-grey; the lift is zero there and full **2.5 stops** above it, judged by each region's darkness. Blacks stays the deliberate way to move the black point. |
| Whites / Blacks | Paper levels after the stock. |
| Starting exposure | Deterministic: the stock's exposure constant + the frame's DR stops (MakerNote). No matching against the camera JPEG; that becomes an optional Match Camera button. |
| Stock data | Baked offline from spektrafilm (CC BY-SA 4.0 data, GPLv3 code used only as a tool). Credited in the app's existing acknowledgements (`Acknowledgements.swift`, alongside LibRaw). |

## What was proven

| Question | Result |
| --- | --- |
| Can a stock be a LUT the phone runs per pixel? | Yes. A log-input 48³ LUT matches the full spektrafilm simulation to ΔE2000 mean 0.14, max 0.57 (33³: 0.26 / 1.09; 64³: 0.08 / 0.49). |
| Can Light sliders reshape the stock's curve? | Yes, by changing the light before the stock. Exposure walks the stock's curve; Highlights recover sky through its shoulder; Shadows open up through its toe; colour follows tone as on film. |
| Global or local Highlights/Shadows? | A blend. Pure global either compresses the band it moves or drags the mid-tones (the photo goes flat); pure local keeps mid-tones but looks less natural on shadows. The owner preferred mostly global, more local for highlights (table below). No halos at any mix, including hair against a window and ropes against sky. |
| Is Core Image's RAF decode linear with Apple's curve off? | Yes, with `boostAmount`, `localToneMapAmount` **and `shadowBias`** at 0 (M1): within 0.05 stop of the raw sensor values from 32 levels (of 16383) up on eight of nine samples, 0.16 in one coloured band of the ninth; exposure is an exact ×2 per stop. The planning probe's "black offset" was Core Image's default `shadowBias` (3); the DR200/DR400 bright-end slope it saw was LibRaw's luma as the referee, not the decode. |
| Dark RAFs, DR200/DR400? | Matching the stock's output to the embedded camera JPEG took +0.4 to +2.4 EV through Portra, but that is almost all metadata: minus each frame's DR stops, 6 of 8 frames land within ±0.15 EV of one constant (1.55 EV). So the start is **deterministic: stock constant + DR stops** (M3). |
| Are stocks distinct? | Through their own papers, with log input, on real photos: yes. The recognisable character still needs a per-stock lab layer (M7). |

Highlights/Shadows blends at equal visible strength (+8 L* in the shadows, −12 L* in the
highlights), three dusk RAFs, measured in L*:

| Mix (global / local) | Shadows: detail kept, mid-tones move | Highlights: detail kept, mid-tones move |
| --- | --- | --- |
| 100 / 0 | 1.05, +6.3 | 0.93, −9.7 |
| 66 / 33 | 0.99, +4.2 | 0.88, −6.6 |
| 0 / 100 | 0.87, 0.0 | 0.79, −0.3 |

Black protection, Shadows +100 at 20 % local, lift of the shadow band (L*): climbing frame (own
black −3.3) +7.4 unprotected, +2.5 uncapped, **+7.4 capped**; interior (−2.9) +7.6 / +1.8 /
**+7.6**; stage (−7.2) +4.9 in all three, backdrop kept black when protected.

## The pipeline

```
RAF ── CIRAWFilter: boostAmount 0, localToneMapAmount 0, shadowBias 0, white balance,
       noise reduction, lens correction, extendedDynamicRangeAmount 1      scene-linear light  M1
    ── × 2^(baseExposure + Exposure)          film exposure; base = stock constant + DR stops M3
    ── × 2^(tone gain map)                    Highlights, Shadows, masks, people, faces       M4
    ── halation                               on the light reaching the film                  M8
    ── Contrast: stops × (1 + c) around mid-grey                                               M4
    ── log encode  c = (log2(x / 0.18) + 8) / 14                                               M2
    ── STOCK: 48³ table (negative → print, or slide → scan) → display, mixed with Standard by Intensity
    ── Whites / Blacks: paper levels                                                           M4
    ── Vibrance, Saturation, grain (stock default, adjustable)
    ── straighten, crop
```

The decode, the analysis maps and the render scales stay as now (preview from a ~1500 px
decode, sharp detail renders of the zoomed area, full size on save). Everything after the
decode is per pixel or driven by maps sized as fractions of the frame, so all three match.

## Milestones

Each ends with a gate; don't start the next until it passes. Everything new sits behind a
`filmEngine` flag (a developer toggle in Settings) until M6; edits made without it render
exactly as now. No compiler in the planning sessions: every milestone lands with tests on the
sample RAFs. Since Nov 30 the RAFs are local only (`samples/` is git-ignored and the RAFs were
removed from history), so CI skips the RAF-based tests: run them locally with `swift test`
(or point `LIGHTSMITH_TEST_RAF` at a file). Tests that need no RAF, like `StockTests`, run on CI.

### M0. Tooling and stock data — done Nov 30

Done as below. `python -m filmstocks bake|check|fixture` (`tools/film-stocks/README.md`);
`FilmStock` loads `.stock` files and evaluates them on the CPU (the reference for the GPU path);
Portra 400 / Endura is bundled with the licence and a `CHANGELOG.txt` (the licence asks for
one). Gate met: ΔE2000 against the full simulation mean 0.09 / max 0.45 (CPU), 0.14 / 0.55
through `CIColorCube`, on 300 patches. One fix over the prototype: it matched mid-grey with
different scanner levels than it baked with, leaving its table 0.28 stop dark (mid-grey at
luminance 0.149); the new tables put it at 0.180. The prototype's exposure numbers (1.55 EV for
Portra) were measured through the dark table, so M3's constants come out about that much lower.
Also open from the M0 review: the prototype's `prep.py` clips the JPEG-matched linear decode at
1.0 before saving, about 2.5 stops over mid-grey, while the stock's range goes to +6, so the
Highlights measurements above were probably taken on clipped highlights. M4 re-measures locally
from the unclipped decode; check the Highlights rows there.


- `tools/film-stocks/`: `bake.py` (log-input bake: mid-grey matched, slides scanned directly,
  scanner levels per channel), `compare.py`, `localtone.py` (the global/local and black
  experiments), a README with the pinned spektrafilm commit and how to install it.
- Stock file format: `<id>.stock` = a small JSON header (name, film, print, log parameters,
  attribution, lab parameters) + a 48³ table as 16-bit floats (~0.6 MB). Bundled under
  `Packages/LightsmithKit/Sources/LightsmithKit/Resources/Stocks/` with `SPEKTRAFILM_LICENSE.txt`.
- Bake Portra 400 / Portra Endura first.
- Gate: `StockTests` loads the file and reproduces the Python render of a test patch set to ΔE
  < 1.

### M1. Linear decode — done Nov 30

- `EditRenderer.decodeLinear(source:settings:scale:)`: as `decode` (white balance, noise,
  exposure, headroom) with `boostAmount`, `localToneMapAmount` and `shadowBias` at 0.
- **No black offset to measure.** The 34–44 levels the planning probe saw are Core Image's
  default `shadowBias` (3.0 on every sample): it subtracts about 20/48/25 raw levels (R/G/B)
  beyond the RAF's black level (its tag, 1020–1024). Measured against the raw sensor values
  (black subtracted, negatives kept, 6×6 X-Trans tiles): LibRaw has no offset, Apple's default
  decode has that one, and with `shadowBias 0` it's gone. So there's no `BlackOffset`, no
  `EditSettings.blackOffset` and no LibRaw decode when an edit opens; the decode does no
  extra work (one filter parameter; not timed on the phone). Noise reduction is already 0 by default on these RAFs, and
  `boostShadowAmount` does nothing with `boostAmount` 0.
- DR200/DR400 bright end: within ±0.03 stop of the raw values in the top bands on all DR
  files (2440 reaches 1 stop below saturation). The probe's +0.25 came from comparing luma
  with LibRaw, whose colour matrix and highlight clipping differ. No DR correction.
- Gate (`FilmPathProbeTests.testDecodeLinearMatchesRawValues`, raw values read with LibRaw's
  unpack via `RawTiles`): luminance within 0.2 stop of the raw values in every band from 32
  levels up. Measured: within 0.05 on eight samples; DSCF3377 0.16 at 128–255 levels, where
  Apple's colour rendering shifts one dark, strongly coloured area (channels move in opposite
  directions). The owner set 0.2 (plan said 0.15 against LibRaw, a referee that differs by up
  to 0.6 stop on coloured light). Default `shadowBias` fails it by 0.9 stop to several stops.

### M2. Stock render path and the Standard stock — done Nov 30

- `FilmStock.render(_:amount:standard:)`: log encode (`CIColorCurves`, sampled over
  sRGB-encoded light so it's dense near black), then the table, then Intensity, all on the
  values as extended-sRGB numbers. **Core Image keeps a `CIColorCube` table at 8 bits per
  channel, clamped to 0…1** (any working format; M0's Core Image figure already had it), so each
  stock is two cubes, coarse + fine / 255, exact to ~1/65000, with the file's range mapped into
  0…1 when it goes outside (Standard's does). Through the editor's path Portra 400 matches the
  simulation to ΔE2000 0.10 mean / 0.45 max (as on the CPU). The classic looks' `ColorTable`
  has the same 8-bit loss; imported LUTs as custom stocks (M5) should use the two-cube split.
- `StockLibrary` (bundled stocks, Standard first, loaded once; each stock holds two 1.8 MB
  tables, so with M7's 16 stocks load them on demand). `EditSettings.stock` (id; nil = the
  classic pipeline) and `stockAmount` (Intensity); an unknown id renders as Standard.
  `cleared` keeps a film edit on Standard. Film edits are saved as version 9 (in memory they're
  the current version, 8), so builds before the film engine report them as "made in a newer
  Keepers" instead of opening them as classic and dropping the stock; M6 keeps them as film
  edits. Classic edits still save as 8.
- One `decode`: film edits get `decodeLinear`, and `sameDecode` compares the pipeline, so
  the preview's decode, `EditAnalysis` and the save all use the render's decode. `EditMasks`
  stays on its fixed Apple decode (only the masks' geometry is used).
- `EditRenderer.filmFinish`: dehaze (before the stock) → stock with Intensity → masks' colour
  and Face Enhance (guided by the stock's picture, as Show Mask is: `finishWithGuide`) → Vibrance, Saturation, halation, grain,
  geometry, vignette (shared with the classic path). Highlights, Shadows, Whites, Blacks and
  the masks' exposure and contrast don't apply yet (M4); Smart Contrast and looks don't apply.
- **Standard** (`tools/film-stocks/filmstocks/standard.py`, measured by `python -m filmstocks
  standard-curve` from `standard/decode_pairs.swift`): on these RAFs local tone mapping is off
  by default, and Apple's default render is `boost(x − k · 2^exposure)` of the linear decode x:
  - `boost` is one curve per channel in BT.2020 primaries, which reproduces Core Image to ΔE2000 0.23
    (per channel in sRGB 0.31; on luminance 1.25). It lifts mid-grey 1.06 stops, meets
    white about 2.4 stops over and continues into the headroom.
  - `k` = 0.00183 is `shadowBias`, neutral in linear light and the same on every sample. It
    scales with the decode's exposure, which the table can't see: the table holds `boost` alone
    and `k` goes in the header (`blackOffset`); the app subtracts `k · 2^(base + Exposure)`
    before that stock's log encode (a stock mixed by Intensity with a different offset gets its
    own codes), so Standard matches the old render at any exposure.
  Baked analytically over the whole cube (colours the samples lack extrapolate sensibly),
  keeping headroom and colours outside sRGB. Because Standard lifts mid-grey and the film stocks
  don't, Portra renders about a stop darker at the same exposure until M3's constants.
- Gate met (`FilmPathProbeTests.testStandardStockMatchesClassicRender`): a new edit on Standard
  against the classic render, per pixel at ~1000 px, at the base exposure the editor opens
  each sample with (matched to the camera's JPEG: +0.6 to +3.75 EV): ΔE2000 mean 0.23–0.80 (95th
  percentile ≤ 3.0), and 0.32–1.50 opened a stop brighter (the DR400 frame at +4.75 EV is the
  worst, 95th percentile 5, in clipped highlights), against the 3 allowed. (Measured again in
  M3: until then the test's "camera JPEG" was ImageIO's RAW render, so every base was ~0 EV.) `FilmRenderTests` (CI, synthetic DNG): the preview's
  decode-and-finish, a detail render at another scale and the saved HEIC (compared as a display
  shows it) agree within 2 %; Intensity 0 is Standard.
- Settings › Developer › **Film engine**: new edits start on Standard; the Film tab shows
  Classic, Standard and the films, with Intensity.

### M3. Starting exposure from metadata — done Nov 30

Deterministic, no image matching: **`baseExposure` = the exposure constant + the frame's DR
stops** (`Source.filmBaseExposure`). A new film edit opens there; the classic path keeps
matching the camera's JPEG. Every stock is made as bright as Standard at the same exposure, so
there is one constant and the stock never moves the exposure.

- DR stops from the RAF's MakerNote (`FujiMakerNote(raf:)`, reading only the embedded JPEG;
  `Source.dynamicRangeStops`): DR100/200/400 → 0/1/2. Our DNGs (merges) get 0. Exposure
  compensation is already in the RAW.
- The constant: the median over the samples of (exposure that makes the render as bright as
  the camera's JPEG − DR stops), Standard's `exposureConstant` in its header. Each film's own
  median minus Standard's is its `exposureOffset` (`tools/film-stocks/stocks.json`), baked into
  its header's input mid-grey (0.18 / 2^offset), so its codes see the light that much brighter. Brightness is the **log average of the brighter half of the frame**
  (`Brightness.brightHalfLogAverage`): the whole-frame log average moved with how deep each
  curve puts the shadows (Standard: 6 of 9 within 0.2 EV, worst 0.71 on the DR400 frame;
  medians 5 of 9, worst 2.1). Standard **+1.13** (over Core Image's linear decode); Portra 400
  needs **0.88** more (2.01; the prototype's 1.55 was over LibRaw's, through the 0.28-stop-dark
  table).
- `ImageLoading.embeddedJPEG(inRAF:)`: `ImageLoading.thumbnail(at:)` on a RAF renders the RAW
  (`CreateThumbnailFromImageAlways`), not the camera's JPEG. The editor's matching was never
  affected (it reads the cached camera preview); the M2 gate was, and was re-run.
- So switching stock is just setting it: brightness holds, Reset and Before (Standard at the
  edit's exposure) keep it, Intensity mixes two equally bright pictures, and masks (measured on
  Apple's render at the base exposure, about as bright as Standard's) aren't measured again.
  The DR stops are read from the MakerNote only when a new film edit needs them (first 128 KB
  of the embedded JPEG).
- Gate met (`FilmPathProbeTests.testStartingExposureMatchesCameraJPEG`): start against the
  JPEG-matching exposure through each stock. Standard: all within 0.29 EV, 7 of 9 within 0.2
  (DSCF2120 −0.29, DSCF2977 −0.22). Portra 400: all within 0.38, 8 of 9 within 0.2 (DSCF1700,
  the bright-sky frame, +0.38). The test also fails when a stock's median is more than 0.1 EV
  from the start, and prints what to change in `stocks.json`.
- Not done (optional, later): a **Match Camera** button running the same match on demand.

### M4. Light controls — done Nov 30

Done as planned, in `FilmLight` (Core Image kernels compiled at runtime from Metal source)
and `FilmTuning` (every constant), wired in `EditRenderer.filmFinish`:

- **Highlights / Shadows**: one gain in stops on the light before the stock (kernel
  `filmShadowsHighlights`). Global part: the "B" lift on each pixel's luminance. Local part:
  the analysis base layer, which for film edits is the prototype's (self-guided filter on log2
  luminance, radius 2 %, ε 0.25 stop²). Both strengths from `blend.py`'s calibration, mixed
  by **Shadows · Local** / **Highlights · Local** (`shadowsLocal` 0.2, `highlightsLocal` 0.4).
  The knees and black are in stops from the stock's own input mid-grey, so a slider sits at
  the same place on every stock's curve. The base layer is shifted by the exposure change
  since it was measured, so dragging Exposure keeps it in step.
- **Black protection**: `EditAnalysis.blackStops` (the base layer's 1st percentile, stops from
  0.18), capped at −6 stops from the stock's mid-grey, over 2.5 stops.
- **Contrast** (`EditSettings.contrast`): an affine step on the log codes about mid-grey's code
  (`FilmStock.render(contrast:)`, and in the CPU reference); Standard's codes get the same
  step when Intensity mixes.
- **Whites / Blacks**: paper levels on the stock's picture (display sRGB), the classic curve's
  geometry (Whites puts white at 1 − 0.15·w; Blacks lifts the floor to 0.10·b or crushes the
  darkest 0.12·|b|).
- **Masks' Exposure and Contrast** (sky, greenery, water, people) on the light before the stock
  (kernel `filmRegionTone`, on luminance): contrast is stops × (1 + 0.6·c) about the region's
  mid-tone, measured on Apple's render and taken back to film light through Standard's curve
  (`EditRenderer.filmMidtone`). The masks' colour and Face Enhance stay after the stock.
- **The guide for the maps** (local tone, masks, faces, Show Mask) is the light sRGB-encoded
  (`CILinearToSRGBToneCurve`), no longer the stock's picture.
- Smart Contrast stays off; Dehaze is before the stock, unchanged. Light tab for film edits:
  Exposure, Contrast, Highlights + Highlights · Local, Shadows + Shadows · Local, Whites,
  Blacks, Dehaze.
- Gate (`FilmLightProbeTests`, through Portra 400, the same frames as the prototype):

  | Mix (global / local) | Shadows: detail, mid-tones (prototype) | Highlights: detail, mid-tones (prototype) |
  | --- | --- | --- |
  | 100 / 0 | 1.06, +5.5 (1.05, +6.3) | 0.93, −10.5 (0.93, −9.7) |
  | 66 / 34 | 1.11, +3.6 (0.99, +4.2) | 0.94, −7.4 (0.88, −6.6) |
  | 0 / 100 | 1.21, +0.1 (0.87, 0.0) | 0.94, −0.9 (0.79, −0.3) |

  The target moves need 0.89–1.11 of the calibrated strength (the calibration holds). After
  the owner's first phone review a full slider is **1.25×** that strength (`FilmTuning.toneReach`). Mid-tone spill
  within 10 % or 1.5 L*. The local mixes keep **more** detail than the prototype: the app's
  base layer is smoother (512 px, laid over along edges), so the gain doesn't follow texture.
  Watch for halos in the review. Black protection, shadow-band lift (L*) none / own black /
  capped: DSCF1700 (own −3.4) +8.0 / +3.2 / **+7.9**; DSCF2440 (−3.2) +8.1 / +2.9 / **+8.1**;
  DSCF2120 (−8.2) +5.6 in all three (prototype: +7.4 / +2.5 / +7.4, +7.6 / +1.8 / +7.6, +4.9).
- Still to do: on-phone review of the samples at ±100 with the owner (with M5's editor).

### M5. Editor — done Nov 30 (owner review pending)

- Tools with the film engine (or on a film edit): **Stock**, Light, Color, Masks, Noise, Crop
  (`EditorModel.tools`). Stock is first and selected when an edit opens. Classic edits with
  the engine off keep Light, Color, Film, …
- Stock tool (`StockControls`): cards with a small picture of this photo through each stock
  (`EditorModel.stockThumbnails`: one 200 px linear decode finished per stock, remade 0.3 s
  after the sliders stop, only while the tool is open). Standard, then the films, then
  imported `.cube` tables as **custom stocks** (`StockChoice.custom`: Standard, then the
  table in `EditSettings.look`, its shoulder meeting white at Standard's brightest; press
  and hold to remove), Import LUT, then **Classic** (developer, for comparing; picking it
  shows the looks). Then the stock's one line, **Intensity** (`StockChoice.intensity`: the
  stock's mix with Standard, or the table's amount; hidden on Standard), and the effects:
  Halation, Vignette, Grain (amount, size).
- **Before** on a film edit: Standard with no edits, keeping the crop and straighten
  (`EditSettings.before`). Classic edits' Before is unchanged.
- Light tab for film edits as listed (done with M4).
- **Not done, on purpose:** removing the hand-tuned looks (`FilmLook`). Until M6 the rule
  above holds (edits made without the film engine render exactly as now), and classic edits
  use the looks; film edits never get one (`StockChoice.applied` clears it). They go with the
  classic pipeline in M6.
- **Not yet:** per-stock grain and halation defaults (no stock header has them until M7).
- Gate: owner review on the phone.

### M6. Saving, versions, migration — done Nov 30 (owner review pending)

- **One pipeline.** `EditSettings` version 9 for every edit: `stock` (no longer optional,
  Standard by default), `stockAmount`, `shadowsLocal`, `highlightsLocal`, `contrast`; `look`
  holds only an imported table (a custom stock). Version 8 and older decode into it
  (`EditSettings.decode`): crop, straighten, white balance, noise, colour, effects, dehaze,
  masks, Exposure and an imported table kept; Highlights, Shadows, Whites, Blacks, Smart
  Contrast and built-in looks dropped; on Standard; `needsBaseExposure`, so the editor sets
  the base exposure from the RAW (`Source.filmBaseExposure`) and says so in a note. Their
  renders in Photos are untouched until re-saved. Version-9 film edits from the developer
  days open as they are (`classicVersion` ignored).
- **Deleted:** the classic finish (`ToneCurve` tone bending and its exposure shoulder, local
  tone after the curve, Smart Contrast, the classic mask tone and People contrast curve),
  `FilmLook` and its tests, `EditAnalysis`' histogram and peak, `RegionTones`' histogram,
  JPEG matching in the editor (`EditRenderer.baseExposure(matching:)`). `ToneCurve` keeps
  only the encoded range and the extended-Reinhard shoulder an imported table eases through.
- An edit whose stock this app doesn't have opens as "made in a newer Keepers" (`decode`
  returns nil).
- The `filmEngine` developer setting and the Classic card are gone; new edits start on
  Standard (`EditSettings.unedited(source)`: start exposure, tuned noise). The editor always
  opens on the Stock tool; Before is Standard with no edits in the current crop.
- **Unedited saves** (`SaveQueue` → `RAWRenderer.renderImage`) and compare's full-size view
  render `EditSettings.unedited` through the Standard stock (sRGB JPEG), so they match the
  editor; JPEG matching (`RAWRenderer.matchExposure`) stays only for merged DNGs
  (`LinearRenderer`). Library and import thumbnails stay on the embedded previews.
- The M2 gate now compares Standard with Apple's default render directly (what the classic
  pipeline showed with no edits).
- Gate: round-trip and migration tests (`EditSettingsTests.testOlderEditsMigrate`,
  `FilmRenderTests`); owner review on the phone.

### M7. Stock library and lab layer — done Nov 30 (owner review pending)

- **The first set**, baked (`tools/film-stocks/stocks.json`), every table within ΔE2000 1 of
  the full simulation (worst: Superia 400, max 0.84). Negatives: Portra 160/400/800 on Portra
  Endura; Ektar 100 on Endura Premier; Gold 200 and UltraMax 400 on Supra Endura; Pro 400H,
  C200 and Superia 400 (spektrafilm's `fujifilm_xtra_400`) on Crystal Archive Type II;
  Vision3 250D/500T on 2383. Slides: Kodachrome 64, Ektachrome 100, Provia 100F, Velvia 100.
- **Exposure offsets**, measured by `FilmPathProbeTests.testStartingExposureMatchesCameraJPEG`
  and re-baked: 0.80–0.92 for most, Ektar 0.40, Superia 0.63, C200 0.80. Every stock's median
  is now within 0.02 EV of Standard's start, so switching stock keeps the brightness. The
  per-frame checks (0.5 EV on all, 0.2 on three quarters) stay for Standard and Portra 400;
  the other films get 1.25 EV per frame: a contrasty film puts a near-black DR400 frame's
  bright half far from the camera's JPEG (Ektar on DSCF2120, 1.2 EV), which is its character.
- **Lab layer** (`filmstocks/lab.py`, header `bake.lab`): grey-balance `lean`, `saturation`,
  scan `contrast`, a softer print's `blackLift`, each keeping mid-grey. Baked into the table,
  so the app reads nothing new. Set so far only on the Vision3 stocks: 2383 printed their
  mid-grey blue (B/R 1.3), so they lean to neutral, as a cinema lab times a print. The rest
  start at the simulation, for the owner's review ("Keepers' Portra 400").
- **The slides** needed the lab most: matched to Standard's brightness (about 0.9 EV over
  their own mid-grey) they sat on their highlight shoulder, flatter (Kodachrome 1.03 at the
  mid-tones) and less saturated (C* 13.9) than Standard (1.00, 17.6), though spektrafilm's
  slides are contrasty at their own mid-grey (Kodachrome 1.34, Velvia 1.61). Lab contrast
  turns about Standard's on-screen mid-grey (0.38) and saturation eases off near the gamut's
  edge, both smooth so the tables still match (ΔE2000 < 1). After the owner's review:
  Kodachrome 1.29 / C* 17.9, Velvia 1.53 / 18.8, Ektachrome 1.18 / 17.6, Provia 1.27 / 16.2,
  each re-measured to Standard's brightness. Saturation strengthens each slide's colour of
  light (dusk goes magenta, a warm room orange), as slides do.
- Brightness matching, reconsidered with the owner: right for negatives (a lab's printer
  evened out each frame's density), arguably wrong for slides (no print step; slides were
  exposed for the highlights and look denser than a print). Kept for now: every stock starts
  as bright as Standard. "As metered" slides (their own mid-grey, darker, less lab contrast)
  are the alternative if the slides keep fighting it.
- **Grain and halation defaults** per stock (header `effects`; `StockChoice.applied` sets them
  when a stock is picked, keeps them when it's re-picked; Standard and custom stocks have
  none): finer on 100–160 and slides, more on 800 and 500T; halation 0.3–0.35 on Vision3,
  0.1 on still negatives, 0.05 on slides.
- **Acknowledgements**: spektrafilm credited (Settings › Acknowledgements) with the licence
  shipped beside the stocks (`SPEKTRAFILM_LICENSE.txt`), and `CHANGELOG.txt` lists the set
  and the lab's changes.
- **Contact sheets**: `StockSheetTests` renders every stock on every sample, as a new edit
  opens, into `build/stock-sheets/` (git-ignored; skipped on CI, where the RAFs aren't).
- Gate: owner review (stocks, lab settings, effects defaults).
- **Neutral and Classic** (owner request): Standard is shown as **Neutral** (the id stays
  `standard`, as saved edits and new edits have it). **Classic** is a softer, warmer, more
  colourful take on it, from the same measured curve (`kind: standard`, `stocks.json` →
  `look`): a warm lean on the scene light (R +0.06, B −0.08 stops, grey's luminance kept),
  saturation +0.15, the curve's stops scaled by 0.9 about mid-grey. Applied inside the model,
  before any clip, so it keeps Neutral's headroom and smoothness (table ΔE2000 max 0.15; a lab
  layer after the clip tinted blown white and missed by 2.8). The softer curve reads 0.11 EV
  brighter on the camera-JPEG check, so it carries an exposure offset (−0.11) as a film does.
  No grain or halation; Intensity mixes it with Neutral.

### Follow-ups after M7

- A **chrome** stock (the look the old Chrome look aimed at).
- **Black-and-white** stocks: spektrafilm has no B&W profiles; needs its own design
  (spectral sensitivity → silver density, paper grade, toning).

### M8. Physical effects

- Halation on the light before the stock (driven by real scene brightness).
- Grain from the stock's density: two-table bake (film → density, density → print/scan) with
  grain between them; per-stock grain size.
- Noise-aware black protection: protect near-black a little more where the sensor level is
  near its noise floor (high ISO, DR400), from a noise estimate per ISO and DR mode.

### M9. Settle

- Masks and faces: tone parts as gain before the stock (done in M4); try colour parts before
  vs after the stock, keep the better.
- Performance on the phone (48³ table + log curve per frame; expected a few ms).

## Impact on the rest of the editor

Everything in `EditRenderer.finish` was written for Apple's finished picture. In the film path:

**Unchanged:** crop and straighten; white balance and lens correction (in the decode); noise
reduction itself (in the decode); mask *finding* (people, sky, greenery, water, faces: measured
on a fixed Apple decode, which suits the models; only their geometry is used); Show Mask;
scopes (they read the output); saving to Photos; vignette (after the crop, as now).

**Works, needs moving or retuning:**

| Feature | Change |
| --- | --- |
| Exposure | Leaves `CIRAWFilter.exposure`: a multiplier before the stock. `ToneCurve`'s exposure shoulder retires (the stock's shoulder replaces it). `approximate` during drags still holds (a multiplier). |
| Base exposure | Stock constant + DR stops from the MakerNote (M3). No JPEG matching, no reference image needed (`RAWRenderer.matchExposure` stays for Library/SaveQueue). |
| White-balance dropper | Measure on the linear decode (boost 0): more accurate, same code. |
| `EditAnalysis` | Recomputed on the linear decode. `base` (local tone), `airlight` and `darkChannel` (dehaze) keep their meaning; `peak` is no longer needed; gains `blackStops`. |
| Edge-following upsampling | `CIEdgePreserveUpsampleFilter`'s luma sigma (0.12) assumes display-like values. A linear guide has almost no contrast in the shadows, so maps would bleed across dark edges. **Use a log- or sRGB-encoded copy of the linear decode as the guide.** |
| Dehaze | Already works on the decode before tone: stays before the stock, unchanged maths. |
| Mask tone (Exposure on sky, greenery, water, people) | Becomes a gain before the stock: dodging and burning the film. Better than now: pulling a sky down −1 EV meets the stock's shoulder. |
| Mask colour (warmth, saturation, hue; skin) | Start after the stock (same feel as now); try before in M9. |
| Face Enhance | Stays after the stock (it works on what you see). Skin smoothing's thresholds are in stops of the displayed image, tuned on Apple's contrast; check them on Portra's print contrast. Eye and teeth whitening unchanged. |
| Vibrance, Saturation | After the stock, unchanged. |
| Looks | Removed (decision above); wanted looks come back as stocks. Imported LUTs become custom stocks: Standard, then the imported table. |
| Grain | Stays after the stock; per-stock defaults (M7); density-driven in M8. |
| Halation | Its threshold (72 % sRGB) means "near paper white" after a stock: works, moves before the stock in M8. |
| Noise reduction tuning | Same filter, but more shadow noise shows: the film path brightens DR200/DR400 RAFs by their DR stops plus the stock constant, Shadows lifts further, and DR200/DR400 frames are 1–2 stops underexposed in the RAW. `NoiseTuning`'s per-ISO table should use the **effective** ISO (ISO × 2^(DR push + base exposure)). |
| Before (press and hold) | Standard stock, no edits, current crop and straighten kept. |

**Must be reworked:**

| Feature | Why | Plan |
| --- | --- | --- |
| Highlights, Shadows, Whites, Blacks | Bent `ToneCurve` and the local gain after Apple's curve | M4 |
| Smart Contrast | A histogram curve on the displayed tones | Off in the film path; Contrast + the stock cover it. Revisit as a log-domain version if missed. |
| Mask Contrast (and people Contrast) | Uses each region's tones from the fixed decode, mapped through `ToneCurve` and `s.exposure` (`EditRenderer.tone`) | Region tones in stops of the linear decode; contrast = stops × (1 + c) around the region's mid-tone, before the stock |
| Merged DNGs (Merge: HDR, bursts) | Linear DNGs from our own writer, wider range | Same path (`decodeLinear`: boost, local tone mapping and `shadowBias` all 0; our DNGs are already black-subtracted, so the default `shadowBias` would take black off twice); the 14-stop log range fits merged HDR well. Needs its own test. |

**Outside the editor (decided, M6):** unedited-save JPEGs move to the Standard stock and the
deterministic starting exposure; Library and import thumbnails stay on the camera's embedded
previews (no RAW decode per photo).

## Tunable constants (one place, `FilmTuning`)

| Constant | Value | From |
| --- | --- | --- |
| Log range | −8 … +6 stops around 0.18 | bake format |
| Table size | 48³ | precision test |
| Shadows · Local / Highlights · Local defaults | 0.20 / 0.40 | owner review |
| Black cap | −6 stops | stage vs climbing frame test |
| Black protection width | 2.5 stops | same |
| Highlights / Shadows reach | 1.25 × the calibrated strength at ±100 | owner review (M4) |
| Local radius | 2 % of the long edge (guided filter, ε 0.25 stop²; measured at 512 px) | prototype |
| Starting exposure | +1.13 over Core Image's linear decode (Standard's header) + DR stops (0 / 1 / 2); films carry their offset in their input mid-grey (Portra 400 +0.88) | nine sample RAFs, bright-half brightness (M3) |

## Risks

- **Standard reproducing today's look** (M2): resolved on the X-T1 samples (global per pixel,
  ΔE2000 ≤ 0.45 mean). Another camera whose RAFs get Core Image's local tone mapping by default
  would not be a pure table; check when a new body appears.
- **Noise in lifted shadows** of high-ISO and DR400 frames: Apple's noise reduction applies;
  watch it in M4 review.
- **Taste**: lab-layer defaults and slider calibration need the owner's eye on real photos; the
  numbers here are starting points.
