# Spike: removing objects (generative fill)

Dec 7, 2026. Question: can an open fill model remove an object from an X-T1 photo, on the phone,
well enough for editing, given a mask of the object?

The editor has no tap-to-select object masks yet (they're planned on Apple's 27-release object
mask API), so this spike uses hand-drawn stand-in masks and tests only the fill.

## Models

| | MI-GAN 512 | LaMa (Big-LaMa) 512 |
|---|---|---|
| Source | [Picsart-AI-Research/MI-GAN](https://github.com/Picsart-AI-Research/MI-GAN), Places2 weights | [advimman/lama](https://github.com/advimman/lama), IOPaint's TorchScript export |
| License | MIT, code and weights | Apache-2.0 |
| Core ML size (fp16) | 14 MB | 99 MB |
| Matches PyTorch on | GPU and Neural Engine (max 0.002–0.004 in the hole) | GPU (mean 0.0019) and CPU (0.0062, 5× slower on the Mac); the Neural Engine's output is wrong (mean 0.19) |
| iPhone 16, per 512 fill | 35 ms (Neural Engine) | 426 ms (GPU) |
| iPhone 16, first fill | 48 ms | 1.9 s |

Both were trained on Places2, whose terms of access are non-commercial research and education.
Conversion and timing details: `tools/migan/README.md`, `tools/lama/README.md`. Phone timings come
from a throwaway benchmark app (not in the repo), installed under X-T1 Spike's bundle ID because
Xcode had no account to provision a new one; Spike was reinstalled afterwards.

## Memory (iPhone 16)

The benchmark app alone, one model per launch: its physical footprint (`phys_footprint`, what iOS
counts against the app's limit), the peak so far (`ledger_phys_footprint_peak`), and what
`os_proc_available_memory` reported left. The app started at 2 MB with 3,374 MB available.

| MB | LaMa 512 (CPU + GPU) | MI-GAN 512 (All) |
|---|---|---|
| Model loaded | 66 | 42 |
| After the first fill | 306 (peak 386) | 161 |
| After 11 fills | 331 (peak 415) | 161 |
| Model released | 83 | 27 |
| Lowest available | 3,046 | 3,215 |

### Keepers' own memory (from separate editor memory diagnostics, same iPhone 16)

- The app's limit is about **3,376 MB**: in six matting runs, peak footprint plus the least memory
  left always added up to it (e.g. 2,803 + 573, 2,363 + 1,013). The benchmark's 3,374 MB available
  at start agrees.
- With a photo open in the editor, at rest:

  | State | Free | App using about |
  |---|---|---|
  | Just opened, masks already saved | 2.9–3.1 GB | 0.3–0.5 GB |
  | After zooming and dragging sliders | 2.2–2.5 GB | 0.9–1.2 GB |

  Core Image's caches build up while editing, so the higher figure is the one to plan for.
- Busier moments:
  - Making a photo's masks for the first time: free memory fell to 360 MB in one run; in that day's
    runs it usually stayed above 750 MB.
  - The bake, just before the Subject matte: about 2.1 GB used. The matte itself adds 0.25–0.47 GB.
- Headroom for another model call, as that thread put it: at rest, about 1 GB at peak (1.5 GB at
  most); while masks are being made or baked, under about 300–500 MB, or wait for the bake; never
  alongside the Subject matte (two model loads at once most likely caused a crash there).
- One iPhone 16 (8 GB) only; a 6 GB phone gets a lower limit. "Free" is what iOS reports the app
  can still use before it's killed.

Not measured: a 6 GB phone; memory for the remove step's full-resolution crop and composite.

## Pipeline

`tools/migan/removeprobe` (Swift, LightsmithKit) renders a RAF the way the app opens it
(`EditSettings.unedited`), at full resolution and at the 1500 px size the masks are measured on.
`tools/migan/remove.py` then:

1. draws the mask from `tools/migan/masks.json` (polygons in preview coordinates) at full resolution;
2. widens it by 6 px of a 512 fill, so the object's fringe is in the hole;
3. crops a square round it, the hole's longer side × 1.8, at least 512 px;
4. scales the crop to the model's size, fills it, scales the fill back;
5. composites at full resolution with a 2 px (at 512) feather; kept pixels are unchanged.

The model runs on this Mac with coremltools (CPU + GPU); the phone timings above are for the same
`.mlpackage`s.

## Results on three photos

Hand-drawn masks. Before/after at full resolution: `build/remove/DSCF*/compare-<model>.jpg`
(local only: `samples/` is kept out of git).

| Photo | Crop vs model | MI-GAN 512 | LaMa 512 |
|---|---|---|---|
| DSCF4887: sign on a wooden fence | 765 px, 1.5× | Boards continue; patch lighter and softer, a dark smear, a seam along its bottom | Boards, gaps and grain continue, no seam; one board slightly lighter |
| DSCF3213: sunglasses pushed up into curly hair | 999 px, 2.0× | Dark smooth blob with a shiny band | Plausible dark-grey hair, softer than the real curls, no individual curls |
| DSCF4489: large stump (~11 % of the frame), flames in front | 2926 px, 5.7× | Background partly right; orange-brown smear at the bottom | Tree trunk behind and grass continue; a stump-coloured patch remains round the flames; soft throughout |

- The face models' accessories mask didn't cover the sunglasses on her head (it found the boy's
  sunglasses on his face), so that mask was drawn by hand too. The first drawing missed the left
  lens edge and temple arm; the table is from the corrected one.
- On the stump, bright orange pixels (the flames) were left out of the hole (`keep_flames`), so the
  model filled round them. Bark seen through the flames' translucent edges stayed.

## Larger model sizes (LaMa 768, 1024)

Tried to reduce the upscaling softness on large holes. Same crops, same masks:

- At 1024 the fence boards wash out and the stump's background loses the tree trunk. PyTorch at full
  precision does the same.
- Core ML's error against PyTorch grows with size: mean 0.040 at 1024 on the sign crop (0.0019 at
  512), seen as a grid-like texture.
- 768 is not clearly better than 512 on any of the three.
- On the phone: 905 ms at 768, 1,819 ms at 1024.
- Compiling LaMa for the Neural Engine took 8 minutes at 768 (output NaN); with "All" compute units,
  Core ML chose it at 1024 on the Mac (3 minutes to load, 3.5 s a fill).

## Not tried

- Filling the flames with the stump and adding them back over the fill.
- Restoring detail in large fills (grain or texture from round the hole) after the 512 fill.
- A diffusion model (RORem, SDXL inpainting), e.g. on the Mac only.
- Real object masks from the planned object-mask API.
