# LaMa (inpainting)

A Core ML conversion of Big-LaMa ([advimman/lama](https://github.com/advimman/lama)), a fill model
whose Fourier convolutions see the whole crop at once. It's a candidate for a remove tool, beside
`tools/migan`. Nothing in the apps uses it yet.

**License:** Apache-2.0 (the repo's licence; no separate weights licence). The TorchScript export
used here is IOPaint's (`Sanster/models` release `add_big_lama`). Trained on Places2, whose terms of
access are non-commercial research and education.

## Converting

```sh
python3.12 -m venv .venv && .venv/bin/pip install -r requirements.txt
mkdir -p .cache && curl -L -o .cache/big-lama.pt https://github.com/Sanster/models/releases/download/add_big_lama/big-lama.pt
.venv/bin/python convert.py .cache out 512
```

Writes `out/LaMa512.mlpackage` (fp16, iOS 17, 99 MB). Same I/O as MI-GAN's conversion (`image`
0…1, `mask` 1 = keep, `filled` composited), so `../migan/remove.py` runs either.

## Measured (Dec 7, M2 Max)

Against PyTorch, inside the hole of the DSCF4887 sign crop (fill values 0…1):

| Compute units | Mean | 99th percentile | Max | Median time |
|---|---|---|---|---|
| CPU + GPU | 0.0019 | 0.0084 | 0.025 | 134 ms |
| CPU only | 0.0062 | 0.025 | 0.056 | 674 ms |
| CPU + Neural Engine | 0.19 | 0.30 | 0.37 | 168 ms |

The Neural Engine's output is wrong: run it on the GPU.

### Larger sizes (768, 1024)

`convert.py .cache out 768` (or 1024) converts the same weights at that size. On the remove test
(`../migan/remove.py`, the same crops):

- At 1024 the fill loses structure: the fence boards wash out and the stump's background turns to
  mush. PyTorch at full precision does the same, so it's the model, not the conversion.
- Core ML's error grows with size: mean 0.040 against PyTorch at 1024 on the sign crop (0.0019 at 512),
  seen as a grid-like texture.
- Compiling for the Neural Engine took 8 minutes at 768 (output NaN), and "All" chose it at 1024
  (3 minutes to load, then 3.5 s a fill).

| Size | iPhone 16, CPU + GPU (median of 10) | First run | M2 Max, CPU + GPU |
|---|---|---|---|
| 512 | 426 ms | 1.9 s | 134 ms |
| 768 | 905 ms | 1.5 s | 285 ms |
| 1024 | 1,819 ms | 2.1 s | 498 ms |

iPhone 16, iOS 27.2.1, Dec 7. Load 0.16 s at 512, about 1.5 s at the others.

## Filling the decoded light (Remove step 1, Dec 9)

`early.py` fills a RAF's scene-linear decode instead of the finished picture, and checks how a patch
follows later exposure and white balance changes (`docs/REMOVE-PLAN.md`, step 1). It drives
`earlyprobe` (Swift, LightsmithKit: `swift build -c release` in `earlyprobe/`) and uses the spike's
masks:

```sh
.venv/bin/pip install -r requirements.txt
.venv/bin/python early.py SAMPLES/DSCF4887.RAF ../../build/remove-early DSCF4887 ../migan/masks.json out/LaMa512.mlpackage
```

It needs `earlyprobe decode RAF OUT/NAME s0 0 0 0` run first for the edit the app opens with.
Writes `OUT/NAME/sheet.jpg` and prints the figures in the plan.
