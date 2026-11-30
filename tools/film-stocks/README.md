# Film stocks: tooling and prototype

Offline tools for the film engine (`docs/FILM-PLAN.md`). Nothing here ships in the app: these
scripts bake stock tables and reproduce the measurements the plan's decisions rest on.

## Setup

Python 3.13. spektrafilm (GPLv3 code, CC BY-SA 4.0 data) is used as a tool only, pinned to the
commit the plan was measured with:

```sh
git clone https://github.com/andreavolpato/spektrafilm ~/src/spektrafilm
git -C ~/src/spektrafilm checkout 3bb2c2d2801ff68b92019cf1dbcbb133d60832bc
python3 -m venv .venv && . .venv/bin/activate
pip install "numpy~=2.4" "scipy~=1.17" "colour-science~=0.4.6" "scikit-image~=0.26" \
    "matplotlib~=3.10" "opt-einsum~=3.4.0" "numba~=0.64" "Pillow~=12.1" "markdown~=3.7" \
    "exiv2~=0.18.1" "rawpy~=0.26.1" "lensfunpy~=1.18.0" "OpenImageIO~=3.1.11" "pyfftw~=0.15.0"
pip install --no-deps -e ~/src/spektrafilm     # skips its GUI dependencies (Qt, napari)
```

Measured with numpy 2.5.5, scipy 1.18.1, colour-science 0.4.7, rawpy 0.26.1.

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
were written during planning. M0 replaces this with a small package (`filmstocks/`) and a
`bake` command that writes the app's stock format.
