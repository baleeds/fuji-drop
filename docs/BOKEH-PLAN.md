# Lens Blur: smoother bokeh

Dec 10, 2026. Proposed by Claude; the owner's answers are under "Decided". Builds on the Subject matte and the Background
layer (`docs/MASKS-PLAN.md`) and the removal fill (`docs/REMOVE-PLAN.md`).

## Decided (owner, Dec 10)

- **The goal is smoothing bokeh that's already there**, not adding bokeh to a sharp photo. The
  X-T1's photos shot open already have real defocus; Lens Blur makes it creamier and a little
  stronger, as a faster lens would have. (This replaces the first plan, which blurred the masked
  area by one amount with a fade from the subject's feet: see "What changed" below.)
- **A whole-frame Lens Blur in the Detail tool is the main control** (owner, Dec 10, after
  trying v1): the defocus map already decides what's out of focus, so the slider needn't be tied
  to the Background. A subject close to the camera gets its own falloff (a far shoulder)
  smoothed too; its sharp face stays as it is.
- **Each mask's Lens Blur adds to it**, −1…1, as a mask's Texture does: more behind the subject,
  none on a lamppost. The sum is clamped to 0…1. With the whole frame's at 0 a mask's works on its
  own, as in v1. Every region has it, the Subject included; Skin doesn't (People has it).
- **The Subject orders depth, without limiting where the blur goes**: the subject's soft parts
  are gathered only from the subject, the rest only from the rest, so a soft shoulder takes on no
  background colour and the background no halo. Lens Blur needs the masks measured for this,
  mask or not.
- **Show Blur Map**: an eye by the Detail tool's Lens Blur, as a mask's, shows the defocus map
  over the picture: what's out of focus tinted blue, more the further out, what's in focus
  dimmed (`MaskOverlay.blurMap`, `LensBlur.blurMapTint`).
- **Round only** to start; no blade shapes.
- **No fill behind the subject, for now**: the prototype found no difference. Back on the table
  only if a real photo shows thin or smeared discs at the subject's edge.

## The goal

A **Lens Blur** slider (the Detail tool's, each mask adding to it) that takes a photo shot
with shallow depth of field and leaves its out-of-focus areas as a faster lens would have: the
same picture, the same depth, but smoother bokeh. Busy, nervous bokeh (hard-edged discs, the
double edges foliage gets from some lenses, harsh outlines) melts; what's in focus stays as it
is. The test: next to a real shot two stops faster, nobody should point at the edit.

## What changed (Dec 10)

The first plan treated the background as sharp and blurred it by the slider's amount, faded in
from the subject's feet as a stand-in for depth. For photos that already have bokeh that's the
wrong way round: the photo itself says how far out of focus each part is. So:

| | First plan | Now |
| --- | --- | --- |
| How much each part blurs | The slider, faded from the feet | The slider × the blur already there (measured) |
| What stays sharp | The subject, and the ground at the feet by the fade | Whatever is in focus, by measurement |
| Kernel | Flat disc, a brighter rim | Soft round kernel, no rim (a rim is what makes bokeh nervous) |
| Highlights | Lifted, to make bright discs | Kept: they're discs already; tuned only so smoothing doesn't grey them |
| Gather from | The masked area | What's already out of focus, the subject and the rest apart |

Kept from the first plan: no gather across the subject's edge (no halo), the layered render, the
noise put back, the hair seen through, every layer's Lens Blur in one blur.

## Why smoothing with a plain blur looks wrong

1. **A halo round the subject.** The blur gathers the subject's own pixels, so a soft ghost of the
   subject bleeds out over the background. A lens never smears what's in focus onto what's behind.
2. **Flattened depth.** One amount everywhere makes the slightly soft middle distance as mushy
   as the far background, and the ground at the subject's feet goes soft beside sharp shoes. The
   blur already there grows with distance from focus; the added blur has to follow it.
3. **In-focus things outside the subject blurred.** A sign in the focus plane beside the subject
   is sharp in the photo and must stay so, mask or not.
4. **Plastic.** Blurring removes the sensor noise; the background goes smooth next to a textured
   subject.
5. **Too much.** Past what a lens two stops faster could do, it reads as an effect.

## How it works underneath

### Where in the render

**On the decoded light, first of all** (the start of `EditRenderer.filmFinish`, right after the
removals put in at decode), before Light, Colour, the stock and the other masks. Defocus is
optical: it happens before the sensor, so everything after (exposure, the stock's curve,
halation, grain) sees the smoothed light as any other light. The slider sits on a mask layer
(`MaskAdjustments.lensBlur`), but all layers' Lens Blur is gathered into one blur here.

### The blur already there: the defocus map

At edges a defocused picture's gradient is that of a step blurred by the lens. Blurring the
picture again by a known σ₀ and comparing gradients gives the blur that was there (Zhuo & Sim,
"Defocus map estimation from a single image", 2011):

    R = |∇I| / |∇(I ∗ g_σ₀)|,   σ = σ₀ / √(R² − 1)

measured at edges only (where the gradient is strong enough to trust), then spread over the
rest of the picture along its edges (a weighted average of the edge readings, confidence by
gradient strength, then the edge-following upsample the masks use). Measured on the light
sRGB-encoded (the guide), at a fixed size, so the preview and the save agree. Three things the
prototype found it needs:

- **Several scales.** At full size a soft edge is too faint to be found, and only grain is
  read: the first try measured σ ≈ 1 px on backgrounds plainly ten times that. Read at the
  picture shrunk 1, 2, 4 and 8 times, each reading kept where its blur is in the range that
  scale measures well.
- **Crisp edges win.** At the coarse scales fine sharp texture (bark, leaves, fabric) averages
  into soft-looking edges and reads as blurred: an in-focus log under the subject was smeared.
  Defocus can't make a strong crisp edge, so where those are dense at full size the area is in
  focus, whatever the coarser scales say.
- **Sharp only in areas of some size** (owner, Dec 10, after a garland in the background stayed
  sharp in v1). Depth changes smoothly but at an object's edge, so a blurred thing with crisp
  bits punching through can't be a lens's doing: high-contrast twigs, sharpened in camera, pass
  the crisp-edge test. Outside the subject, an in-focus area narrower than about 25 px (at
  1500 px) inside blur is read as the blur round it (a closing on the map). A log, the ground or a
  wall in the focus plane is wider; a thin thing really in focus beside the subject (a lamppost)
  gets smoothed, and can be masked out. If a dense garland still holds, widen it (`sharpMinimum`).
- **Wide fill for flat areas.** Calm water or a plain wall has no edges: filled from ever wider
  rings of readings, then the area's own mean.

### One blur, many masks

The whole frame's Lens Blur and each layer's make a **strength map**:
`strength(x) = clamp(whole + Σ over the layers of amount_i · mask_i(x), 0, 1)` (each layer's
−1…1). The added blur at each pixel is

    r(x) = strength(x) · k · σ(x),   capped at about 3 % of the long edge

with `k` set so Lens Blur 1 is roughly two stops faster (the blur already there doubled: blur grows with the aperture's width, √2 a stop). In
focus (σ ≈ 0) nothing changes, whatever the mask.

Dec 18: the defocus map read σ about 1.3 times too high (σ 3 as 4.2, 6 as 8.6, 12 as 13.8: the
reading's own blur, about 0.6 px² at each scale, not taken away). With that taken away it reads
σ 1–16 to within 0.1 px, and `k` was raised 1.3 times to keep the strength the owner had tuned
against, so Lens Blur 1 is now about 2.5 times the blur already there.

- The gather's weights are "already out of focus" (a ramp on σ), choked, so sharp things (a
  sign in the focus plane, a sharp face) never bleed into what's smoothed. With a Subject they're
  split by its matte into two gathers, the subject's and the rest's, each laid on its own part
  (depth order). This doubles the blurs when there's a subject: time it on the phone.
- The render is in a few radius slices, each blurred with one fixed kernel at a reduced size and
  blended by `r(x)`: the same machinery v2 uses for depth.

### The steps

1. **Defocus map** σ(x), as above.
2. **Weights** `w` = ramp(σ), split by the Subject's matte into its part and the rest's, each
   choked a little.
3. **Smoothing:** `blur(img · w) / blur(w)` per part with a soft round kernel, in radius
   slices, at ½ or ¼ size then enlarged, each part's laid on its own part. The gather uses only
   what's out of focus, so no halo.
4. **Composite by the radius**, sharp where `r` is 0. Part-transparent hair keeps the
   background seen through it; it's already defocused, so unmixing it (the first plan's step) is
   to check on the prototype, not assumed.
5. **Noise put back**, matched to the photo's, on the smoothed area only. Measured from the photo
   itself where it's out of focus (`LensBlur.measuredNoise`), not modelled from ISO and exposure.

### Depth (v2)

The defocus map can't read flat areas and can't tell in front of the focus plane from behind it
(a wider aperture blurs both, so that mostly doesn't matter). A monocular depth model (Depth
Anything V2 small, Core ML) would fill the flat areas and let Lens Blur add depth blur to a photo
that has little. Later, and only if the defocus map falls short.

## The slider

- 0…1: at 1 the blur already there about doubled (two stops faster), capped at about 3 % of the
  long edge; sized as a fraction of the frame like `FilmGrain`, so the preview and the save match.
- Possibly later, labelled as an aperture ("f/2.8 → f/1.4") from the RAF's f-number.

## Performance

The defocus map is measured once per photo at a fixed size and held (it doesn't change with the
sliders). The smoothing runs on every render, at ≤ 1024 px with a few slices; to measure on the
phone against the 47–57 ms mask renders in `MASKS-PLAN.md`.

## Steps

1. **Prototype** (Python, `tools/bokeh`): the first plan's steps (done, below), then the
   defocus map and the smoothing scaled by it, on stand-ins with real bokeh.
2. **v1 in the kit:** the setting, slider and version 23; the defocus map (`DefocusMap.swift`,
   measured on the CPU once per decode, held) and the render (`LensBlur.swift`), steps 1–5; tests
   (`LensBlurTests`, and Lens Blur in `MaskTests.testEditorAndExportRenderLayersAlike`).
   Written Dec 10 without a Swift toolchain: to build, run `tools/build-kernels.sh` for its kernels,
   run the tests, and time the defocus map and a render on the phone. Then (Dec 10, after the
   owner tried it) the whole frame's slider in Detail, each mask's adding −1…1, and the depth
   order (`LensBlurTests.testTheWholeFrameSmoothsWhatsOutOfFocusOnly`, `testAMaskTakesItAway`,
   `testASoftSubjectTakesNoBackgroundColour`). Version 23 was never released, so its masks'
   values keep their meaning on their own; how they mix with each other changed (they add).
3. **v2:** the depth model, if the defocus map falls short. It did (Show Blur Map on DSCF2808:
   blotches on sweaters and fur, patches over water and trees); the spike is
   `docs/depth-spike.md`. In the kit Dec 10: Depth Anything V2 Small (INT8, 24 MB,
   `DepthEstimation`) measured in the bake (bake 5, `EditMasks.depth`, saved as "baked.depth"),
   and Lens Blur's map from it (`DepthBlur`): no blur on the Subject, and elsewhere the distance
   in depth past the Subject's own depth (at most 0.1 of the photo's), times a scale from the
   defocus map's readings; the rest's depth read 3 depth pixels outside the Subject's matte and
   filled in under it, so no sharp ring round it. Without a Subject, the focus plane is what the
   defocus map reads as in focus. The defocus map is used as it is until a photo's masks have the
   depth, or when the depth gives no focus plane or scale. On DSCF2821 at Lens Blur 1: his face
   0.03 px σ (at 1500), her face 0.9, the trees 6.2, the water 5.9. Stray hairs outside the
   Subject's matte (DSCF0003) are blurred with the background. Not yet tried on the phone.

## Step 1: the prototype, first plan (Dec 10)

`tools/bokeh/contact_sheet.py`. Run on three stand-in photos, not RAFs: portraits from the PPM-100
matting set (JPEGs with hand-made mattes, so better edges than the app's matte will give; kept out
of the repo). A street portrait with a busy background, a full-length performer on paving and a
backlit portrait with curly hair against the sky. Lens Blur 1 (disc radius 45 px at 1500 px).

| Step | What it did on the samples | Verdict |
| --- | --- | --- |
| 3 Background only | Removes the halo: a light ring round white hair and a dark one round dark hair against the sky with the plain Gaussian, none with it | Must have |
| 4 Round disc | Subtle on these; disc edges show on bright spots. Costs nothing extra | Keep |
| 5 Linear, lifted | The biggest "lens" change: lights in the background become bright discs instead of grey smudges. First try lifted every bright area and blew out a white shirt and a white ledge; now only clipped areas small next to the disc are lifted (`lift`). A clipped white ledge in a JPEG still blooms: a RAF's headroom should tell paint from lamps better | Keep; tune on RAFs |
| 6 Hair unmixed | Takes the sharp background out of the hair (the striped pillar showed through white wisps). Plain unmixing makes colour fringes where the matte is thin, so the colour is kept near the subject's own and only the see-through edge changes | Keep |
| 7 Fade from the feet | Paving at the feet stays sharp, which reads right. Crude for upright things at the same height in the frame (a speaker, people's legs behind): they get as little blur as the ground there. Depth fixes it | Keep for v1 |
| 8 Noise back | Without it the blurred area looks plastic next to the subject in the 2× crops. Strength measured from the photo; chroma kept low | Keep; tune on RAFs |

**Fill behind the subject (v1.5), at Lens Blur 2:** no visible difference from v1 on any of the
three: the background-only average already gives the edge enough. So far the fill isn't worth its
LaMa run. Dropped for now (owner, Dec 10).

## Step 1b: the prototype, smoothing (Dec 10)

`tools/bokeh/smooth_sheet.py`, on four stand-ins with real bokeh from the same matting set: a
full-length portrait before willows and water, an autumn forest receding behind a woman on a log,
a night street with lights, a head before bar lights. Lens Blur 1.

| Column | What it did on the samples | Verdict |
| --- | --- | --- |
| Defocus map | Reads the backgrounds at σ 3–12 px (at 1500 px), the subjects near 0. Patchy at full size (readings from different scales disagree) but smooth enough once spread | Keep; smooth it more in the kit |
| First plan's v1 | Turns the street lights' discs to mush and the forest to a flat wash: wrong for photos with bokeh | Dropped |
| Uniform, soft | Smooth, but blurs whatever the mask holds: the in-focus log under the subject, the leaves at her feet | No |
| Scaled, flat disc | The log and the leaves stay sharp, the background smoother. Disc edges show faintly on the lights | Close |
| Scaled, soft | The same, creamier: lights grow into soft discs, the willows melt | **v1** |
| + noise | Measured from the JPEGs it's too strong; tune on RAFs | Keep; tune |

## Open questions

1. **Run the sheets on the owner's RAFs** with the app's Subject matte, for the defocus map and
   the noise, which the JPEGs can't settle.
   - **Noise, Dec 10:** the owner saw heavy grain on DSCF2821 (ISO 800, +3.9 EV) with the
     Background's Lens Blur up. The first model (variance ∝ ISO × exposure, guessed constant)
     put back, at Lens Blur 1 and against the photo's own noise out of focus (detail at 2 px):
     2821 6–10 ×; 0934 about 3 ×; 4840 about 2.5 ×; 3478 1.3–3 ×. The owner's luminance NR on
     2821 explained about a fifth of it. Now measured from the photo per render (its finest luma
     detail per unit of light, out of focus): 2821 0.9–1.1 ×; 3478 and 4840 1.3–1.5 × in the deep
     shadows, 0.6–0.9 × in the brights (`LensBlur.noiseMatch`). Not yet seen on the phone.
   - **Noise at small renders, Dec 10:** on the phone (with the depth's blur) the owner saw heavy
     grain zoomed out to 90 % and below, and in the JPEG preview; full size looked right. The
     per-render mean read the picture's detail as noise more the smaller the render: on 2821,
     against its full-size reading shrunk as white noise would be, 3.2 × at 3000 px, 12 × at
     2048, 37 × at 1500, 180 × at 1024 (the defocus map's weights the same: 3.5, 12, 33, 119 ×).
     Now read in 32 px tiles, the 25th percentile of the out-of-focus ones, once per decode
     from the decode at the base exposure: 2.1, 4.3, 7.5, 12 × (the photo's noise is coarser
     than a pixel, so it shrinks less than white noise). At 1024 px that's 1/22 of the
     variance put back before.
