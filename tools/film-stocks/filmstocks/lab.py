"""The lab layer: what a lab does after the film (`docs/FILM-PLAN.md` M7), per stock, on the
simulation's display output. Each stock's settings are in `stocks.json` (`lab`), recorded in its
header (`bake.lab`), and baked into its table, so the app needs nothing new. All optional; an
empty `lab` leaves the simulation as it is.

- `lean`: grey-balance lean, stops per channel (R, G, B) in linear display light, normalised so
  grey keeps its luminance: a warm or cool lab.
- `saturation`: −1…1, colour away from (or toward) each pixel's luminance.
- `contrast`: −1…1, the scan's contrast: stops from mid-grey × (1 + c), white and black clipped.
- `blackLift`: 0…0.05, a softer print: black lifted by this much (linear), fading to nothing at
  mid-grey, for papers whose toe crushes shadows. Mid-grey stays where the bake put it.
"""
import colour
import numpy as np

LUMA = np.array([0.2126, 0.7152, 0.0722])
MID = 0.18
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
        y = lum + (1 + lab["saturation"]) * (y - lum)
    if "contrast" in lab:
        y = MID * (np.maximum(y, 1e-9) / MID) ** (1 + lab["contrast"])
    if "blackLift" in lab:
        y = y + lab["blackLift"] * np.maximum(0, 1 - y / MID) ** 2
    return np.clip(colour.cctf_encoding(np.clip(y, 0, 1), function="sRGB"), 0, 1)
