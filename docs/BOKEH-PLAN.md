# Lens Blur: more bokeh behind the subject

Dec 10, 2026. A proposal, nothing decided yet. Builds on the Subject matte and the Background
layer (`docs/MASKS-PLAN.md`) and the removal fill (`docs/REMOVE-PLAN.md`).

## The goal

A **Lens Blur** slider on the Background layer that makes the background look as a wider aperture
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
discs need (point 2). The slider sits on the Background layer for the person editing; underneath
it's a property of the edit, not one of `MaskAdjustments`' after-the-light adjustments.

### The steps

1. **Weights.** `w` = the Background mask (inverted Subject, from its matte), choked a little so
   no subject edge leaks in.
2. **Highlights lifted.** Before blurring, light above about the clip point is boosted (a curve
   like `FilmOptics.glowCurve`, on light). The RAF's highlights clip; a streetlamp clipped at 1.0
   blurred as 1.0 makes a dim disc. The lift gives it back some of the energy it really had.
3. **The disc blur, background only.** `blur(img · w) / blur(w)`, the weighted average already
   used for skin (`EditRenderer.swift:927`), with a disc kernel instead of a Gaussian. Where the
   subject was, the gather uses only background, so no halo.
   - Kernel: a flat disc, `CIBokehBlur` to start (radius, `ringAmount` ≈ 0.1–0.2 for the slightly
     brighter rim, `softness` low). A Metal kernel (`tools/build-kernels.sh`) if it's too slow or
     to add cat's-eye discs toward the corners.
   - At ½ or ¼ size, then enlarged guided by the picture (as baked masks are, `upsample`).
     Bokeh carries no fine detail, so nothing is lost and the radius is 2–4 × cheaper per side.
4. **Strength across the frame.** Without depth (v1), the blur fades in from the bottom of the
   Subject's box upward and outward: the ground at the feet stays near sharp, the far background
   gets the full amount. With depth (v2), below.
5. **Composite through the matte.** Sharp subject over the blurred background, using the Subject's
   matted alpha at full quality. Part-transparent hair now has blurred background behind it
   (point 4). Edge quality is the matte's quality: this is where a bad matte shows most.
6. **Noise put back.** A fine grain matched to the photo's noise at its ISO, on the blurred area
   only, so the background doesn't go plastic. (The film grain slider is separate, later, over
   everything, and needs no change.)

### Strong blurs: fill behind the subject (v1.5)

For large radii the weighted average in step 3 has too little background near the edge and the
discs near the subject come out thin or smeared. Fill behind the subject first with LaMa
(the remove fill, the Subject mask widened as its area) and blur the filled picture. The fill is
saved as a removal's is, as files of the keeper, and is never shown itself.

### Depth (v2)

The X-T1's RAFs carry no depth, so it has to be estimated: a monocular depth model (Depth Anything
V2 small to start) converted to Core ML with the tools in `tools/scene-segmentation` and
`tools/subject-matte`, run at the reference size (1500 px) and stored like the other measured
maps.

- Focus depth = the Subject's median depth.
- Each pixel's disc radius ∝ |disparity − focus disparity|, times the slider.
- Rendered in 4–8 depth slices, each blurred with one fixed disc and composited back to front with
  the weights from step 3. That's the standard layered approach and avoids a per-pixel gather of
  changing size.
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
2. **v1 in the kit:** steps 1–6, slider on the Background layer, tests that the editor and export
   render alike (as `MaskLayerTests.testEditorAndExportRenderLayersAlike`).
3. **v1.5:** the LaMa fill behind the subject for strong blurs.
4. **v2:** the depth model, its conversion and the layered render.

## Open questions for the owner

1. **Background only, or any mask?** The render point above means one Lens Blur per photo. Allowing
   it on other masks (Sky, a brushed area) means one blur with the union of their weights; a
   Subject layer's Lens Blur makes no sense.
2. **Does v1 ship without depth?** The ground-plane fade covers people standing on ground; it's
   wrong for a subject against a wall or a portrait cut off at the waist.
3. **Aperture shape:** round only, or a blade count to choose (7 for most XF lenses)?
4. **The fill in v1.5:** always for strong blurs, or only when the edge looks thin?
