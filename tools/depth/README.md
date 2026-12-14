# Depth Anything V2 Small (depth spike)

A monocular depth model for Lens Blur's v2 (`docs/BOKEH-PLAN.md`, "Depth (v2)"); the spike is
`docs/depth-spike.md`. Nothing in the apps uses it yet.

**License:** Apache-2.0 (the Small model only; Base and Large are CC-BY-NC-4.0). Apple's Core ML
conversions, no conversion of our own: one fixed input, 518 × 392 RGB, output `depth` 518 × 392
(relative inverse depth, larger = nearer).

## Getting the models

```sh
mkdir -p .cache && cd .cache
for m in F16 F16P6 F16INT8; do for f in Data/com.apple.CoreML/model.mlmodel Data/com.apple.CoreML/weights/weight.bin Manifest.json; do
  mkdir -p DepthAnythingV2Small$m.mlpackage/$(dirname $f)
  curl -sL -o DepthAnythingV2Small$m.mlpackage/$f https://huggingface.co/apple/coreml-depth-anything-v2-small/resolve/main/DepthAnythingV2Small$m.mlpackage/$f
done; done
```

## On RAFs (Mac)

`DepthSpikeProbeTests` (LightsmithKit) runs it on RAFs as the app decodes them and writes, per
photo, the guide, the depth, Lens Blur's defocus map and a blur map from depth; `sheet.py` puts
them side by side:

```sh
LIGHTSMITH_TEST_RAF=a.RAF,b.RAF DEPTH_MODELS=$PWD/tools/depth/.cache LIGHTSMITH_OUT=$PWD/build/depth-spike \
  tools/kit-tests.sh DepthSpikeProbeTests
python sheet.py ../../build/depth-spike 450      # a Python with Pillow
```

`DEPTH_VARIANTS` (default `F16,F16P6,F16INT8`) picks the variants timed; the first makes the
pictures.

## On the phone

`bench/`: `xcodegen generate` in it, then build for the phone (`-derivedDataPath build/release`)
and install. It uses X-T1 Spike's bundle ID (Xcode has no account to provision a new one), so it
replaces Spike until Spike is reinstalled. It times every variant on each compute unit and writes
`Documents/depth-bench.txt`: `xcrun devicectl device copy from --domain-type appDataContainer
--domain-identifier com.example.fujidrop.spike --source Documents/depth-bench.txt …`. The iPhone 16's
two runs are in `bench/`.
