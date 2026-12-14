# Spike: sky and landscape masks

Started Nov 29, 2026. Question: can the phone make **sky, vegetation, water, terrain, building,
ground and person** masks for Fuji previews, at quality and speed good enough for editing?

Vision has no public sky segmentation, so this spike uses a Core ML model.

## Model

- **SegFormer-B0** trained on ADE20K (`nvidia/segformer-b0-finetuned-ade-512-512`), 3.75 M params.
  Its 150 classes include sky, tree, grass, water, sea, river, lake, mountain, rock, sand, building
  and road.
- Wrapped so it outputs **7 soft masks** (probabilities summed over each group's ADE20K classes,
  see `tools/scene-segmentation/scene_model.py`). Anything outside a group is "everything else".
- Core ML: **7.5 MB** fp16 ML program, iOS 18+, as a **multifunction** package: `landscape`
  (768×512), `portrait` (512×768) and `square` (512×512) functions sharing one set of weights.
  Output is `[1, 7, H/4, W/4]` float32, so 192×128 for a 3:2 photo.
- Rebuild: `tools/scene-segmentation/convert.py` (runs on Linux or macOS; see its docstring).
  SegFormer's decode head resizes by target size; the script resizes by integer scale instead
  (identical output), and uses eager attention.
- **Don't use enumerated input shapes.** A single model with enumerated 768×512 / 512×768 /
  512×512 inputs converted fine but **crashed Core ML on load** (SIGBUS/SIGSEGV, macOS 26, CPU and
  all units, fp16 and fp32, image or tensor input). Fixed-shape models load fine, hence the
  multifunction package. `probe.py --variants` reproduced this (removed Dec 1; see git history); the
  "Scene model probe" CI workflow runs the probe whenever `tools/scene-segmentation` changes.
- **License caveat:** the SegFormer weights are under NVIDIA's Source Code License, which is
  **non-commercial only**. That's fine for a personal app. Before shipping commercially, swap in a
  permissively licensed ADE20K model (e.g. EfficientViT-Seg, Apache-2.0). `SceneSegmenter` reads
  the group list from model metadata, so the swap only touches the converter.

## Code

- `LightsmithKit/Segmentation/SceneSegmenter.swift`: loads the model (Xcode precompiles it; under
  `swift test` it compiles the `.mlpackage` once and caches it), picks the function by aspect,
  loading portrait/square only when first needed, runs the model and returns `SceneMasks`.
  `SceneMasks` gives per-group coverage, the raw low-res mask, a bilinear upscale, and
  `refinedMask(_:guide:)`, which upsamples with `CIEdgePreserveUpsampleFilter` guided by the photo.
- Tests (`SceneSegmenterTests`, run by CI on macOS): Core ML output vs PyTorch reference on a
  fixture photo (coverage within 2 points, ≥ 97% of cells with the same dominant group), a check
  that the refined mask is sky at the top and not at the bottom, portrait/square grid sizes, and
  timings.
- Editor (first version): the **Masks** tab (was People) had targets **People, Sky, Greenery, Water**. In the
  kit every target is made of `MaskRegion`s (sky, greenery, water, person, skin), each with
  `MaskAdjustments` (`EditSettings[region]`; people and skin map onto the existing People keys,
  and scene regions are new in settings version 3). `EditMasks` measures Vision's people and the
  scene model from one fixed decode, side by side, and `EditRenderer.maskAdjust` applies every
  region in one loop. Each scene region has **Vision's person mask subtracted**, so sky edits
  don't touch someone standing against the sky. Show Mask tints the selected target. Each
  photo's measurement goes to Settings › Log as "Edit …: masks in … s".

## Quality (desktop run on 300 Unsplash photos, PyTorch)

Overlays: photo | sky (bilinear) | sky (guided-filter refined) | all groups
(blue sky, green vegetation, dark blue water, brown terrain, red building, grey ground, yellow person).

![Samples 1](images/scene-masks-1.jpg)
![Samples 2](images/scene-masks-2.jpg)

**Good:**
- Sky is reliable on clear, cloudy, overcast, sunset, black-and-white and even night (Milky Way)
  photos. Clouds count as sky. Horizons over sea and hills are tight.
- Large regions (sea, hills, fields, forest) are labelled sensibly for landscape edits.

**Weak:**
- **Edges are soft.** At 1/4 resolution, a 1920 px preview gets a 192×128 mask. Tree lines and
  hair-thin things (wires, fence wire, masts) blur. Guided refinement clearly helps (below) but
  doesn't recover single-pixel wires.
- **Glare and haze:** a bright sun blob in a hazy sky was partly labelled "building"; fog over a
  field was partly labelled water and terrain. Expect to combine with a luminance range (e.g.
  "sky AND bright") rather than trusting the mask alone.
- Small or ambiguous classes are noisy (rocks vs terrain vs ground, a haybale as vegetation). The
  sky / not-sky split is far more dependable than the finer groups.

Edges, zoomed (photo | bilinear | guided r=8 | guided r=16, tighter):

![Edges](images/scene-masks-edges.jpg)

## Core ML results (CI, macOS 26 VM on Apple silicon)

| Check | Result |
| --- | --- |
| Core ML vs PyTorch, landscape (fixture photo) | **99.93%** of cells same dominant group; sky coverage 0.405 vs 0.404 |
| Portrait / square functions | Load and run; grids 128×192 and 128×128 |
| Load time (cached compile) | 0.1 s CPU only, 0.4 s all units |
| Inference, 768×512 | ~95–160 ms on the CI VM (CPU; the VM has no Neural Engine) |

The CI VM says nothing about the iPhone's Neural Engine, which should be much faster.

## Still to measure on the phone

1. **Speed** on the iPhone 16: model ms for 768×512 (Neural Engine), first-launch load, and the
   render cost of a sky edit. Open the editor's Masks tab; Settings › Log shows the timings.
2. **Edge quality of `CIEdgePreserveUpsampleFilter`** vs the guided filter above, on X-T1
   previews. Tune `spatialSigma` / `lumaSigma`.
3. Whether a **768-short-side input** (more detail, ~2.25× cost) is worth adding as a function.

## Update, Nov 30: more masks

- The model's groups were regrouped (no retraining, `tools/scene-segmentation/scene_model.py`):
  **terrain** became **mountain** (ADE20K mountain and hill only), and earth, rock, sand, dirt
  track and land joined **ground** (natural and made ground together). The groups are now sky,
  vegetation, water, mountain, building, ground and person.
- Masks tab chips: **People, Subject, Background, Sky, Mountains, Greenery, Water, Buildings,
  Ground**, and only those found in the photo (or already adjusted). Subject and Background
  come from Vision's foreground instance mask (`SubjectMask`), the background its inverse.
- People is one compound mask: the person's light, skin tone, and Face Enhance (Smooth Skin,
  Eyes, Teeth, Lips; teeth and lips were one slider).
- Each mask has the sliders that suit it (`MaskRegion.sliders`), adding **Dehaze** (sky,
  mountains, water, buildings, background) and **Clarity** (mountains, greenery, buildings,
  ground, subject, background; negative softens). Settings version 10.
- Mountains are offered only with sky in the picture (≥ 1%): on sample portraits the model
  read blurred autumn trees (bokeh) as mountains. Scene groups under 1% coverage are ignored.

## Update, Dec 1: EfficientViT-Seg B2, and five more masks

- **The model is now EfficientViT-Seg B2** (ADE20K, MIT Han Lab), Apache-2.0 code and weights,
  so the licence caveat above no longer applies. Credited in Settings › Acknowledgements with
  the licence shipped (`Resources/EFFICIENTVIT_LICENSE.txt`). The model code is vendored in
  `tools/scene-segmentation/efficientvit` (model files only); the weights download from Hugging
  Face (`han-cai/efficientvit-seg`).
- Conversion needed three changes (`scene_model.py`, `convert.py`):
  - `torch.export` instead of tracing (the model reads tensor shapes at run time);
  - the head's bicubic upsamples are bilinear (Core ML has none; about 1% of cells change);
  - linear attention scales k by 64/tokens (unscaled, fp16 overflowed at 1152 px) and uses
    eps 1e-4 instead of 1e-15. Where ReLU zeroes a token's query the attention is 0/0, and
    1e-15 is 0 in fp16: the first build ran on the Mac but returned NaN for every photo on the
    iPhone (no scene masks at all). 99.98% of cells keep their group. `SceneSegmenter` now
    throws on NaN, and the Masks tool says when the scene masks failed.
- Same three functions and sizes. **30 MB** (was 7.5 MB). Output is 1/8 of the input, so a
  **96×64** grid for 3:2 (was 192×128); B2 places boundaries better, so edges are no worse after
  the guided upsample. Mac (M2 Max): 21 ms on all units, 83 ms CPU only. Parity with PyTorch:
  99.0% of cells.
- **Groups (12):** sky, vegetation, flower, water, mountain, building, wall, window, ground,
  vehicle, animal, person. Flowers left vegetation and walls left building.
- **New masks:** Flowers, Walls, Windows (Exposure down on the light before the stock brings
  back a bright view outside; also Dehaze), Vehicles, Animals. Settings version 11.
- A group now also needs **0.5% of the picture with probability over 0.5**: the model's vague
  guesses (a dark stage backdrop as 4% sky, bokeh as 3% buildings) no longer show chips.
- On the nine samples: the stage's false sky and the boardwalk railing as greenery are gone;
  portrait bokeh is now read as **wall** (DSCF2977, 41%), so a Walls chip appears there.
- **Not on the Neural Engine.** On the iPhone 16 (A18) the Neural Engine runs B2 wrongly: for
  DSCF3621 it gave sky 1%, vehicles 2%, water 6% where the CPU, the GPU and the Mac's Neural
  Engine (same input, pulled from the phone) give sky 35%, vehicles 12%, water 0%. The app runs
  the scene model on CPU and GPU (`SceneSegmenter.shared`). iPhone 16 timings: GPU 36 ms a
  photo, loaded in 0.25 s; CPU 54 ms / 0.49 s; Neural Engine 24 ms / 1.9 s (wrong).
- **Debugging on the phone:** launch with `DEVICECTL_CHILD_OS_ACTIVITY_DT_MODE=enable xcrun
  devicectl device process launch --console …` to stream the app's log. In a debug build,
  `DEVICECTL_CHILD_LIGHTSMITH_SCENE_PROBE=1` saves the scene model's input to
  `Documents/scene-input.png` on the next mask measurement and logs each compute unit's
  coverage and timing; `=saved` re-runs that probe at launch on the saved picture.

## Update, Dec 1 (later): 1152×768 input and colour-guided edges

- **Input 1152×768** (portrait 768×1152, square 768×768): a 144×96 grid for 3:2. iPhone 16 GPU:
  84 ms a photo (was 36 ms at 768×512); CPU 132–144 ms. The GPU's first load after an install
  compiles for about 20 s, then takes 10 ms: `SceneSegmenter.warmUp()` loads every function in
  the background at launch. fp16 stays safe at this size (no NaN, 99.4–99.97% agreement).
- **Colour-guided upsampling** (`GuidedMask`), for the scene masks. `CIEdgePreserveUpsampleFilter`
  follows luminance only, so a red car on dark asphalt kept a 30–40 px glow. Now: edge-preserve
  to 8 px a grid cell; steepen the probabilities ×4 around 0.5 (a guided filter can't place an
  edge inside a window of one flat colour, so the soft band must be about a window wide); a
  colour guided filter (radius 8, eps 0.002 on sRGB-encoded colour) at that size; its
  coefficients enlarged and applied to the full picture; and the result bounded by the model,
  so colour only decides where the model is unsure (unbounded, red leaves dropped out of a
  green tree). Test: an edge of colour but equal brightness, 34 px wide before, 8 px after. The
  picture's part (working copy, window statistics) is built once per render and shared by
  every region (`MaskLayers.guided`).
- Look at a photo's masks: `LIGHTSMITH_MASK_DUMP=<dir> LIGHTSMITH_MASK_INPUT=<png> swift test
  --filter GuidedMaskTests` writes each found scene mask, luminance-only and guided.
- **Back to 768×512 input (same day).** On a lakeside portrait (DSCF2…, two people and two
  dogs), 1152×768 read the treeline as wall (greenery 32% → 13%, wall 5% → 23%), and the stage
  photo's false sky came back (3% → 7%); no sample got meaningfully better. B2 was trained on
  512 px ADE20K crops, so 768 px short side puts things off its scale. Averaging both scales
  only split the difference. The colour-guided edges keep the masks as sharp at the 96×64 grid.
  Still wrong on that photo at any scale: the blown-out lake reads as ground (sand), and the
  dogs merge into person (ADE20K rarely labels animals).
- **The model's input is the RAW as a finished photo** (`SceneModelInput`). The fixed decode
  is the film engine's linear light: no tone curve, and as exposed, so photos exposed a stop
  under on purpose reached the model dark and flat (median 0.22 encoded on the car photo). Now
  the model gets Core Image's default RAW look (tone curve, local tone mapping, standard range),
  metered from the RAW alone so the scene's log-average luminance is 0.12 linear (−1…+4 EV),
  decoded at 1024 px. Tones for each region's Contrast pivot still come from the fixed decode.
  Compared five inputs (as now; with a highlight shoulder; metered + shoulder; Apple's look;
  metered + Apple's look) on the nine samples and the lakeside portrait (DSCF2821, on the
  phone): clear scenes alike; metered + Apple's look best on ambiguous ones (DSCF2821: the
  whole treeline greenery, no mountain patches, animals 4% → 5%; DSCF2977: some bokeh read as
  greenery rather than mountains). Apple's look unmetered was the worst: 3 stops too dark.
