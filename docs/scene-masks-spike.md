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
- Core ML: **7.4 MB** fp16 ML program, iOS 18+. Input is an RGB image of 768×512, 512×768 or
  512×512 (enumerated shapes). Output is `[1, 7, H/4, W/4]` float32, so 192×128 for a 3:2 photo.
- Rebuild: `tools/scene-segmentation/convert.py` (runs on Linux or macOS; see its docstring).
  Conversion needed one patch: SegFormer's decode head resizes by target size, which Core ML can't
  map with enumerated shapes; the script resizes by integer scale instead (identical output).
- **License caveat:** the SegFormer weights are under NVIDIA's Source Code License, which is
  **non-commercial only**. That's fine for a personal app. Before shipping commercially, swap in a
  permissively licensed ADE20K model (e.g. EfficientViT-Seg, Apache-2.0). `SceneSegmenter` reads
  the group list from model metadata, so the swap only touches the converter.

## Code

- `FujiDropKit/Segmentation/SceneSegmenter.swift`: compiles the bundled `.mlpackage` on first use
  (cached in Caches), picks the input shape by aspect, runs the model and returns `SceneMasks`.
  `SceneMasks` gives per-group coverage, the raw low-res mask, a bilinear upscale, and
  `refinedMask(_:guide:)`, which upsamples with `CIEdgePreserveUpsampleFilter` guided by the photo.
- Tests (`SceneSegmenterTests`, run by CI on macOS): Core ML output vs PyTorch reference on a
  fixture photo (coverage within 2 points, ≥ 97% of cells with the same dominant group), a check
  that the refined mask is sky at the top and not at the bottom, and CPU timings.
- App: the full-size preview sheet (tap a frame in a moment) has a **Masks** menu. Pick a group to
  tint it magenta, and pick **Refined edges** or **Raw (bilinear)** to compare. The caption shows
  coverage, model time and mask time. Every run also goes to Settings › Log as "Scene masks …".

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

## Still to measure on the phone

1. **Speed** on the iPhone 16 Neural Engine: model ms for 768×512, first-load compile time, and
   `CIEdgePreserveUpsampleFilter` ms at 1920×1280. (Desktop PyTorch CPU: ~0.5 s per photo, so
   the ANE should be well under 50 ms; to confirm.)
2. **Edge quality of `CIEdgePreserveUpsampleFilter`** vs the guided filter above, on X-T1
   previews. Tune `spatialSigma` / `lumaSigma`.
3. Whether a **768-short-side input** (more detail, ~2.25× cost) is worth adding as a shape.

## CI results

(filled in below once the macOS run reports parity and timings)
