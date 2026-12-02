"""The film engine's log encoding: what a stock table's input axis means.

Code c in 0…1 is scene-linear light x = 0.18 · 2^(MIN + SPAN·c) in linear sRGB primaries: 14
stops, from 8 below mid-grey to 6 above. The app encodes with the same constants, read from each
stock's header (`input`), so the two can't drift apart.
"""
import numpy as np

MIDDLE_GREY = 0.18
# Rec.709 / sRGB luminance weights.
LUMA = np.array([0.2126, 0.7152, 0.0722])
MIN_STOPS = -8.0
MAX_STOPS = 6.0
SPAN = MAX_STOPS - MIN_STOPS


def to_linear(code):
    return MIDDLE_GREY * 2.0 ** (SPAN * np.asarray(code, dtype=float) + MIN_STOPS)


def to_code(linear, middle_grey=MIDDLE_GREY):
    """Codes for scene-linear light, through an input whose mid-grey is `middle_grey` (a stock's
    header value: below 0.18 for a stock that needs more exposure than Standard)."""
    stops = np.log2(np.maximum(np.asarray(linear, dtype=float), 1e-12) / middle_grey)
    return np.clip((stops - MIN_STOPS) / SPAN, 0.0, 1.0)


def grid(n):
    """Scene-linear light at every point of an n³ table, [b][g][r][rgb] (the stock file's order:
    red fastest)."""
    codes = np.linspace(0.0, 1.0, n)
    b, g, r = np.meshgrid(codes, codes, codes, indexing="ij")
    return to_linear(np.stack([r, g, b], -1))


def header(exposure_offset=0.0):
    """The `input` block of a stock's header. `exposure_offset`: stops more exposure the stock
    needs than Standard to look as bright; folded into its mid-grey (code ↔ light 2^offset
    brighter), so at one exposure every stock looks about as bright."""
    return {
        "encoding": "log2",
        "primaries": "sRGB",
        "middleGrey": round(MIDDLE_GREY / 2.0 ** exposure_offset, 7),
        "minStops": MIN_STOPS,
        "maxStops": MAX_STOPS,
    }


def grey(stops):
    """Scene-linear grey light (…, 3) `stops` from mid-grey."""
    return np.repeat((MIDDLE_GREY * 2.0 ** np.asarray(stops, dtype=float))[..., None], 3, -1)
