# Film stocks: tooling and prototype

Offline tools for the film engine (`docs/FILM-PLAN.md`). The scripts don't ship in the app; the
stock tables they bake do. The prototype reproduces the measurements the plan's decisions rest
on.

## Setup

Python 3.13. spektrafilm (GPLv3 code, CC BY-SA 4.0 data) is used as a tool only, pinned to the
commit the plan was measured with:

```sh
git clone https://github.com/andreavolpato/spektrafilm ~/src/spektrafilm
git -C ~/src/spektrafilm checkout 3bb2c2d2801ff68b92019cf1dbcbb133d60832bc
uv venv -p 3.13 .venv && . .venv/bin/activate   # or python3.13 -m venv .venv
uv pip install "numpy~=2.4" "scipy~=1.17" "colour-science~=0.4.6" "scikit-image~=0.26" \
    "matplotlib~=3.10" "opt-einsum~=3.4.0" "numba~=0.64" "Pillow~=12.1" "markdown~=3.7" \
    "exiv2~=0.18.1" "rawpy~=0.26.1" "lensfunpy~=1.18.0" "OpenImageIO~=3.1.11" "pyfftw~=0.15.0"
uv pip install --no-deps -e ~/src/spektrafilm     # skips its GUI dependencies (Qt, napari)
```

Measured with numpy 2.5.5, scipy 1.18.1, colour-science 0.4.7, rawpy 0.26.1.

## Stocks (`filmstocks/`)

The app's stocks are listed in `stocks.json` (id → name, one-line description, spektrafilm film
and print profiles, `exposureOffset`, `lab` and `ends` settings and grain/halation `effects`; or
`"kind": "standard"`: Neutral and Classic, below) and baked into
`Packages/LightsmithKit/Sources/LightsmithKit/Resources/Stocks/`.
Run from this folder with the venv active:

```sh
python -m filmstocks bake [id …]      # all stocks by default; 48³ (a stock's `size` if set, `--size N` over both); under a second each
python -m filmstocks check [id …]     # baked file vs the full simulation, ΔE2000 on 300 patches
python -m filmstocks fixture portra400  # patches for the app's StockTests (Tests/…/Fixtures)
python -m filmstocks fixture standard
python -m pytest tests                # bake-side checks, a slide included (uv pip install pytest)
```

`bake` refuses to run on any spektrafilm commit but the pinned one (installed editable),
fails a stock whose mid-grey can't be matched, writes byte-identical files
for the same inputs, and copies `SPEKTRAFILM_LICENSE.txt` next to the stocks. When adding or
re-baking a stock, add a line to `Resources/Stocks/CHANGELOG.txt` (the licence asks for
changes to be recorded there) and re-run `fixture` if Portra 400 changed.

Portra 400 / Endura at 48³: ΔE2000 mean 0.09, max 0.45 against the full simulation, on the CPU,
in Python and through the editor's Core Image path. (Core Image keeps a cube at 8 bits per
channel, so the app splits each table into two cubes: `FilmStock`.)

### The `.stock` format

```
"STOK" · header length (UInt32 LE) · header (UTF-8 JSON, space-padded to 4 bytes) ·
size³ RGB half floats (LE), red fastest, then green, then blue
```

| Header field | Meaning |
| --- | --- |
| `format` | 1. The app refuses newer formats. Readers ignore keys they don't know, so new fields don't need a new format; it goes up only when a field the app reads changes meaning. |
| `id`, `name`, `description` | Picker identity and text. |
| `kind` | `film` (spektrafilm) or `standard` (Core Image's render, measured: Neutral, id `standard`, and Classic). Absent: `film`. |
| `film`, `print` | spektrafilm profile names; `print` is null for a slide (scanned directly). Standard has neither. |
| `input` | `encoding` log2, `primaries` sRGB, `middleGrey`, `minStops` −8, `maxStops` 6: code c ↔ linear middleGrey · 2^(−8 + 14c). `middleGrey` is 0.18 / 2^`exposureOffset` (`stocks.json`: the stops more a film needs than Standard to look as bright, measured by the app's `FilmPathProbeTests.testStartingExposureMatchesCameraJPEG`), so every stock looks about as bright at the same exposure. |
| `output` | `sRGB`: display, gamma-encoded; 0…1 for films. Standard keeps values outside it (headroom, colours outside sRGB, mirrored below 0 as extended sRGB). |
| `attribution` | The CC BY-SA 4.0 credit (films); where Standard comes from. |
| `exposureConstant` | Standard only: stops over the app's linear decode (no DR push) that put a photo where the camera's JPEG has it; a film edit starts at this + the frame's DR stops, whatever the stock. |
| `blackOffset` | Optional: linear light the app subtracts, times 2^(decode exposure), before the log encode (Standard: Core Image's `shadowBias`). |
| `effects` | Optional: `grain`, `grainSize`, `halation` (0…1, the editor's sliders) a stock starts with when picked. Standard has none. |
| `bake` | Provenance: spektrafilm commit, input gain (mid-grey match), exposure offset, lab and `ends` settings; for Standard the curve file and samples. |
| `size` | Points per side: 48, or the stock's `size` in `stocks.json` (Velvia 56, for its steep toe). |

The bake (`sim.py`): spektrafilm in LUT mode (no grain or halation), a fixed input gain per
stock so mid-grey light prints at display mid-grey (luminance 0.180), and scanner levels per
channel from the log range's darkest and brightest light. It differs from the prototype's
`bake_log.py` in one respect, which shifts exposures measured through the prototype's table:
see `docs/FILM-PLAN.md`, M0.

### Lab layer (`filmstocks/lab.py`)

What a lab does after the film, per stock (`stocks.json` → `lab`), baked into the table:
`lean` (grey balance, stops per channel, grey's luminance kept), `saturation`, `contrast` (the
scan's, in stops about mid-grey) and `blackLift` (a softer print). All keep mid-grey where the
bake put it. Most stocks have none; the Vision3 stocks lean so 2383 prints mid-grey neutral.

### Toe and shoulder (`filmstocks/ends.py`)

`ends` (`stocks.json`: `toe`, `shoulder`, 0…1) is a tone curve on the light before the film:
each pixel's light, scaled by its luminance's move (colour kept), lands where the film's grey
gives Neutral's output, for the share set, blending in from 1 to 3 stops below mid-grey (toe)
and 1 to 2.25 above (shoulder). Mid-tones are untouched, so a stock keeps its punch, and the
film renders the moved light as it renders anything at that brightness: moving the film's
output instead carried the bottom of its curve, where the channels part, up into view.
Where Neutral is black or white (its black offset, its clip) the move is held, not jumped.

Set per stock from the app's `StockUrgeTests` (`tools/auto-tests.sh StockUrgeTests`): Auto
solved on Neutral, then the Highlights and Shadows each stock needs to bring its bright and
dark bands back to Neutral's (`docs/AUTO-PLAN.md`, A7). The toe is set so a stock still wants
about +10 Shadows (a little crunchier than Neutral); the urge isn't linear in `toe`, so a
secant step or two from runs at 0 and 1. After changing `ends`, re-measure the exposure
offset (below) and run `check`: a toe moved too far on a stock with a very deep black
(Velvia) makes the 48³ table miss dark saturated colours.

### Exposure offsets

Each film's `exposureOffset` is measured by the app's
`FilmPathProbeTests.testStartingExposureMatchesCameraJPEG` on the sample RAFs (run with
`LIGHTSMITH_SAMPLES=1`; the everyday `swift test` skips the sample probes): it prints, per
stock, how much to add when the median is more than 0.1 EV from Standard's start. Add it,
re-bake, re-run.

### Neutral and Classic (`filmstocks/standard.py`)

Neutral is the stock with id `standard` (the id saved edits hold; the docs call it Standard).
Classic (`classic`) is the same model with a `look` in `stocks.json`: `lean` (stops per
channel on the scene light, grey's luminance kept), `saturation` (on the scene light) and
`contrast` (the curve's stops-out scaled by 1 + c about mid-grey's). Unlike the films' lab
layer it works before any clip, so the table keeps Neutral's headroom. It may carry an
`exposureOffset`, folded into its input mid-grey as a film's is (Classic −0.11: its softer
curve reads brighter on the camera-JPEG check).


The editor's look before the film engine, as a stock: Core Image's default RAF render measured
against the film engine's linear decode. On the X-T1 samples it is `boost(x − k · 2^exposure)`:
one tone curve per channel in BT.2020 primaries and a neutral black offset (Core Image's
`shadowBias`) that scales with the decode's exposure. `standard-curve.json` holds the measured
curve and offset; `bake standard` evaluates the curve over the whole cube and writes the
offset into the header (`blackOffset`): the app subtracts `k · 2^exposure` from the light
before Standard's log encode, since only it knows the decode's exposure. To measure again (Core Image
changes, other samples):

```sh
mkdir -p .build && swiftc -O standard/decode_pairs.swift -o .build/decode_pairs
.build/decode_pairs .build/pairs 750 ../../samples/*.RAF   # paired decodes, −1…+2 EV
python -m filmstocks standard-curve .build/pairs           # writes standard-curve.json
python -m filmstocks bake standard && python -m filmstocks fixture standard
```

Measured Nov 30 (macOS 27.2, nine samples): model against Core Image ΔE2000 mean 0.35, black
offset 0.00183 (0.00171…0.00187 per decode); table against model 0.03 / 0.15 on the patches.
The app's gate compares whole renders (`FilmPathProbeTests`, `docs/FILM-PLAN.md` M2).

## Prototype (`prototype/`)

Run everything from `prototype/`. Inputs and outputs (`raws/`, `baked/`, `out/`, `evs.json`)
are git-ignored.

```sh
cd prototype
# 1. Decode RAFs (repo samples, plus the five high-contrast frames kept outside the repo:
#    DSCF1700, 1817, 2120, 2440, 3478)
python prep.py ../../../samples/*.RAF ~/Pictures/film-samples/*.RAF
# 2. Bake the Portra 400 log-input table the experiments use (48³, a few seconds)
mkdir -p baked && python -c "import bake_log; bake_log.bake_log('kodak_portra_400', 'kodak_portra_endura', 'baked/portra400_log48.cube', n=48)"
# 3. Reproduce the plan's numbers
python measure.py exposure DSCF2065 DSCF2977 DSCF3377 DSCF1700 DSCF1817 DSCF2120 DSCF2440 DSCF3478
python measure.py blends   DSCF2065 DSCF2977 DSCF3377
python measure.py blacks   DSCF1700 DSCF2440 DSCF2120
# 4. Comparison sheets (needs evs.json from `measure.py exposure`)
python render.py sheets DSCF3478 DSCF2440 DSCF1700 DSCF2120 DSCF1817
python render.py edits  DSCF2977 DSCF2065 DSCF3377
```

`measure.py exposure` matches every frame on the brighter half of the frame; during planning
the first three frames were matched on the whole frame, so their totals can differ by ~0.1 EV
from the table in the plan.

| File | What it is |
| --- | --- |
| `bake.py` | spektrafilm wrapper: sRGB-in bake, mid-grey matched exposure, slides scanned directly (`scan_film`), scanner black/white levels per channel (lut_mode turns spektrafilm's off). |
| `bake_log.py` | Log-input bake: code c ↔ scene-linear 0.18·2^(14c − 8) in sRGB primaries, output display sRGB. The format the film engine uses. |
| `tone_on_stock.py` | The film path in Python: light curve (Exposure, Contrast, global Highlights/Shadows) → log → stock LUT → paper levels (`render`), plus the LUT-vs-direct-simulation check. |
| `localtone.py` | Gain-map methods: A global (first try), B global (smooth lift), C local (guided-filter base), D multi-scale. |
| `lt_metrics.py`, `lt_fair.py` | L*-based detail/spill metrics, equal-strength calibration, edge "gain bleed". |
| `blend.py` | Global/local blends at the equal-strength settings (`KS`). |
| `prep.py`, `measure.py`, `render.py` | Entry points above. |
| `looks.py`, `new.py`, `compare.py`, `run.py`, `grain.py` | The hand-tuned look recipes (Python mirror of the removed `FilmLook`), LUT reading/applying helpers, the first grain mock. Kept because the scripts above import them. |

The scripts load each other with `exec(open(...).read())` from the working directory, as they
were written during planning. The stock tooling below is the maintained version of `bake.py`
and `bake_log.py`.
