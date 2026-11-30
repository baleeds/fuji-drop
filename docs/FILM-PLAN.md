# Film-first editor

Written Nov 30, 2026. Every photo is rendered through a **film stock**: a physically based film
model (negative or slide, print, scan) that does all the tone mapping. The Light sliders adjust
the light reaching that stock, so they change the stock's own tone curve rather than bending a
finished picture. Read `docs/HANDOFF.md` and `docs/NOISE-PLAN.md` first.

## Status: feasibility mostly proven, nothing built in the app

Proven in Python on the owner's three X-T1 RAFs (`samples/`) and on CI with Core Image. Scripts
are in the session scratchpad for now; step 0 moves them to `tools/film-stocks/`.

| Question | Result |
| --- | --- |
| Can a stock be a LUT the phone runs per pixel? | Yes. A log-input 3D LUT, 48³, matches the full spektrafilm simulation to ΔE2000 mean 0.14, max 0.57 (33³: 0.26 / 1.09; 64³: 0.08 / 0.49). Invisible. |
| Can Light sliders adjust the stock's tone curve? | Yes, by changing the light before the stock (log domain). Exposure walks the stock's curve, Highlights recover sky with the stock's shoulder, Shadows open up with its toe. Colour follows tone as on film. |
| Global or local Highlights/Shadows? | **Local** (see below). Global curves either crush the band they move or drag the mid-tones. |
| Is Core Image's RAF decode linear with Apple's curve off (`boostAmount = 0`)? | Yes: within ±0.1 stop of LibRaw from ~1/64 of saturation up; exposure is an exact ×2 per stop (2.004, ≤0.01 stop at every level). The deep shadows carry a black offset of 34–44 levels that Core Image keeps below zero, so it can be added back. Caveats below. |
| Brightness on DR200/DR400 and underexposed RAFs? | Solved by matching the **film's output** to the camera JPEG embedded in every RAF (it already carries DR compensation and exposure comp). Through the film this needed +1.1 to +1.6 EV over a linear match. |
| Are the stocks distinct? | Printed neutrally on the same paper, Portra and Gold differ only ~2 %. With their own papers, log input and real photos they are clearly distinct; the recognisable character still needs a per-stock **lab layer** (below). |

### Decode caveats (probe: `FilmPathProbeTests`)

1. **Deep-shadow black offset: correctable.** Below ~1/100 of saturation Apple's linear decode
   falls below LibRaw's. It is a black offset: fitting apple = k·(libraw − c) gives c = 34, 44
   and 36 levels (of 16383) on the three dusk RAFs (ISO 400, 800, 200), and after removing it
   the two agree to within ~0.1 stop down to ~64 levels (0.2–0.5 stop at 32). **Core Image
   keeps the values below zero** (1–4 % of channel values negative, minimum −0.005), so nothing
   is clipped: adding the offset back (≈ k·c/16383 ≈ 0.0013 in Apple's linear units) restores
   the deep shadows before the log encode, which would otherwise clamp them. The offset differs
   per file, so measure it per photo: fit it once when the edit opens, from a small LibRaw
   decode (`XTransDecoder`, as the probe does) or from the RAF's black-level tags if they
   explain it. Without the correction the film path would crush the bottom ~3 stops.
2. **DR200/DR400 files show a slight extra slope** at the bright end (+0.1 to +0.25 stop over
   the top 3 stops) that DR100 files don't: probably Apple's own DR-mode handling. Small; either
   measured and undone per DR mode (the kit reads DR from the MakerNote) or avoided by decoding
   those files with LibRaw.

**Fallback (no longer expected to be needed):** the kit's LibRaw decoder (`XTransDecoder`) is linear by construction and already
ships (merges, DNG saves): 2.35 s for a full frame on the CI Mac, so a few seconds on the phone,
once per editing session. It has no noise reduction, which Apple's decode provides for RAFs
(`NOISE-PLAN.md`); a LibRaw film path would need its own. Plan: Apple's decode with the offset
corrected per photo; LibRaw stays plan B.

### Local versus global Highlights and Shadows

Compared on the three RAFs, each method set to the **same visible change** in its target band
(+8 L* in the shadows, −12 L* in the highlights), measured in L*:

| Method | Shadows: detail kept / mid-tone spill | Highlights: detail kept / spill |
| --- | --- | --- |
| A. Global curve (first prototype) | 0.71 / 0.0 L* | 0.70 / 0.2 L* |
| B. Global, well designed (smooth lift) | 1.05 / **6.3 L*** | 0.93 / **9.7 L*** |
| C. Local, single scale (edge-aware base, as the app does now) | **0.87 / 0.0 L*** | **0.79 / 0.3 L*** |
| D. Local, multi-scale | 0.85 / 0.0 L* | 0.78 / 0.3 L* |

- A global curve must either compress the tones it moves (A: the crushed grass) or move the
  mid-tones with them (B: faces brighten, the photo goes flat). Local does neither.
- Halos: the local gain spreads across strong edges no more than a global curve's does (0.35
  vs 0.33 stop for Shadows). Multi-scale bought nothing on these photos: keep single scale.
- Preview vs full size: gain maps agree to 0.03 stop on average; up to 0.38 at edges with plain
  bilinear upsampling, which `CIEdgePreserveUpsampleFilter` (already used) addresses.
- **Not yet tested on high-contrast scenes** (backlit people, windows, sunsets), where local
  tone matters most and halos are likeliest. Needed before tuning.
- Local still loses 13–21 % of fine detail in the band it moves; a more edge-aware base should
  win some back. Local needs ~1.3× the slider to match a global curve's visible change.

## The pipeline

```
RAF ── CIRAWFilter: boostAmount 0, no local tone map, white balance, NR, exposure, headroom kept
    ── black-offset correction (per photo), DR correction if needed                    scene-linear light
    ── Exposure (film exposure: a multiplier)
    ── Local Highlights / Shadows, masks, people, faces: gain maps on the light
    ── Halation (on the light hitting the film)
    ── Contrast: a curve in stops around mid-grey
    ── log encode: c = (log2(x / 0.18) + 8) / 14   (−8…+6 stops)
    ── STOCK LUT 48³ (film → print or scan → display sRGB/P3), exposure-matched, scanner levels
    ── Whites / Blacks: paper levels
    ── Grain, then looks/imported LUTs (display grades), Vibrance/Saturation
    ── straighten, crop, vignette
```

- Every photo has a stock. The default **Standard** stock reproduces today's render: Apple's
  default curve measured against linear (probe tables "Apple boost 1 vs LibRaw") baked as a
  log-input LUT, so edits look as they do now until a film stock is picked.
- **Intensity** (per stock) mixes the stock's table with Standard's. Both take the same log
  input, so the mix is per-table (cheap; `ColorTable` already mixes pictures for looks).
- Decode stays as now (preview at ~1500 px, detail renders, full size): the stock LUT and curves
  are per pixel; local maps are sized as fractions of the frame, as grain and halation are.

### What the controls do

| Control | Film-first meaning |
| --- | --- |
| Stock | The film + print/scan, with Intensity. Always set (Standard by default). |
| Exposure | Film exposure: over/under-exposing the stock. Highlights roll off on its shoulder. |
| Highlights / Shadows | Local: brighten/darken bright and dark **regions** of the light before the stock. |
| Contrast (new, replaces Smart Contrast for stocks?) | Steeper/flatter light around mid-grey: the stock's curve gets steeper or flatter. |
| Whites / Blacks | Paper levels after the stock: how white the paper, how deep the black. |
| White balance, noise | Unchanged, in the decode. |
| Masks, people, faces | Unchanged as gain maps; tone parts move to before the stock. Colour parts: before (like changing the light) or after (like a print correction), to try both. |
| Looks, imported LUTs | Display grades after the stock, as now. |
| Halation, grain, vignette | As now; halation moves before the stock, grain later onto the stock's density. |

## The stock library and the lab layer

- Baked offline from **spektrafilm** (Andrea Volpato, github.com/andreavolpato/spektrafilm):
  28 profiles from manufacturer datasheets. Code GPLv3 (used only as an offline tool, never
  shipped or ported); profiles and LUTs CC BY-SA 4.0: ship the LUTs with attribution (About
  screen + licence file next to them), keep them CC BY-SA, don't sell them as a pack, don't use
  the spektrafilm name in branding.
- Bake script (`tools/film-stocks/bake.py`): log input, mid-grey matched, slides scanned
  directly (`scan_film`), scanner black/white levels per channel. 48³ ≈ 1.8 MB as float32 per
  stock; store as 16-bit (~0.9 MB) or compressed.
- **Lab layer**, per stock, stored with its table: print paper, exposure offset, grey-balance
  lean (Gold warm, 400H cool-green), scan contrast/saturation, softer print option (the print
  paper's toe crushes shadows). This is where each stock's recognisable character lives, and it
  is taste: label it "Keepers' rendering of Portra 400", not "accurate Portra".
- First set: Standard, Portra 160/400/800, Ektar 100, Gold 200, UltraMax 400, Pro 400H, C200,
  Superia 400, Vision3 250D/500T on 2383, Kodachrome 64, Ektachrome 100, Provia 100F,
  Velvia 100. Hand-tuned looks (Chrome, Cine, Bleach, mono) stay as display looks.

## Steps

Each step has a gate; don't start the next until it passes.

0. **Close feasibility.** ~~Offset/negative-value probe~~ (done: correctable). High-contrast test set: 5–10
   owner RAFs (backlit, windows, sunsets, interiors) in `samples/` or a shared folder; rerun the
   local/global comparison and halo check on them. Move the scratchpad scripts to
   `tools/film-stocks/` (bake, compare, local-tone metrics). *Gate: decode usable (offset
   correctable or LibRaw plan chosen); local tone holds up on high-contrast scenes.*
1. **Engine, behind a flag.** `EditRenderer.filmFinish`: linear decode → exposure → local gain
   → contrast → log → stock → paper levels, used when `settings.stock` is set; old edits keep
   the current pipeline. Standard stock baked from the probe's Apple-curve table. Exposure match
   through the stock (extend `baseExposure`). *Gate: preview, detail render and saved HEIC
   match (tests like `testDehazeDeepensContrastAndPreviewMatchesFull`); Standard within a few
   L* of today's render on the sample RAFs.*
2. **Controls.** Highlights/Shadows local before the stock (port `localTone` to linear light),
   Contrast, Whites/Blacks as paper levels, Intensity. Slider calibration against the Python
   prototype. *Gate: on-phone review of the samples; no crushed textures at ±100.*
3. **Stocks.** Bake the first set with the lab layer, bundle, attribution screen, Film tab
   becomes the stock picker. *Gate: owner review on the high-contrast set.*
4. **Physical effects.** Halation on the light before the stock; grain driven by the stock's
   density (2-LUT bake: film → density, density → print); per-stock grain size.
5. **Settle.** `EditSettings` version bump (stock, lab parameters); decide whether Standard
   becomes the default for new edits; QA renders of every stock on the test set in CI.

## Open questions

- Masks' colour adjustments before or after the stock.
- Whether Smart Contrast and Dehaze survive (Dehaze is scene-referred and fits before the
  stock; Smart Contrast overlaps Contrast + the stock's curve).
- Phone performance of a 48³ cube + log curve: expected trivial (spike check 5 measured 2–4 ms
  for the whole finish stage), to measure.
- Lab-layer defaults per stock: taste, to tune with the owner on real photos.
