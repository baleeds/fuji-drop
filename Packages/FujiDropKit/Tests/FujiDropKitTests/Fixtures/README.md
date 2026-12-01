# Test fixtures

- `scene-landscape.jpg`: photo by Paul Jarvis on Unsplash (https://unsplash.com/photos/3MtiSMdnoCo),
  Unsplash License, resized to 768×512.
- `scene-landscape.reference.json`: PyTorch output of the scene model for that photo, written by
  `tools/scene-segmentation/convert.py`. The Core ML parity test compares against it.
- `stock-portra400-patches.json`: scene-linear sRGB patches (grey ramp, ColorChecker at −2/0/+2
  stops, 200 random colours) and the display sRGB the full spektrafilm simulation gives for
  them through Portra 400 on Endura, written by `python -m filmstocks fixture portra400`
  (`tools/film-stocks`). `StockTests` checks the bundled stock against it.
- `stock-standard-patches.json`: the same patches through the Standard stock's model (Core
  Image's default render, measured: `tools/film-stocks/standard-curve.json`), written by
  `python -m filmstocks fixture standard`. Values outside 0…1 are kept, as the stock keeps them.
