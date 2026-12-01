"""The Standard stock: Core Image's default RAF render (the editor's look before the film engine)
as a stock, so an edit opens looking as it always did and the film stocks are a tap away.

Measured on paired decodes of the sample RAFs (`standard/decode_pairs.swift`), Apple's default
render is a per-pixel function of the film engine's linear decode x (local tone mapping is off
by default on these files):

    apple = boost(x − k · 2^e)

- `boost`: one tone curve applied to each channel in BT.2020 primaries (ΔE2000 mean 0.23
  against Core Image; per channel in sRGB 0.31, on luminance with ratios kept 1.25). It lifts
  mid-grey 1.1 stops, meets white about 2.4 stops over mid-grey and goes on into the headroom.
- `k · 2^e`: Core Image's default `shadowBias`, a neutral black offset in linear light that
  scales with the decode's exposure e (k ≈ 0.00185 on every sample).

The table holds `boost` alone; the offset goes in the stock's header (`blackOffset`, k) and the
app subtracts k · 2^e from the light before the stock's log encode, knowing the decode's
exposure, so Standard matches the old render at any exposure.
"""
import glob
import json
import os

import colour
import numpy as np

from . import logspace

SPACE = "ITU-R BT.2020"
TO_WIDE = colour.matrix_RGB_to_RGB(colour.RGB_COLOURSPACES["sRGB"], colour.RGB_COLOURSPACES[SPACE])
FROM_WIDE = np.linalg.inv(TO_WIDE)
STEP = 0.125  # curve sampling, stops
MIN_COUNT = 200  # values per curve sample
TOP = 3.75  # highest stops-in measured


def _load(stem, kind):
    w, h = map(int, open(stem + ".txt").read().split())
    px = np.fromfile(f"{stem}.{kind}.f32", dtype=np.float32).reshape(h * w, 4)[:, :3]
    return px.astype(float)


def _stems(directory):
    return sorted(p[:-4] for p in glob.glob(os.path.join(directory, "*_*.txt")))


def _exposure(stem):
    return float(os.path.basename(stem).rsplit("_", 1)[1])


class Curve:
    """Apple's boost: stops in → stops out (both against mid-grey), per channel, in BT.2020.
    Beyond the measured range: the end segments' slopes; at and below zero, linear (the curve's
    slope is 1 in stops at the dark end, a constant gain)."""

    def __init__(self, stops_in, stops_out):
        self.x = np.asarray(stops_in, dtype=float)
        self.y = np.asarray(stops_out, dtype=float)
        self.low_gain = 2.0 ** (self.y[0] - self.x[0])
        self.high_slope = (self.y[-1] - self.y[-9]) / (self.x[-1] - self.x[-9])

    def __call__(self, v):
        v = np.asarray(v, dtype=float)
        s = np.log2(np.maximum(v, 1e-30) / logspace.MIDDLE_GREY)
        out = np.interp(s, self.x, self.y)
        out = np.where(s > self.x[-1], self.y[-1] + (s - self.x[-1]) * self.high_slope, out)
        lifted = logspace.MIDDLE_GREY * 2.0 ** out
        return np.where(s < self.x[0], v * self.low_gain, lifted)

    def inverse(self, v):
        """Stops-in for output values (positive part of the range only)."""
        s = np.log2(np.maximum(np.asarray(v, dtype=float), 1e-30) / logspace.MIDDLE_GREY)
        return logspace.MIDDLE_GREY * 2.0 ** np.interp(s, self.y, self.x)


def measure(directory):
    """Fit the curve and the black offset to `decode_pairs` output; returns the curve document."""
    stems = _stems(directory)
    if not stems:
        raise SystemExit(f"no decodes in {directory} (run standard/decode_pairs.swift)")
    # One pass over the decodes: every value for the curve; the shadows (−5…−3 stops) of each
    # decode, with Apple's default render there, for the black offset.
    xs, ys, shadows = [], [], []
    for stem in stems:
        lin = _load(stem, "lin") @ TO_WIDE.T
        xs.append(lin)
        ys.append(_load(stem, "boost") @ TO_WIDE.T)
        apple = _load(stem, "apple") @ TO_WIDE.T
        s = np.log2(np.maximum(lin, 1e-30) / logspace.MIDDLE_GREY)
        m = (s > -5) & (s < -3) & (apple > 0)
        shadows.append((lin[m], apple[m], _exposure(stem)))
    x, y = np.concatenate(xs).ravel(), np.concatenate(ys).ravel()
    del xs, ys
    ok = (x > 0) & (y > 0)
    sx = np.log2(x[ok] / logspace.MIDDLE_GREY)
    y = y[ok]
    # Up to 3.75 stops over mid-grey: the X-T1's sensor clips about 4 over at exposure 0, and
    # both decodes flatten there.
    edges = np.arange(-12.0, TOP + 1e-9, STEP)
    k = np.digitize(sx, edges) - 1
    stops_in, stops_out = [], []
    for i in range(len(edges) - 1):
        m = k == i
        if m.sum() >= MIN_COUNT:
            stops_in.append(float(np.median(sx[m])))
            stops_out.append(float(np.log2(np.median(y[m]) / logspace.MIDDLE_GREY)))
    curve = Curve(stops_in, np.maximum.accumulate(stops_out))

    # Black offset: Apple's default against boost alone, in each decode's shadows.
    offsets = [np.median(lin - curve.inverse(apple)) / 2.0 ** e for lin, apple, e in shadows]
    k = float(np.median(offsets))
    return {
        "about": "Core Image's default RAF render as boost(x − blackOffset · 2^exposure), boost "
                 "per channel in BT.2020 primaries (filmstocks/standard.py). Written by "
                 "`python -m filmstocks standard-curve`.",
        "space": SPACE,
        "samples": sorted({os.path.basename(s).rsplit("_", 1)[0] for s in stems}),
        "blackOffset": round(k, 7),
        "stopsIn": [round(float(v), 4) for v in curve.x],
        "stopsOut": [round(float(v), 4) for v in curve.y],
    }, offsets


LOOK_KEYS = {"lean", "saturation", "contrast"}
LUMA = np.array([0.2126, 0.7152, 0.0722])


def check_look(look):
    unknown = set(look) - LOOK_KEYS
    if unknown:
        raise ValueError(f"unknown look settings: {sorted(unknown)}")
    for k in ("saturation", "contrast"):
        if not -1 < look.get(k, 0) < 1:
            raise ValueError(f"{k}: −1…1")


class Model:
    """Apple's default render of linear-decode light, from a `standard-curve.json` document;
    with a `look` (`stocks.json`), a variation on it (Classic), still unclipped:

    - `lean`: stops per channel (R, G, B) on the scene light, normalised so grey keeps its
      luminance: warmer or cooler, as a white balance would be, before the curve.
    - `saturation`: colour away from each pixel's luminance, on the scene light.
    - `contrast`: the curve's stops-out scaled by 1 + c about mid-grey's: softer (c < 0) or
      harder, mid-grey and the headroom's smoothness kept.
    """

    def __init__(self, doc, look=None):
        self.doc = doc
        self.look = look or {}
        check_look(self.look)
        stops_out = np.asarray(doc["stopsOut"], dtype=float)
        if "contrast" in self.look:
            mid = np.interp(0.0, doc["stopsIn"], stops_out)
            stops_out = mid + (stops_out - mid) * (1 + self.look["contrast"])
        self.curve = Curve(doc["stopsIn"], stops_out)

    def render(self, linear, exposure=None):
        """Linear sRGB out, for a decode made at `exposure`; None: the boost alone (the table,
        with the black offset left to the app)."""
        x = np.asarray(linear, dtype=float)
        if exposure is not None:
            x = x - self.doc["blackOffset"] * 2.0 ** exposure
        if "lean" in self.look:
            gain = 2.0 ** np.asarray(self.look["lean"], dtype=float)
            x = x * gain / (gain @ LUMA)
        if "saturation" in self.look:
            lum = (x @ LUMA)[..., None]
            x = lum + (1 + self.look["saturation"]) * (x - lum)
        return self.curve(x @ TO_WIDE.T) @ FROM_WIDE.T

    def table(self, n):
        """The stock table, [b][g][r]: log code → display sRGB (extended: headroom over 1 and
        colours outside sRGB kept, as Core Image's render has them). No black offset."""
        return encode(self.render(logspace.grid(n).reshape(-1, 3))).reshape(n, n, n, 3)


def encode(linear):
    """sRGB encoding, mirrored for negatives and unclamped above 1 (Core Image's extended sRGB)."""
    return np.sign(linear) * colour.cctf_encoding(np.abs(linear), function="sRGB")


def fidelity(doc, directory):
    """ΔE2000 (display sRGB, clamped) of the model against Core Image's default render, per
    decode, each with its own exposure's black offset."""
    from .patches import delta_e
    model = Model(doc)
    rows = []
    for stem in _stems(directory):
        pick = slice(None, None, 7)
        lin, apple = _load(stem, "lin")[pick], _load(stem, "apple")[pick]
        de = delta_e(encode(apple), encode(model.render(lin, _exposure(stem))))
        rows.append((os.path.basename(stem), float(de.mean()), float(np.percentile(de, 95))))
    return rows


def save(doc, path):
    path.write_text(json.dumps(doc, indent=1) + "\n")
