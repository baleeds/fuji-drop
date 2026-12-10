# Lens Blur: more bokeh behind the subject

Dec 10, 2026. Proposed by Claude; the owner's answers are under "Decided". Builds on the Subject matte and the Background
layer (`docs/MASKS-PLAN.md`) and the removal fill (`docs/REMOVE-PLAN.md`).

## Decided (owner, Dec 10)

- **Any mask can carry Lens Blur**, not only the Background ("One blur, many masks" below),
  **except the Subject**: the slider is hidden on a Subject layer that isn't inverted (it would
  only blur the subject itself). Inverted, it's the Background and shows it. Person and every
  other region keep it (a stranger in the background is a fair thing to blur).
- **v1 ships without depth**, with the fade from the subject's base; depth comes in v2.
- **Round discs only** to start; no blade count.
- **No fill behind the subject, for now** (Dec 10, after the prototype found no difference):
  v1.5 is dropped. Back on the table only if a real photo shows thin or smeared discs at the
  subject's edge.

## The goal

A **Lens Blur** slider on a mask layer (the Background first of all) that makes the background look as a wider aperture
would have left it, not as a blur filter does. The test: next to a real f/1.4 shot, nobody should
point at the edit.

## Why a plain blur looks fake

Gaussian-blurring the inverted Subject gives itself away in six ways, roughly from most to least
noticeable:

1. **A halo round the subject.** The blur gathers the subject's own pixels, so a soft ghost of the
   subject bleeds out over the background. A lens never smears what's in front onto what's behind.
2. **Grey smudges instead of discs.** An out-of-focus point of light spreads into a flat disc with a
   fairly hard edge (the aperture's shape). A Gaussian spreads it into fog, and in display-referred
   values a bright point averages down to grey.
3. **A cardboard cutout.** Real blur grows with distance from the plane of focus
   (blur ∝ |1/z_focus − 1/z|). One amount everywhere outside the mask puts sharp feet on
   equally blurred ground right beside them.
4. **Sharp background through the hair.** Where the matte is part-transparent, the original sharp
   background still shows through between strands unless it's replaced too.
5. **Plastic.** Blurring removes the sensor noise; the background goes smooth next to a textured
   subject.
6. **Too much.** Past what any lens on this camera could do, it reads as an effect.

## How it works underneath

### Where in the render

**On the decoded light, right after the removals** (`EditRenderer.swift:161`), before Light,
Colour, the stock and the other masks. Defocus is optical: it happens before the sensor, so
everything after (exposure, the stock's curve, halation, grain) should see the blurred light as
it sees any other light. This is also where highlights still have their headroom, which the
discs need (point 2). The slider sits on a mask layer for the person editing (`MaskAdjustments.lensBlur`), but
unlike the other adjustments it isn't applied with the layer, after the light: all layers'
Lens Blur is gathered into one blur at this point (below).

### One blur, many masks

Each layer with Lens Blur contributes `amount × its mask` to a **strength map**:
`strength(x) = max over the layers of amount_i · mask_i(x)` (max, not sum, so two overlapping
layers at 0.5 don't make 1). The steps below then run once, on that map:

- The gather's weights are the strength map itself (choked), so sharp areas (the subject, or
  whatever no layer blurs) never bleed into blurred ones.
- The render is in a few strength slices, each blurred with one fixed disc and composited back
  to front: the same machinery v2 uses for depth, so v1 builds it and v2 only changes what feeds
  the map.
- The fade from the subject's base (step 4) applies only to layers that are the Subject inverted
  (the Background); a Sky or a brushed area blurs by its mask alone.
- The composite (step 5) uses each layer's own mask; the matte matters for the Subject's and
  Person's edges, the Edge blend for Sky's.

### The steps

1. **Weights.** `w` = the strength map (for the Background alone: the inverted Subject, from its
   matte), choked a little so no sharp edge leaks in.
2. **Highlights lifted.** Before blurring, light above about the clip point is boosted (a curve
   like `FilmOptics.glowCurve`, on light). The RAF's highlights clip; a streetlamp clipped at 1.0
   blurred as 1.0 makes a dim disc. The lift gives it back some of the energy it really had.
3. **The disc blur, background only.** `blur(img · w) / blur(w)`, the weighted average already
   used for skin (`EditRenderer.swift:927`), with a disc kernel instead of a Gaussian. Where the
   subject was, the gather uses only background, so no halo.
   - Kernel: a flat round disc (decided: no blade shapes for now), `CIBokehBlur` to start (radius, `ringAmount` ≈ 0.1–0.2 for the slightly
     brighter rim, `softness` low). A Metal kernel (`tools/build-kernels.sh`) if it's too slow or
     to add cat's-eye discs toward the corners.
   - At ½ or ¼ size, then enlarged guided by the picture (as baked masks are, `upsample`).
     Bokeh carries no fine detail, so nothing is lost and the radius is 2–4 × cheaper per side.
4. **Strength across the frame.** Without depth (v1, decided), the Background's blur fades in from the bottom of the
   Subject's box upward and outward: the ground at the feet stays near sharp, the far background
   gets the full amount. With depth (v2), below.
5. **Composite through the matte.** Sharp subject over the blurred background, using the Subject's
   matted alpha at full quality. Part-transparent hair now has blurred background behind it
   (point 4). Edge quality is the matte's quality: this is where a bad matte shows most.
6. **Noise put back.** A fine grain matched to the photo's noise at its ISO, on the blurred area
   only, so the background doesn't go plastic. (The film grain slider is separate, later, over
   everything, and needs no change.)

### Strong blurs: fill behind the subject (v1.5, dropped for now)

For large radii the weighted average in step 3 has too little background near the edge and the
discs near the subject come out thin or smeared. Fill behind the subject first with LaMa
(the remove fill, the Subject mask widened as its area) and blur the filled picture. The fill is
saved as a removal's is, as files of the keeper, and is never shown itself.

Dropped for now (owner, Dec 10): the prototype showed no difference at Lens Blur 2 (step 1
below). The prototype's `--lama` sheet stays, to check again if a photo needs it.

### Depth (v2)

The X-T1's RAFs carry no depth, so it has to be estimated: a monocular depth model (Depth Anything
V2 small to start) converted to Core ML with the tools in `tools/scene-segmentation` and
`tools/subject-matte`, run at the reference size (1500 px) and stored like the other measured
maps.

- Focus depth = the Subject's median depth.
- The strength map becomes `amount · mask · |disparity − focus disparity|` (normalized), replacing
  the v1 fade from the subject's base; the slice render is unchanged.
- Things in front of the subject blur too (a foreground branch), which the mask alone can't do.

## The slider

- 0…1, the disc's radius at 1 about **3 % of the frame's long edge**, sized as a fraction of the
  frame like `FilmGrain` so the preview and the saved photo match at every scale.
- The photo's own blur is already there; the boost adds to it. Kept short of effect territory
  (point 6); to be tuned on samples.

## Performance

At export (16 MP, radius ~150 px at full size) a disc gather is heavy. At ¼ size the radius is
~37 px on a 1240 × 830 image, about what `CIBokehBlur` does in tens of milliseconds. To measure on
the phone at step 1, against the 47–57 ms mask renders in `MASKS-PLAN.md`.

## Steps

1. **Prototype** (Python, `tools/bokeh`): on the sample RAFs, a plain Gaussian, then each of
   steps 1–6 added, as a contact sheet; the owner picks what's worth it.
2. **v1 in the kit:** the strength map and slice render, steps 1–6, Lens Blur on every mask layer
   (an edit version bump for the new adjustment), tests that the editor and export
   render alike (as `MaskLayerTests.testEditorAndExportRenderLayersAlike`).
3. ~~**v1.5:** the LaMa fill behind the subject for strong blurs.~~ Dropped for now.
4. **v2:** the depth model, its conversion and the layered render.

## Step 1: the prototype (Dec 10)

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

## Open questions

1. **Run the sheet on the owner's RAFs** with the app's Subject matte, for the highlight lift and
   the noise, which the JPEGs can't settle.
