"""The lab layer: what a lab does after the film (`docs/FILM-PLAN.md` M7), per stock, on the
simulation's display output. Each stock's settings are in `stocks.json` (`lab`), recorded in its
header (`bake.lab`), and baked into its table, so the app needs nothing new. All optional; an
empty `lab` leaves the simulation as it is.

- `lean`: grey-balance lean, stops per channel (R, G, B) in linear display light, normalised so
  grey keeps its luminance: a warm or cool lab.
- `saturation`: −1…1, colour away from (or toward) each pixel's luminance, eased off near the
  gamut's edge rather than clipped.
- `contrast`: −1…1, the scan's contrast: an S-curve per channel, slope 1 + c at `PIVOT` (where
  mid-tones sit at Standard's brightness), black and white kept.
- `blackLift`: 0…0.05, a softer print: black lifted by this much (linear), fading to nothing at
  mid-grey, for papers whose toe crushes shadows.

Lean, saturation and black lift keep mid-grey where the bake put it; contrast moves it a little
(it turns about `PIVOT`), so re-measure the stock's exposure offset after changing it (README).
"""
import colour
import numpy as np

LUMA = np.array([0.2126, 0.7152, 0.0722])
MID = 0.18
# Where a picture's mid-tones sit on screen once a stock is as bright as Standard (Standard's
# mid-grey, luminance 0.383): the scan's contrast turns about it.
PIVOT = 0.38
KEYS = {"lean", "saturation", "contrast", "blackLift"}


def check(lab):
    unknown = set(lab) - KEYS
    if unknown:
        raise ValueError(f"unknown lab settings: {sorted(unknown)}")
    if not 0 <= lab.get("blackLift", 0) <= 0.05:
        raise ValueError("blackLift: 0…0.05")
    for k in ("saturation", "contrast"):
        if not -1 <= lab.get(k, 0) <= 1:
            raise ValueError(f"{k}: −1…1")


def apply(display, lab):
    """Display sRGB (encoded, 0…1, (…, 3)) through the lab settings."""
    if not lab:
        return display
    y = colour.cctf_decoding(np.clip(np.asarray(display, dtype=float), 0, 1), function="sRGB")
    if "lean" in lab:
        gain = 2.0 ** np.asarray(lab["lean"], dtype=float)
        y = y * gain / (gain @ LUMA)
    if "saturation" in lab:
        lum = (y @ LUMA)[..., None]
        d = y - lum
        # The most each colour can take before a channel leaves 0…1, and the factor eased into
        # it (tanh), so colours near the gamut's edge saturate less instead of clipping: smooth
        # enough for the table to follow.
        with np.errstate(divide="ignore", invalid="ignore"):
            room = np.where(d > 0, (1 - lum) / d, np.where(d < 0, -lum / d, np.inf))
        room = np.clip(np.min(room, axis=-1, keepdims=True), 1.0, 1e6)  # grey: no limit
        want = 1 + lab["saturation"]
        factor = 1 + (room - 1) * np.tanh((want - 1) / np.maximum(room - 1, 1e-9)) if want > 1 else want
        y = lum + factor * d
    if "contrast" in lab:
        # An S-curve in each channel pinned at black, PIVOT and white: slope 1 + c there, white
        # and black kept (no clipping).
        k = 1 + lab["contrast"]
        y = np.clip(y, 0, 1)
        y = np.where(y < PIVOT, PIVOT * (y / PIVOT) ** k, 1 - (1 - PIVOT) * ((1 - y) / (1 - PIVOT)) ** k)
    if "blackLift" in lab:
        y = y + lab["blackLift"] * np.maximum(0, 1 - y / MID) ** 2
    return np.clip(colour.cctf_encoding(np.clip(y, 0, 1), function="sRGB"), 0, 1)
