"""The film engine's log encoding: what a stock table's input axis means.

Code c in 0…1 is scene-linear light x = 0.18 · 2^(MIN + SPAN·c) in linear sRGB primaries: 14
stops, from 8 below mid-grey to 6 above. The app encodes with the same constants, read from each
stock's header (`input`), so the two can't drift apart.
"""
import numpy as np

MIDDLE_GREY = 0.18
MIN_STOPS = -8.0
MAX_STOPS = 6.0
SPAN = MAX_STOPS - MIN_STOPS


def to_linear(code):
    return MIDDLE_GREY * 2.0 ** (SPAN * np.asarray(code, dtype=float) + MIN_STOPS)


def to_code(linear):
    stops = np.log2(np.maximum(np.asarray(linear, dtype=float), 1e-12) / MIDDLE_GREY)
    return np.clip((stops - MIN_STOPS) / SPAN, 0.0, 1.0)


def grid(n):
    """Scene-linear light at every point of an n³ table, [b][g][r][rgb] (the stock file's order:
    red fastest)."""
    codes = np.linspace(0.0, 1.0, n)
    b, g, r = np.meshgrid(codes, codes, codes, indexing="ij")
    return to_linear(np.stack([r, g, b], -1))


def header():
    """The `input` block of a stock's header."""
    return {
        "encoding": "log2",
        "primaries": "sRGB",
        "middleGrey": MIDDLE_GREY,
        "minStops": MIN_STOPS,
        "maxStops": MAX_STOPS,
    }
