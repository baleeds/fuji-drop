# MI-GAN (inpainting)

A Core ML conversion of [MI-GAN](https://github.com/Picsart-AI-Research/MI-GAN) 512 (Places2),
a fast GAN that fills a masked hole from its surroundings. It's a candidate for a remove tool.
Nothing in the apps uses it yet.

**License:** code and weights are MIT (the repo's `LICENSE` and `LICENSE-WEIGHTS`, © 2024 Picsart AI
Research). Keep this notice with the app's acknowledgements if it ships. The model was trained on
Places2, whose terms of access are non-commercial research and education.

## Converting

```sh
python3.12 -m venv .venv && .venv/bin/pip install -r requirements.txt
git clone --depth 1 https://github.com/Picsart-AI-Research/MI-GAN.git .cache/MI-GAN
.venv/bin/gdown --folder https://drive.google.com/drive/folders/1xNtvN2lto0p5yFKOEEg9RioMjGrYM74w -O .cache/weights
.venv/bin/python convert.py .cache out
```

This writes `out/MIGAN512.mlpackage` (fp16, iOS 17), checks it against PyTorch, and times it on
this Mac with each set of compute units.

Model I/O, all NCHW float arrays at 512×512:

- `image`: RGB, 0…1
- `mask`: 1 = keep, 0 = fill
- `filled`: RGB, 0…1, already composited, so kept pixels come back unchanged

`try_example.py IMAGE MASK MODEL OUT` fills one of the repo's examples. Its object masks are white
where the object is. It writes the holed picture and the fill side by side.

## Measured (Dec 7)

Max difference from PyTorch inside the hole: 0.002–0.004 (GPU, Neural Engine), 0.010 (CPU).

Per 512×512 fill, median of 30 runs after a warm-up:

| Compute units | iPhone 16 (iOS 27.2.1) | M2 Max |
|---|---|---|
| CPU + Neural Engine | 34.9 ms (load 1.04 s) | 28.5 ms |
| All | 34.8 ms (load 0.95 s) | 64.7 ms |
| CPU + GPU | 60.0 ms (first run 1.7 s) | 15.5 ms |
| CPU only | 149.6 ms | 162.3 ms |
