# Mask refinement research: Edge snap, Edge blend and gated matting

For the masks refactor (`docs/MASKS-PLAN.md`, M4 "Refinements and baked masks"). Part 1 looks at
the two automatic edge refinements the renderer has today and generalises the second one so any
mask can use it (Sky and Windows use it now). Part 2 ("One edge refinement for every mask") looks
for a single method that suits any mask, and ends at gated guided matting on a trimap. Dec 6, 2026.

Code: branch `claude/edge-blend` in `~/code/fuji-drop` (on top of `claude/decode-headroom`).
`EdgeBlend.swift` is the generalised refinement; `EdgeBlendProbeTests.swift` renders the
comparisons below. Images are in `docs/images/mask-refinement/` (open them with the Read tool).

## Summary

**Where it ended (part 2):** gated guided matting on a trimap is a good edge refinement for every
mask whose edit blends linearly (Person, Subject, Greenery, Water, Buildings, …): it halves to
thirds the rims Vision's and the scene model's masks leave, brings stray hair into the Person
mask, and stays off the inside of the region and off what's merely near it. Sky and Windows,
whose edits blend in stops, stay on Edge blend for now. Decontaminated edits (applying an edit to
the region's share of each edge pixel only) worked but are parked as a future idea. It's in the
code (`GuidedMatte.swift`) but only reachable through the research probe: the app's renders are
unchanged.

**Part 1:**

- There are two kinds of edge refinement, and they solve different problems:
  - **Edge snap** decides *where* a boundary is. It's the colour guided filter in `GuidedMask`,
    run on every scene region.
  - **Edge blend** decides *how much* of each edge pixel is the region, where the boundary is a
    blend (out-of-focus branches, a window's blurred rim). It was `SkyRange`, Sky only.
- Edge blend is now one function for any mask (`EdgeBlend.refine(mask, guide:, settings)`), and
  the renderer uses it for Sky and Windows.
  - Measured on brightness, it reproduces `SkyRange` exactly (mean mask difference 0.0000).
  - Measured on colour, with a check that the region is the brighter side (what the renderer now
    uses), the sky gives up nothing on six sky photos, and the window's rim artifact goes away.
- **Its settings differ per mask.** What decides them:
  - whether the inside of the region can be any colour (a window's view) or is one material
    (sky);
  - whether bright things beside the region can be mistaken for it (a white cap beside a pane,
    pale stones below a horizon);
  - which side is brighter.
- **What edge refinement can't do:**
  - tell snow from cloud: both are white, and only one is sky;
  - take out thin things deep inside a region: climbing ropes well inside the sky;
  - mend a mask that's mostly wrong to begin with: the Animals mask on DSCF2828, or a window the
    model didn't find in DSCF2428.

## The two approaches

The renderer's mask pipeline for a scene region today (`EditRenderer.MaskLayers.mask`):

```
model map (96×64) → Edge snap (GuidedMask) → region rule (WindowMask for Windows)
                  → Edge blend (Sky, Windows) → minus Person
```

Both refinements read the renderer's **mask guide**: the decode at the photo's base exposure,
sRGB-encoded, before Exposure (`filmFinish`). That's the same role as the plan's reference
decode, so neither moves when Exposure moves.

"No refinement" in the images below is the model's map enlarged to the picture with
`EditRenderer.upsample` (Core Image's edge-preserving upsample against the guide) and nothing
else.

### Edge snap (`GuidedMask.swift`)

1. The model's map is upsampled edge-preserving to 8× the grid, then steepened around 0.5
   (`steepness` 4) so only the model's unsure band is left to decide.
2. A colour guided filter (He, Sun & Tang) at that size fits the mask, in each small window
   (`radius` 8 px at the working size, about one grid cell), as a linear function of the
   picture's colour. It snaps to colour edges, not just brightness edges (a red car on dark
   asphalt).
3. The fit's coefficients are enlarged and applied at full size ("fast guided filter"), so the
   edges are as sharp as the picture's.
4. Colour decides only where the model is unsure.

Parameters: **radius** (how far the boundary can move), **eps** 0.002 (sensitivity: edges
fainter than about √eps are smoothed over), **steepness** (how much of the model's band the
picture may decide). It finds hard boundaries. Where a boundary is a gradual blend, it can only
place a soft ramp, and it doesn't know which side each blended pixel belongs to.

### Edge blend (`EdgeBlend.swift`, was `SkyRange.swift`)

1. At 512 px on the long edge, it averages the picture's colour over pixels the mask is sure are
   inside (mask 0.85–0.98, eased) and, separately, sure are outside (0.02–0.15). The averages
   are Gaussian-weighted, with σ 3% of the long edge, or 12% where the near one finds too little
   of a side.
2. Each pixel's **share** of the region is its place between the nearby outside and the nearby
   inside:
   - **luma**: (luma − outside) / (inside − outside), which is `SkyRange`;
   - **colour**: the projection of (pixel − outside) onto (inside − outside). That's the same as
     luma when the sides differ only in brightness, and it also separates sides that are alike
     in brightness but differ in colour;
   - **distance**: 1 − |pixel − inside| / |outside − inside|. Tried and dropped (snow, below).
3. The mask becomes min(mask, share), or min(widened mask, share) when it may grow, within
   `reach` of its edge. Further inside than `depth × reach`, the mask stands.
4. Where the two sides differ by less than `contrast` (0.03–0.08, eased), it fades back to the
   mask.
   - In luma, that difference is signed: inside − outside. So it only acts where the inside is
     brighter, which is why the old `SkyRange` did nothing on a sky darker than its foreground.
   - In colour it's the distance between the sides, which has no direction. **Brighter inside**
     restores the luma check on top of it.

Settings (`EdgeBlend.Settings`): **reach** (fraction of the long edge), **depth** (how far
inside, in reaches, the share still decides), **grow** (may extend the mask or only shrink it),
**brighter inside**, **contrast**, **measure**. Reach, depth, grow and brighter inside differ per
mask; contrast (0.03–0.08) and measure (colour) were fixed in all of this.

## Results

Each image has one row per method, labelled, and four panels per row:
- the original: the photo as Auto sets it, with the region's own edits cleared;
- the same with only the region at **−2 EV**, which is the test: anywhere the darkening spills
  onto what's in front (a dark rim, a halo, ghosts) is the mask's fault;
- the original with the mask laid over it in red (55% where the mask is full);
- the mask.

The original panel is the same in every row.

Row 1 is always the unrefined mask. Crops are 2×, nearest-neighbour. "(now)" marks what the
renderer does on this branch.

The numbers are the probe's mask differences: mean absolute difference over the whole frame, and
the share of pixels more than 0.1 apart.

### Sky: the blue-haired portrait (`~/Downloads/9228767335.raf`)

Out-of-focus leaves against a pale blue sky. Shade 0.50, sun 0.34, so Edge blend runs and may
grow. Crops are the spots used when `SkyRange` was made.

- `portrait-branches.jpg`, `portrait-treetop.jpg`.
- Unrefined, the mask is blocky at the model's grid. Snap places the edge on the tree but leaves
  the blurred leaves half in the sky, so the sky edit darkens them. Edge blend takes them out.
- Colour vs luma: mean 0.0014, 0.31% over 0.1. Colour takes the leaf clusters out a little
  more fully.

### Sky: snowy peaks, DSCF0176 (`samples/edits/DSCF0176.RAF`)

Sun 0.89, snow 0.85, so the mask only shrinks. Row 5 is the distance measure.

- `snow-peaks.jpg`.
- The snowfields by the peaks are already half in the mask after snap. The guided filter can't
  separate white snow from the white cloud next to it.
- Luma and colour Edge blend barely change that (colour vs `SkyRange`: mean 0.0003). The snow
  isn't on the line between the sides they compare (blue sky inside, dark forest outside), so it
  reads as sky.
- **Distance** takes the snow down, but it takes the clouds down just as much: white cloud and
  white snow are the same colour, and only one is sky. Dropped.
- Also checked on DSCF0203 (snow and skiers; sun 0.94, snow 0.73): colour vs `SkyRange` mean
  0.0013.

### Sky: trees on the horizon, DSCF1945 (`samples/edits/DSCF1945.RAF`)

Overcast 0.67, sun 0.21, shade 0.11.

- `horizon-trees.jpg`, `horizon-trees-near.jpg`.
- Snap alone leaves the sky between and beside the trees partly unmasked. The sky edit then
  misses it, and a light halo shows near the horizon by the trunks. It also leaves the fine
  branches half in the sky. Edge blend fixes both.
- Luma and colour are alike: vs snap, mean 0.0020 and 0.0019, and 0.62% and 0.58% over 0.1.
- **Growing puts speckles on pale stones and grass just below the horizon**, in both measures.
  They're close enough to the sky in brightness and colour to count as partly sky. It barely
  shows at −1 EV. Not fixed. Possible fixes: grow only where the grown pixel connects to sure
  sky, or a shorter reach for growing than for shrinking.

### Sky: the climbing net, DSCF1700 (`samples/DSCF1700.RAF`)

Dark ropes and yellow bars against a blue sky with thin cloud. Sun 0.77.

- `climbing-net.jpg`, `climbing-net-top.jpg`.
- Near the edge of the sky (the boy, the pole), Edge blend takes the ropes partly out: vs snap,
  mean 0.0284, 7.98% over 0.1, the same for luma and colour.
- **Ropes well inside the sky stay fully in the mask**, whatever the method (`climbing-net-top`),
  so the sky edit darkens them. The model's map calls that whole area sky, snap can't place an
  edge for something this thin, and Edge blend stops at `depth × reach` from the mask's edge.
  Taking out thin things deep inside a region needs a different kind of refinement, such as a
  luminance or colour key over the whole region rather than at its edge.

**Tried and parked: a deeper Edge blend for the sky.** At depth 30 (the share decides almost
everywhere in the sky; brighter inside on), compared with depth 3 on seven sky photos:

| Photo | Over 0.1 | What depth 30 does |
| --- | --- | --- |
| DSCF1700 | 13.71% | Ropes and clasps come out with hard edges |
| Portrait | 0.30% | A power line and a street lamp come out |
| DSCF0240 | 0.17% | About neutral |
| DSCF1945 | 0.82% | The grey bases of the clouds partly leave the sky |
| DSCF1737 | 0.79% | Clouds by the rock partly leave the sky |
| DSCF0203 | 0.97% | Clouds by the snowy ridge partly leave the sky |
| DSCF0176 | 7.90% | The clouds and the pale sky over the mountains largely leave the sky: light halos at −2 EV |

Deep inside the sky there's no foreground near, so the "outside" side is the wide (12%)
average of distant foreground. Where that's dark, the share reads "darker than the sky isn't
sky", which is right for ropes and wires. Where it's pale (snow, sandstone), it reads "like the
pale land isn't sky", and white cloud is like the land.

An untested variant: deep inside, compare against the existing fallback (0.4 × the inside's
colour) instead of the distant foreground, so the rule there is "clearly darker than the sky".
Clouds are brighter and would stay. Grey cloud bases would still lose part of their share
(about a quarter, by hand). Parked: thin structures deep in a sky are a narrow case next to
edge traces on every mask.

### Sky: the badlands, DSCF1737 (`samples/edits/DSCF1737.RAF`)

Pale sandstone peaks against a deep blue sky with white clouds. Sun 0.87. Row 4 is colour without
the brightness check.

- `badlands-peak.jpg`, `badlands-clouds.jpg`.
- Here the foreground is brighter than the sky.
  - **Luma (as `SkyRange`) does nothing.** Its signed contrast is negative.
  - **Colour without the check acts, and harms** (vs luma: mean 0.0046, 1.56% over 0.1). It
    takes the darkened tip of the peak out of the sky, which is right. But it also marks the
    rock's bluish shadows as partly sky (a mottled mask on the rock face), and pulls clouds by
    the rock partly out of the sky, since pale cloud and pale rock are alike in colour.
  - **Colour with the check behaves like luma** (vs luma: mean 0.0016, 0.58% over 0.1): no
    mottling, clouds left in.
- The tip of the peak stays in the sky mask, from snap. It's a real fault that no setting here
  fixes.

### Sky: the lake at dusk, DSCF0240 (`samples/edits/DSCF0240.RAF`)

Hazy mountains over a still lake. Dusk 0.93.

- `lake-ridge.jpg`.
- Snap leaves a light band between the mask and the ridge. Edge blend closes it, and blends the
  hazy upper face of the mountain partly into the sky. That's reasonable for distant haze, which
  is part sky light.
- Luma and colour alike (vs snap: mean 0.0037, 1.15% and 1.10% over 0.1).
- **Water mask:** Edge blend changed nothing (mean 0.0001). The lake mirrors the mountains and
  sky, so inside and outside are the same colours and it fades out, as it should.

### Windows: DSCF3806 (the boy with the ice cream)

A room lit warm and two windows onto a bright autumn view. Auto pulls the windows down about
2 EV and balances them toward daylight.

- `window-corner.jpg`, `window-interior.jpg`. Rows:
  1. unrefined;
  2. Edge snap;
  3. + `WindowMask`, as before Edge blend;
  4. + Edge blend, colour, shrink, depth 0.5 (now);
  5. + Edge blend, colour, grow, depth 3.
- `WindowMask` widens the bright panes over their out-of-focus rim at full strength. A view
  pulled down 2 EV then takes the rim's share of the wall with it: a dull lavender band inside
  the frame (row 3). Edge blend sets the rim to its share, and the band goes (row 4).
- **Depth has to be shallow for windows.** At depth 3 (the sky's), dark things seen through the
  glass (branches, a trunk) are taken out of the mask as if they were the room, and show as
  ghost outlines inside the window. At 0.5 they stay in.
- **Growing at depth 3 also tints the wall beside the frame** (row 5).

### Windows: the train car, DSCF3478 (`samples/DSCF3478.RAF`)

The photo `WindowMask` was tuned on: narrow panes, a white cap beside one.

- `train-pane.jpg`. Rows as above, with row 5 growing at depth 0.5.
- Snap alone loses the narrow pane. `WindowMask`'s "bright pixels where the model leans window"
  rule finds it, and is still needed.
- **Growing takes in the white cap** (row 5), which is as pale as the view through the pane.
  Shrinking leaves it out and trims the pane's rim (row 4).

### Windows: the piano room, DSCF2428 (`samples/DSCF2428.RAF`)

Large arched windows in pale walls. Indoor 0.96. **The scene model finds no Windows region**, so
there's nothing to refine. A test photo for the model or for a drawn mask, not for refinement.

### Animals: the dogs, DSCF2828 (`samples/edits/DSCF2828.RAF`)

Two dogs and a couple by a lake.

- `dogs-animals.jpg`. Rows: unrefined; snap; + Edge blend, shrink, depth 0.5; + Edge blend,
  grow, depth 3.
- The Animals mask, unrefined or snapped, covers only a blob on one dog's chest, not either dog
  as a whole. Edge blend changes it a little (shrink: mean 0.0006; grow: 0.0036), but can't make
  it a dog mask. The scene model's map is too coarse for animals. A per-instance mask (Vision's
  foreground instances, as the Subject mask uses) would be the starting point.

### Numbers on the samples

- **Auto:** its values on the 41 samples (`AutoSheetTests`) are unchanged by the switch to colour
  Edge blend.
- **Regions:** on 33 edits, error per photo 43.4 before and after (`RegionTests`).
- **The brightness check** leaves the portrait, DSCF1945 and both window photos exactly as
  colour without it (mean 0.0000).
- **Cost** was not measured. Edge blend does the same work as `SkyRange` at 512 px, with colour
  sums in place of luma sums (one more blurred image per side and scale), so it should cost
  about the same. Windows now runs it too.

## Part 2: one edge refinement for every mask

Edge blend's settings had to differ per mask, and Vision's masks (Person, Subject) had no edge
refinement at all. The goal here: one method for any mask, its behaviour set by the photo at each
edge (sharp where the photo is sharp, a gradient where it's blurred), not by the mask's type.

### What was tried

| Method | What it does | Outcome |
| --- | --- | --- |
| **Decontaminated edits** (`EdgeBlend.decontaminated`) | Splits each edge pixel's light into the region's part and the outside's (the sides' local colours scaled alike), edits the region's part only, adds them back. Only where the pixel is a trusted blend (near the line between the sides' colours, the region on its side); the renderer's own result elsewhere | Window rim 0.27 → 0.07, lake 0.11 → 0.05. Worse on the badlands (sky darker than its rock) and DSCF0003's hair (missed edit 2% → 14%). Full size about 3× the render time. **Parked** |
| **Edge matte** (`EdgeBlend.matte`) | The share of the region in linear light, measured from the sides' colours within a reach of the edge; may grow and shrink | Brings hair strands into the Person mask (0.76 → 0.49). Worse than Edge blend on Sky and Windows: a linear-light share under a stops blend, a reach too short for a wide blur |
| **Guided matting** (`GuidedMatte.refine`) | Classical matting on a trimap: the mask's edge widened into an unsure band; in it, the mask fitted in each window as a linear function of the picture's colour (He et al.'s guided filter, fast version), applied at full size | Rims gone almost everywhere, but the soft edge spreads the edit onto neighbours (spill 20–38% on leaves, the net, the badlands). The best setting differed by photo |
| **Adaptive guided matting** (`refineAdaptive`) | Windows of radius 8, 16 and 32 blended per pixel by how well each explains the mask; eps scaled per window by its colour contrast (the weighted guided filter) | Less spill than fixed, more rim; rarely beat Edge blend. Kept in the code, not pursued |
| **Gated guided matting** (`GuidedMatte.Settings.gate`) | Guided matting, then held to each trusted pixel's colour share (the tighter, the more it's trusted); grows past the mask only near it and on a stricter test; untouched deep inside | The one kept. Below |

### Gated guided matting

1. The trimap: the mask's edge widened both ways by `band` (3% of the long edge) is unsure.
2. Guided matting in the band, on linear light, window radius 32 at 1536 px, eps 1e-3.
3. The gate (`gtGate`), per pixel, against the region's and the outside's local colours in linear
   light (`EdgeBlend.sides`, as Edge blend's):
   - its colour share, and how far it's trusted (near the line between the two colours; the two
     apart in brightness, the region on its side: brighter for Sky and Windows, either for the
     rest);
   - the fit is held within 1 − trust of that share;
   - it grows past the mask only within `growReach` (0.6% of the long edge) and on a stricter
     test (the pixel within 5–15% of the line, not 10–30%): stray hair yes, a street lamp in the
     bokeh behind it no;
   - deeper inside the mask than `protectDepth` (1% of the long edge) the mask stands, so a
     child's skin that's like the snow behind isn't taken out. By distance, not by the mask's
     value: Vision's masks are 1 right up to their edge, so protecting by value protected the whole
     edge and undid the gain.
4. Scene masks have the person taken out again after it (it may grow onto them).

### How it was measured

Two scores per method and photo, at about 1500 px, with the region at −2 EV:

- **Trace:** rims and halos the edit adds along the edge band: each pixel's fall below (or rise
  above) both its nearby inside and outside, less the same in the original. Luma 0–100.
- **Missed edit / spill:** near the edge, pixels like the region's local colour should become the
  whole frame at −2 EV, and pixels like the outside's should stay: how much of the way the former
  fell short (missed) and the latter moved (spill), judged against one reference mask for every
  method. Trace alone was fooled by soft masks (a broad undarkened patch has no rim).

Spill is noisy where the outside is busy (the train car, the net, the station): compare methods
on one photo, not photos with each other.

### Results on the linearly blended masks

trace · missed % · spill % (lower is better):

| Photo | Mask | Today | Unprotected | Protected by value | **Final (distance-protected)** |
| --- | --- | --- | --- | --- | --- |
| Portrait | Person | 0.77 · 2.1 · 3.2 | 0.11 · 4.6 · 9.3 | 0.63 · 2.2 · 6.1 | **0.36 · 4.4 · 6.0** |
| DSCF0003 | Person | 0.11 · 2.2 · 4.9 | 0.02 · 3.9 · 12.4 | 0.11 · 2.2 · 9.4 | **0.05 · 3.9 · 9.4** |
| DSCF9535 (child in snow) | Person | 0.49 · 2.4 · 4.5 | 0.11 · 3.7 · 9.4 | 0.41 · 2.3 · 7.7 | **0.26 · 3.9 · 7.5** |
| Portrait | Subject | 0.63 · 1.1 · 7.2 | 0.10 · 2.9 · 10.6 | 0.48 · 1.0 · 8.3 | **0.32 · 2.7 · 8.0** |
| DSCF2828 (dogs) | Subject | 1.07 · 2.5 · 10.6 | 0.11 · 4.0 · 16.3 | 0.78 · 2.5 · 12.5 | **0.35 · 3.9 · 12.1** |
| DSCF2065 (reeds) | Greenery | 0.07 · 5.8 · 7.2 | 0.04 · 3.1 · 16.9 | 0.06 · 4.5 · 10.4 | **0.02 · 4.8 · 10.3** |
| DSCF1945 (horizon) | Greenery | 0.02 · 9.4 · 3.1 | 0.01 · 1.8 · 4.5 | 0.05 · 3.5 · 4.6 | **0.04 · 3.6 · 4.6** |
| DSCF4887 (pool) | Water | 0.95 · 8.1 · 2.9 | 0.35 · 9.5 · 6.6 | 1.40 · 8.4 · 3.6 | **0.93 · 11.5 · 3.5** |
| DSCF0240 (lake) | Water | 0.13 · 17.2 · 17.6 | 0.01 · 22.0 · 17.7 | 0.12 · 20.5 · 17.3 | **0.07 · 25.0 · 17.5** |
| DSCF0272 (station) | Buildings | 0.00 · 21.0 · 51.9 | 0.13 · 22.9 · 50.3 | 0.00 · 23.0 · 49.7 | **0.00 · 25.2 · 47.2** |

"Unprotected" is the gate without growth limits or protection: the most rim taken out, but holes
in the child's face and the reeds' Greenery mask on the girl's arm. The final one keeps faces
whole and the street lamp out, at a third to a half of today's rims on Person, Subject and the
reeds, for 1–2 points more missed edit and 1–4 more spill. Water is about even with today.

### Sky and Windows

Their edits blend in stops (`MaskRegion.deepExposure`, `EditSettings.blendsInStops`), so a −2 or
−3 EV pull leaves no bright rim where the mask fades. A share measured in linear light, which
matting gives, under-applies a stops blend at the edge: gated matting alone missed 23% of the
window's edit near the frame. With decontamination (a linear apply) it led on most sky and window
photos, but decontamination is parked. So Sky and Windows stay on Edge blend + colour. The way to
bring them in: convert the linear share to the strength that gives the same result in stops.

### What no edge refinement fixes

- The scene model's 96×64 map labelling a strip as sure water where thin reeds stand in front of it
  (DSCF2065): the colour fit only decides where the model is unsure, and growth is held near the
  mask. Model resolution, or a manual refinement.
- Snow next to cloud; thin structures deep inside a region (partly helped by matting); a window the
  model doesn't find (DSCF2428); the Animals mask (too coarse to refine).

### Cost (Mac, the portrait, one mask)

| | Preview 2048 px: mask / render with it | Full 6240 px: mask / render with it |
| --- | --- | --- |
| Vision's mask as it is | 0.06 s / 0.03 s | 0.09 s / 0.13 s |
| Gated matting | 0.14–0.26 s / 0.08–0.09 s | 0.88 s / 0.47–0.50 s |
| Edge blend + decontaminated (Sky) | 0.10 s / 0.09 s | 3.7 s / 4.2 s |

Not measured on the phone. Five gated masks at full size would be about 7 s on the Mac; 3–5× that
is likely on the phone, over the owner's 30-second cap for a high-quality pass unless the masks
are baked (M4) and the work is limited to the trimap's unsure band (a few percent of the frame).

### Comparison pages

Local HTML pages, one tab per photo, a score table and one row per method per crop (original,
region −2 EV, mask over the original in red, mask), in `~/code/fuji-drop/build/` (not in git):

- `mask-refinement/`: Edge blend, decontamination, Edge matte, guided matting A/B/C;
- `mask-refinement-adaptive/`, `mask-refinement-gated/`, `mask-refinement-round4/`: the rounds on
  Sky, Windows and Person;
- `mask-refinement-linear/`, `-linear2/`, `-linear3/`: the linearly blended masks, unprotected,
  protected by value, and the final distance-protected one.

## Settings the renderer uses now (`EdgeBlend.settings`)

| Region | reach | depth | grow | brighter inside | measure | When |
| --- | --- | --- | --- | --- | --- | --- |
| Sky | 0.006 | 3 | yes; no with snow | yes | colour | sun, overcast, shade and dusk together over 0.5 (`SkyRange.mode`) |
| Windows | 0.006 | 0.5 | no | yes | colour | always (after `WindowMask`) |
| Others | | | | | | not refined (gated matting is probe-only) |

Contrast is 0.03–0.08 for both.

## For M4

These are proposals, not decided.

- **One edge refinement for linearly blended masks: gated guided matting on a trimap** (part 2),
  with band, window radius, eps, grow reach and protect depth as its settings, and the region's
  side as a per-region default. Sky and Windows keep Edge blend until the linear share is
  converted for stops blending.
- **The trimap as a shared structure** (owner's idea for storage): sure inside, sure outside and an
  unsure band. Matting, decontamination and full-size upsampling only need the band, so it's also
  the main lever on cost. For storage, note that a blurred edge's share is fractional but changes
  slowly (low resolution keeps it), while hair and sharp edges change within a pixel (they need
  full resolution).
- **Decontaminated edits: a future idea.** It's an apply step, not a refinement. Open: DSCF0003's
  hair loses its edit with it, and its local colour maps must be computed once (they're re-read
  from the light on every render now, which is what made the first version 100 s at full size).

- **Two auto refinement styles**, each with two or three settings:
  - **Edge snap**: radius, sensitivity (eps), trust (steepness).
  - **Edge blend**: reach, depth, grow; brighter inside as a per-region default rather than a
    slider.

  They map onto the plan's `Refinement.edges(radius:strength:)` and a new
  `edgeBlend(reach:depth:grow:)`. Both read the reference decode, as the plan requires.
- **Per-region defaults belong with the auto mask**, as starting values written into the
  layer's refinements, so they stay with the edit (goal 6). From this work:
  - Sky: deep, growing (shrinking with snow), brighter inside.
  - Windows: shallow, shrinking, brighter inside.
  - Water: no effect seen.
  - Animals: not useful until the mask itself is.
  - In general:
    - a region whose inside is one material (sky, water) wants a deep depth;
    - a region whose inside can be any colour (windows, and likely greenery, buildings) wants a
      shallow one;
    - grow is only safe where nothing beside the region looks like it;
    - brighter inside suits regions that are a light source or lit backdrop (sky, windows).
- **The light gate.** `SkyRange.mode` also gates the Sky's Edge blend by light (sun, overcast,
  shade, dusk). With brighter inside on, Edge blend already does nothing where the sky isn't the
  brighter side, so the gate may be redundant. Not tested: golden-hour, indoor and night photos
  with sky. Keep it until that's checked.
- **Gaps that need something other than edge refinement:**
  - snow vs cloud (DSCF0176);
  - thin structures deep inside a region (DSCF1700's ropes): a whole-region luminance or colour
    key;
  - foreground the colour fit put in the sky (DSCF1737's peak tip);
  - masks the model barely finds (DSCF2828's dogs, DSCF2428's windows).

  The plan's manual luminance and colour refinements, or a brush, cover the first three.
- **The probe.** `EdgeBlend.probe` (a per-region override of the method) and
  `EdgeBlendProbeTests` exist for this research. The probe needs the override to swap methods
  inside the renderer; a resolver that takes a layer's refinements as input won't need it.

## Re-running the comparisons

```sh
cd Packages/FujiDropKit
FUJIDROP_TEST_RAF=<photo> FUJIDROP_TEST_OUT=<folder> \
  FUJIDROP_EDGE_REGION=sky|windows|<any MaskRegion raw value> \
  FUJIDROP_EDGE_METHODS="unsnapped;none;current;colour:0.006:grow:3:0.03:0.08:brighter" \
  FUJIDROP_TEST_CROPS="x,y,side;…" \
  swift test -c release -Xswiftc -enable-testing --filter EdgeBlendProbeTests
```

Method specs (a `+clean` suffix adds decontaminated edits):
- `unsnapped`: no refinement;
- `none`: Edge snap alone;
- `rule`: snap and the region's own rule (`WindowMask`), without Edge blend;
- `current`: the renderer as it is;
- `measure:reach:grow|shrink:depth:low:high[:brighter]`: Edge blend with those settings;
- `matte:reach`: Edge matte;
- `gm:band:radius:eps:lin|enc`: guided matting; `gma:band:eps:lin|enc`: adaptive;
- `gmg:band:radius:eps`: gated guided matting (the final one is `gmg:0.03:32:1e-3`).

`FUJIDROP_TEST_NOWHOLE=1` skips the whole-frame grid (it renders every method at full size);
`FUJIDROP_TEST_MASKS=1` writes each method's mask. Each method prints `EDGEPROBE trace` and
`EDGEPROBE uneven` (missed, spill). `RefinementTimingProbeTests` times a method's mask and render
at preview and full size. Person and Subject crops: the portrait `0.45,0.14,500;0.55,0.2,600`,
DSCF0003 `0.2,0.3,600;0.3,0.12,600`, DSCF9535 `0.45,0.4,600;0.45,0.8,600`, DSCF2828
`0.62,0.45,700;0.35,0.35,700`; Greenery DSCF2065 `0.3,0.1,800;0.75,0.4,700`; Water DSCF4887
`0.5,0.55,900;0.2,0.45,700`, DSCF0240 `0.2,0.42,700;0.5,0.5,800`; Buildings DSCF0272
`0.15,0.3,800;0.6,0.15,800`.

Crops are "x,y,side": the centre from the top left (0…1), the side in pixels.

| Photo | Region | Crops |
| --- | --- | --- |
| Portrait (`~/Downloads/9228767335.raf`) | sky | `0.06,0.08,320;0.11,0.24,320;0.885,0.12,320;0.92,0.27,320;0.72,0.2,320` |
| DSCF0176 | sky | `0.2,0.37,500;0.85,0.33,500` |
| DSCF0203 | sky | `0.87,0.22,500;0.4,0.33,500` |
| DSCF1945 | sky | `0.6,0.72,700;0.48,0.74,450` |
| DSCF1700 | sky | `0.2,0.2,500;0.5,0.08,450` |
| DSCF1737 | sky | `0.22,0.08,600;0.36,0.24,600` |
| DSCF0240 | sky, water | `0.85,0.1,600` (water: `0.5,0.5,700`) |
| DSCF3806 | windows | `0.76,0.31,360;0.13,0.14,420;0.87,0.17,1000` |
| DSCF3478 | windows | `0.25,0.15,1100` |
| DSCF2828 | animals | `0.6,0.6,900` |

`DSCF3806.RAF` isn't in `samples/`: it's at the repo root of `~/code/fuji-drop`, untracked.
