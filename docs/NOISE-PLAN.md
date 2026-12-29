# Noise reduction in the editor

Written Nov 29, 2026. Two tools under **Noise** in the editor: Apple's noise reduction tuned
per ISO for RAFs, and stacking a burst. Read `docs/HANDOFF.md` and `docs/HDR-PLAN.md` first.

## Status: built, CI-tested on synthetic data only

Nothing has been run on the phone or on real bursts yet. The ISO table is a first guess.

## 1. Detail: noise reduction, sharpening and texture

### What's built: RAF noise reduction tuned per ISO

Apple's RAW engine uses the same settings for X-T1 RAFs at every ISO (spike check 5: luminance
NR 0, colour NR 0.5, sharpening 0.9), so luminance noise at ISO 3200 is left alone and then
sharpened.

- `NoiseTuning.start(iso:)` gives the starting values for each ISO. It uses Apple's values up to
  ISO 400, then more luminance and colour NR and less sharpening up to ISO 6400, interpolated
  in stops. **The rows are guesses.** Calibrate them with the rawprobe **Noise** step:
  `swift run -c release --package-path tools/rawprobe rawprobe <out> <RAF>...`. On the flattest
  mid-tone area and the busiest area, it compares Apple's default, the tuned values and a
  stronger setting at 100 %, and it prints a high-pass noise figure for each. Spike check 5
  in the Spike app runs it too. Change the rows in `NoiseTuning.rows` and bump
  `NoiseTuning.version`.
- In the editor: **Noise Reduction**, **Color Noise** and **Sharpening** sliders. A new edit
  starts from the tuned values, and double-tapping a slider's name resets it to the tuned
  value. Reset Sliders does the same.
- Stored as `EditSettings.noise`. `nil` means Apple's defaults, which covers version 1 edits.
- Noise only shows at 100 %. The 1500 px preview hardly changes, but the full-resolution
  render of the zoomed area does. The panel says to zoom in.
- DNG sources get no sliders: Core Image offers no NR for linear DNGs (`HDR-PLAN.md`).
- Not applied to the JPEG that `SaveQueue` saves for unedited RAFs. Do that once the table
  is calibrated, if wanted.

### Revised plan: detail by region (Dec 2, 2026)

Sharpening, texture, clarity and local tone mapping are one operation at different sizes:
blur the picture, subtract the blur to get the detail, add some of it back. The blur's width
decides what's brought out, and whether the blur stops at edges decides whether it halos.

| Band | Blur width | Brings out | Today |
| --- | --- | --- | --- |
| Sharpening | ~0.5–2 px | Edges, eyelashes, hair strands | Whole frame only: Apple's `CIRAWFilter` sharpness, start from `NoiseTuning` |
| Texture | a few px to ~0.3 % of the long edge | Leaves, fabric, bark, pores | **None** |
| Clarity | ~1 % of the long edge | Structure: ridges, folds, solidity | Inside masks only: `EditRenderer.clarity`, a plain `CIUnsharpMask` |
| Local tone | ~2 % and up, edge-stopping | Light and shadow by region | The local share of Highlights and Shadows (`FilmLight`'s guided-filter base layer) |

Face Enhance's Eyes already adds a small-radius unsharp mask to the irises: per-region detail,
but a one-off.

**What the iPhone appears to do** (Apple doesn't publish the recipe; this is what its photos
show plus what it has said about semantic rendering):

1. Fuses several frames before enhancing (Deep Fusion), so real fine detail goes up and noise
   goes down before any boost. One RAF can't do this; Merge can for bursts and brackets.
2. Sets detail per region from segmentation: hair, lashes, fabric and foliage get strong
   sharpening and texture; skin gets little or negative texture; the sky gets heavy noise
   reduction and no boost. Most of the "iPhone look" is this.
3. Sets detail and noise reduction together per region: texture boosted where there's noise
   only enlarges the noise.

**The plan**

1. **Texture per mask** (new): the fine band, −1…1 like the other mask sliders. Positive
   crisps (greenery, ground, subject, hair, clothing); negative softens (sky, walls, skin
   outside Face Enhance). The band missing between Apple's sharpening and Clarity, and the
   one that makes the iPhone's foliage and fabric look crisp.
2. **Clarity made edge-aware**: take the detail as *picture minus guided-filter base* (the
   self-guided filter `FilmLight` already builds) instead of *picture minus Gaussian blur*.
   The plain unsharp mask halos at strong edges, and the worst case is exactly where Auto adds
   Clarity: a bright sky against a dark ridge, along the mountain mask's edge. Existing edits'
   Clarity would render slightly differently: decide whether that needs a version bump or the
   old path kept for older edits.
3. **Sharpening per mask**: Apple's global sharpening stays as the base; a per-mask adjustment
   on top (more on subject, hair, foliage; less on skin and sky), done as a small-radius
   unsharp mask on the encoded picture, as Eyes does.
4. **Noise limits detail**: every positive Texture and Sharpening amount is scaled down by
   `NoiseTuning`'s effective ISO, as Auto does for Shadows, so a high-ISO frame doesn't get its
   grain sharpened. Per-region noise reduction (heavy on sky, light on foliage) is the other
   half; Apple's NR is whole-frame, so it needs our own, see below.
5. **Merged DNGs**: Apple applies no NR or sharpening to linear DNGs at all (`HDR-PLAN.md`).
   Our own detail bands work on any source, so they are also the DNG path's only sharpening.
   Merged frames have less noise, so they can take more detail.
6. **Auto** (`AUTO-PLAN.md`, A5): a recipe per region, like the other mask recipes: subject,
   greenery and ground up; skin and sky down; everything held back by ISO. Starting amounts
   from the owner's edits once the sliders exist.

**Built (Dec 2, 2026; steps 1–4, edit version 13; `EditDetail.swift`, `DetailTests`)**

- **Texture and Sharpening** on every scene mask and the subject and background (not
  People or Skin; Windows has no detail sliders), under a new **Detail** heading with Clarity
  in the Masks tool.
- **One mechanism for all three**: a mask's detail is the sRGB-encoded luminance minus a smoothed
  copy, added back (positive) or taken away (negative, up to 70 % of the way to the smoothed
  copy), on luminance only. Texture (window ~0.25 % of the long edge, ε 0.01) and Clarity
  (~1 %, ε 0.015) smooth with a self-guided filter in Core Image (box means, He et al.);
  Sharpening is an unsharp mask (Gaussian ~0.025 % of the long edge, at least 0.5 px). The bands
  are built once per render and shared by every region; only the guided coefficients are
  cached.
- **Haloes**: beside a strong edge, the edge-aware Clarity moves the bright side by 0.06
  (encoded) against the unsharp mask's 0.23 (`testClarityNoLongerHalosAStrongEdge`). On
  DSCF0176's ridge at 100 % the unsharp Clarity draws a dark band under the snow and darkens
  the forest; the edge-aware one doesn't.
- **Older edits**: decoded with `unsharpClarity` set, so their Clarity renders as it did;
  new edits use the edge-aware one.
- **Noise limit**: positive Texture and Sharpening × `DetailTuning.noiseLimit`: full to
  effective ISO 800 (EXIF ISO × 2^Exposure when brightened), 0.2 at 6400, linear in stops. The
  ISO comes with the masks (`EditMasks.iso`). **First guesses**: check at 100 % on high-ISO
  frames.
- **Cost**: a full 16 MP frame on the Mac, all three in four masks, 0.48 s against 0.16 s with
  none; the edge-aware Clarity costs what the unsharp one did.
- **Look at it**: `tools/auto-tests.sh DetailSheetTests` writes 2× crops of four landscapes
  (none, Texture, Sharpening, both Clarities, sky Texture −60, all three) to
  `build/detail-sheets/`.
- **Gotchas**: Core Image's `CIBoxBlur` radius is the box's *width* (2 or less: no blur);
  `GuidedMask.radius` (8) therefore gives a window about half the size its comment says (left
  as is: the masks were tuned with it). Cached as intermediates, the encoded picture and its
  Sharpening blur came back swapped across renders, so they aren't cached.
- **The Detail tool** (was Noise; Dec 2): Texture, Clarity and Sharpening on the whole frame
  (`EditSettings.texture`, `clarity`, `sharpening`; before the masks' own), then Apple's
  Noise Reduction, Color Noise and **RAW Sharpening** (renamed from Sharpening: the RAW
  converter's, under ours). The ISO for the noise limit is passed to the render
  (`noiseISO`), so whole-frame detail is held back too. In the Masks tool, Detail is each
  region's last section (Light, Color, Detail).
- **Stacking** (Dec 2): a mask's Texture, Clarity and Sharpening are offsets on the whole
  frame's. The renderer adds the two and applies the sum once, every band built from the same
  picture (`addingDetail`): sky −8 under whole-frame +8 is exactly none, with no boost-then-cut
  (which also wouldn't cancel: a positive slider adds at 1.2×, a negative one softens at 0.7×).
  One set of bands serves the whole frame and every mask.
- **Negative Texture evens out colour blotches too** (Dec 2): a sky's mottling (3–25 px) is
  ~3× more colour than brightness (DSCF0176: a*b* ±0.92 against L* ±0.31), and Auto's
  saturation added ~20 %. Each pixel's colour moves toward its window mean (~25 px on a full
  frame) by −Texture × 2.5 (at most all the way), fully where they differ little and not at all
  past ~0.02 encoded (a few ΔE), so real colour detail and edges stay
  (`testNegativeTextureEvensOutColourBlotches`). Positive Texture leaves colour alone. Auto's
  sky Texture −25 (net −17 under a landscape's +8): colour blotches 1.12 → 0.94 on DSCF0176
  (untouched 0.92), 0.64 → 0.47 on DSCF1945 (`SkyMottleProbeTests`).
- **Skin is left out of every mask's detail** (Dec 2): the skin mask is cut from each
  region's before its detail is blended, so the subject's Texture crisps clothes and hair but
  not pores; skin keeps the whole frame's detail and Face Enhance's smoothing.
- **Face Enhance's Hair** (`faceHair`, 0…1): in the face parts' hair mask, Texture 0.6,
  Sharpening 0.1, Clarity 0.15 (scaled back Dec 2 for the subject's detail, which reaches the
  hair too; first 0.8/0.3/0.25) (shine and body) and Saturation +0.15 (richer brown and black;
  grey hair has little colour to lift) at full, held back by ISO like the rest. Done on the
  whole picture, not the faces' surroundings, so long hair has no seam. First amounts: the
  owner judges on the phone.
- **Per-region noise reduction is negative Texture and Sharpening** (Dec 2): no slider of its
  own. `NoiseProbeTests` measured the fine noise left after Apple's tuned NR on all 40 sample
  RAFs (the flattest 32 px blocks, encoded luminance less its 3×3 mean): σ 0.0013–0.0064 at
  every ISO from 200 to 2500 (the ISO 2500 frame, DSCF2440: 0.0019). The tuned NR holds fine
  grain down; what's left at high ISO is coarser mottling, which the edge-aware Texture filter
  smooths. On DSCF2440 at 2×, Texture −60 and Sharpening −60 clear the grain off the wall and
  ceiling and leave the pillar's and the figure's edges sharp. Only one sample is over ISO
  1000: recheck with the owner's night frames. Colour noise stays Apple's (whole-frame).
- **Merged DNGs** (Dec 2): a merge writes its light behind each pixel, in frames
  (`FrameMerger`'s average, its noise ÷ √ of it), into the DNG's Software tag ("Keepers (merge,
  3.20 frames of light)"); the editor reads it back (`Source.mergedLight`) and the noise limit
  uses the ISO divided by it (`Source.noiseISO`), so an ISO 3200 merge of 3.2 frames gets
  detail as an ISO 1000 frame would. Merges saved before this read as one frame. Apple
  sharpens nothing on a linear DNG, so until Dec 29 a merge's only sharpening was the masks'.
- **Our DNGs get our noise reduction and RAW Sharpening** (Dec 29): `LibRawBacking.detail`
  develops them as it does a RAF on LibRaw (`Source.developsDetail`), starting from the
  camera's table at `noiseISO` (a 3.2-frame merge at ISO 3200 starts as ISO 1000: RAW
  Sharpening 0.5, less noise reduction), or `NoiseTuning.ourDNG` (sharpening only) for a
  camera with no table. The Noise tool shows the RAF's controls and eye for them. Edits of our
  DNGs saved without noise values pick this up when opened (they looked unsharpened before).
- **Merges start at RAW Sharpening 1.0, radius 0.8** (Dec 29, owner's pick from
  `MergeSharpeningSheetTests`, after per-tile alignment): `NoiseTuning.mergeSharpness` and
  `mergeRadius` replace the table's sharpening for a DNG with more than one frame of light;
  noise reduction and colour stay the table's at `noiseISO`. Single-frame DNG saves keep 0.5.
- **Not yet**: Auto's recipe (step 6: from the owner's edits with the new sliders; sky and
  walls toward negative Texture as the ISO rises).

**Open questions**

- Our own per-region noise reduction: an edge-aware smoothing of the luminance detail band
  inside the sky and skin masks may be enough, without a full denoiser.
- Apple's default sharpening (0.9) looks crunchy and shows false colour on twigs
  (`HDR-PLAN.md`'s demosaic test). Once Texture exists, a lower global start with Texture per
  region may look better than the current default.

**Gate**: on the owner's samples at 100 %, foliage and fabric crisper with Texture than with
Clarity alone, no haloes at sky edges with the edge-aware Clarity, and no visible grain boost
at ISO 3200 with the ISO limit on. Owner review on the phone.

## 2. Burst stacking: replaced by Merge

Editor burst stacking (Stack Burst in the Noise tab, version 1) was removed on Nov 29, 2026.
Merge now averages bursts and brackets alike, before saving, into a merged DNG that saves to
Photos like any frame. See [STACK-PLAN.md](STACK-PLAN.md). Its parts live on in `FrameMerger`
(noise-calibrated block and per-pixel agreement tests, robust spread).

## To check on the phone

1. Release build. Open an ISO 1600+ RAF in the editor. Under Noise, zoom to 100 % and compare
   the tuned sliders with Before.
