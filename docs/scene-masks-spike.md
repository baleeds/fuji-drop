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
  multifunction package. `tools/scene-segmentation/probe.py --variants` reproduces this; the
  "Scene model probe" CI workflow runs the probe whenever `tools/scene-segmentation` changes.
- **License caveat:** the SegFormer weights are under NVIDIA's Source Code License, which is
  **non-commercial only**. That's fine for a personal app. Before shipping commercially, swap in a
  permissively licensed ADE20K model (e.g. EfficientViT-Seg, Apache-2.0). `SceneSegmenter` reads
  the group list from model metadata, so the swap only touches the converter.

## Code

- `FujiDropKit/Segmentation/SceneSegmenter.swift`: loads the model (Xcode precompiles it; under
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
