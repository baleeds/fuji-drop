"""Test patches in scene-linear sRGB, and ΔE2000 between display sRGB colours."""
import colour
import numpy as np

from . import logspace


def grey_ramp(step=0.5):
    """Neutral greys every `step` stops across the log range, ends just inside it."""
    stops = np.arange(logspace.MIN_STOPS + 0.25, logspace.MAX_STOPS - 0.25 + 1e-9, step)
    return np.repeat((logspace.MIDDLE_GREY * 2.0 ** stops)[:, None], 3, axis=1)


def colour_checker(exposures=(-2, 0, 2)):
    """The 24 ColorChecker patches (linear sRGB, D65), each at `exposures` stops."""
    cc = colour.CCS_COLOURCHECKERS["ColorChecker24 - After November 2014"]
    xyY = np.array(list(cc.data.values()))
    rgb = colour.XYZ_to_RGB(colour.xyY_to_XYZ(xyY), "sRGB", illuminant=cc.illuminant,
                            chromatic_adaptation_transform="Bradford", apply_cctf_encoding=False)
    rgb = np.clip(rgb, 1e-4, None)
    return np.concatenate([rgb * 2.0 ** e for e in exposures])


def natural(count, seed=1):
    """Random colours of the kind photos hold: brightness −7…+5 stops around mid-grey, each
    channel within ±1.5 stops of the others (saturated but not laser-pure)."""
    rng = np.random.default_rng(seed)
    level = rng.uniform(-7.0, 5.0, (count, 1))
    spread = rng.uniform(-1.5, 1.5, (count, 3))
    return logspace.MIDDLE_GREY * 2.0 ** (level + spread - spread.mean(1, keepdims=True))


def standard_set():
    """The patches the stock checks and the app's StockTests use."""
    return np.concatenate([grey_ramp(), colour_checker(), natural(200)])


def delta_e(a, b):
    """ΔE2000 between display sRGB (encoded) colours."""
    lab = [colour.XYZ_to_Lab(colour.sRGB_to_XYZ(np.clip(x, 0, 1))) for x in (a, b)]
    return colour.delta_E(lab[0], lab[1], method="CIE 2000")
