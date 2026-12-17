# Brow Shadow and Under Eyes

Dec 16, 2026. Proposed by the owner, prototyped by Claude (Python on MediaPipe's Face Landmarker,
the same 478 points as `FaceMeshTopology`); the owner's answers are under "Decided". Two new Face
Enhance sliders, next to Smooth Skin, Eyes, Teeth, Lips and Hair (`EditRenderer.faceEnhance`).

## Decided (owner, Dec 16)

- **Tone evening, not a Shadows slider.** The skin round the eyes is brought toward the skin
  round it (cheeks, temples, forehead, the nose's sides), as a retoucher paints the low-frequency
  layer in frequency separation, or dodges raccoon eyes. Pores, lashes, lines stay.
- **The region** runs from the brows' lower edges to a third of the way from the lower lid to the
  upper lip ("less than halfway"), past the outer eye corners, and down beside the nose; the eyes
  (with room for lashes), brows, glasses and everything not skin are out.
- **Two sliders, split at the eye line** (owner, after the prototype):
  - **Brow Shadow** (`faceBrowShadow`): above the eye line. Lighting: overhead sun's raccoon eyes,
    a deep socket under a brow. Light only, never colour, so eyeshadow stays.
  - **Under Eyes** (`faceUnderEyes`): below it, the inner corner's hollow included. The person:
    tired, older, thin skin. Light and colour (purple and blue under-eyes pulled to the skin's).
  Why two: one is fill light, the other a retouching choice; a moody portrait keeps its brow
  shadow and still cleans up under the eyes, an older face keeps its under-eyes and still loses
  midday sun's raccoon eyes; and Auto treats them differently.
- **The sliders limit themselves, so Auto can set them.** Every face is a little darker round
  the eyes than round them in good light (the upper lid faces down into the socket). The face's
  strength is decided once: each zone's (above / below the eye line) median shortfall against
  an allowance, 0.45 stops above and 0.15 below; nothing at the allowance, full at twice it
  (smooth between); the face takes the stronger of the two, so a sun shadow across both is
  lifted as one. Measured (median shortfall above the eye, after taking out thin dark
  features): evenly lit faces 0.22–0.45, deep-set eyes 0.6–0.8, an overhead-sun shadow painted
  on 0.5–1.1, real raccoon eyes 1.3–2.0.
- **The light keeps its shape** (owner, Dec 16: the pixels keep their relationship to each
  other; the magnitude can rise). Every pixel loses the same share of its shortfall, 85 % at
  full strength: the shadow gets shallower, not reshaped. A per-pixel strength (a gate on each
  pixel's own shortfall, or a share rising with it) took more off some depths than others.
- **Auto** sets Brow Shadow 0.66 (about 56 % of a shadow's depth taken away) and Under Eyes
  0.33 (about 28 %, its creases with it: taking someone's under-eyes away changes how they look)
  on every photo with faces; nothing happens on evenly lit faces. Owner's call, Dec 16, after
  creases (was 0.5 and 0.25; before that 1.0 and 0.5). To be tuned on the owner's photos.

- **Under Eyes lifts its creases too** (owner, Dec 16, after the crease prototype: skin lifted
  round creases left as dark read as drawn on). Each crease loses the same share as the face's
  skin (Under Eyes × the face's strength), not a fixed share; a strong crease change when the
  slider is pushed hard is fine.

## How it works (`EyeShadows.swift`)

Per face, on a small grid (the face 160 px wide), from the guide (the decode at the base
exposure, as every mask and Face Enhance part is laid along), so the preview and the full-size save
agree and no slider changes what's measured:

1. **The region**, from the landmarks: one polygon (brows' lower edges outer → inner, between the
   brows, the left brow, the left outer side down, the left lower edge (the lower lid dropped by
   0.33 × eye line → upper lip), a notch over the nose bridge, the right lower edge, the right outer
   side). Feathered 3.5 % of the face width. Times the face's skin (`FaceParts` `.skin`: no eyes,
   brows, lips, hair, accessories), times the eyes grown for lashes taken out. `upper`: 1 above
   the eye line, 0 below, over 0.2 × (eye line → lip).
2. **The reference**: skin round the region (the region's polygon blurred out by 10 % of the face
   width, the region itself, the lips taken out).
3. **Light in stops** (log₂ luminance), and **thin dark features taken out** (lashes at the lid's
   edge, the lid crease, stray brow hairs, fine lines): non-skin filled from the skin round it, then
   a grey closing 3 % of the face wide. Without this the upper lid read as shadow on every face
   and no allowance could tell good light from bad. Both the region and the reference are
   closed, or textured skin reads brighter than its reference.
4. **Expected**: the reference's light, clipped at its upper quartile (shine doesn't set the
   target), stretched over the region (normalized convolution, σ 9 % of the face width). **Own**:
   the region's light from skin alone (the eyes would pull it down at their edges: a bright rim),
   σ 3.5 %. Shortfall = expected − own, ≥ 0.
5. **Strength** k (one per face) = 0.85 × smoothstep((median shortfall − allowance) / allowance),
   the larger of the zone above the eye line (allowance 0.45) and below (0.15).
   **Lift** = shortfall × k, soft-limited to 3 stops (tanh), × the region. Split into `upper` (Brow Shadow's) and the rest (Under Eyes').
6. **Colour** (Under Eyes only): each channel's stops off the luminance, the reference's against
   the region's own, × the same weights, only as far as light is lifted there.

Kept per face, measured over the whole frame and kept with the faces (`FaceParts.kept`: a zoomed
view's decode is only the area it shows, stretched past it, so it uses the fit view's or the
save's; until one exists it measures its own, held with its decode): Brow Shadow's log gain, and Under Eyes'
per channel. Each render: gain = 2^(brow × upper + under × (lower + colour)) on the grid, laid
over the picture (smooth, so scaled plainly), multiplied in. Before skin smoothing, so Smooth Skin
evens the result.

**Creases** (Under Eyes only, `measureCreases`), per face, once per held decode (`HeldMaps`),
from the guide at the rendering's size, on a grid where the face is at most 400 px wide; faces
under 100 px wide in the picture (the reference decode) are left alone, judged there so the
preview and the save agree:
log₂ luminance; pores closed away (a square 0.004 × fw); then a closing along a line 0.02 × fw
each side, in eight directions: a crease's depth (closed − before) is ~0 along it and full across
it, a freckle's full in every one, so depth = most − least over the directions. Blurred 0.003 ×
fw. Only below the eye line, inside the region, clear of the eyes (grown 0.03 × fw: the lower
lid's rim and lashes are lines too). A floor of twice the region's median depth (at least 0.03
stops) comes off every pixel, softly, so skin texture and noise stay. Held at full amount,
1.5 · tanh(strength × depth / 1.5) (as `Grid.lower`), only for faces with a strength; each render:
gain = 2^(Under Eyes × that), laid over the picture like the grid.

## Prototype results (Dec 16)

Nine faces (eight from Wikimedia Commons, the owner's own) and three with an overhead-sun shadow
painted in (0.8 stops, mostly above the eye). Average lift above the eye at full strength: evenly
lit 0.04–0.13 stops, studio and deep-set 0.18–0.25, painted 0.18–0.32, real raccoon eyes
0.38–0.40. Of a painted shadow, 41–71 % comes off above the eye, most of it below. No rim at the
eyes, no grey patch.

**One strength per face (Dec 16).** Per-pixel strengths reshaped the shadow: a flat 75 % share
after a per-pixel gate gave a painted shadow's light edges 83 % back and its dark core 57–59 %; a
share rising with the shortfall evened that (105 / 80 / 83 / 91 % across 0.1–0.3 / 0.3–0.5 /
0.5–0.65 / 0.65–0.9 stops) but still bent the shadow's shape. With one strength per face:
120 / 83 / 86 / 85 %: the same share at every depth (the lightest edges over 100 % only because
the measured shortfall is blurred wider than the painted shadow). Evenly lit faces now get
nothing at all (0.002 stops on average, was 0.08); deep-set eyes about 0.3 above the eye.
Separate strengths above and below the eye were tried: a sun shadow's lower half was then left
(41–48 % back) while its upper half came up.

## Open

- One strength per face, not per eye: hard side light (one eye in shadow) gets the average.
- A painted shadow near the allowance (one of three) gets almost nothing: the threshold sits
  between it and evenly lit faces with the same median.

- Allowances from 9 faces and 3 painted shadows: tune on the owner's photos in harsh sun.
- Hard side light: the shadowed eye's surroundings are dark too, so little should lift, but it's
  untested.
- Bags past the dark crease (the bulge's highlight) are shape: not this tool.
- Creases: the shadow line beside the nose is lifted on some faces (DSCF3478-0, tilted and
  smiling): it's shape, not a crease.

## Crease prototype (Dec 16)

On the owner's samples (`EyeCreaseProbeTests`, crops in `build/eye-creases/`; 54 faces at least
350 px wide at full size). First try, a closing at crease scale less one at pore scale: freckles
lifted, and the lower lid's rim. Line-shaped only (eight directions) kept freckles; 0.03 × fw
clear of the eyes kept the rim. On a dim, noisy face (DSCF5575-0) noise was lifted all over until
the floor (its median depth 0.13 stops, twice that comes off). Floors across faces 0.03–0.40
stops. The owner compared creases at the face's own share against a fixed 60 %: the face's own.
Measuring at full size took 0.08–4.7 s a photo on the Mac (a 1217-px face); on a grid capped at a
400-px face, 0.15–0.23 s for one or two faces, 0.85 s for twelve (DSCF0575), 0.02–0.17 s at a
2048-px preview. Synthetic (`EyeShadowsTests`): a 0.5-stop line 6 px wide (face 600) found
0.42 deep, a freckle as dark 0.00, textured skin 0.00.
