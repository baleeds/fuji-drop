"""The lab layer (`filmstocks/lab.py`) and the catalogue's settings."""
import json
import pathlib

import colour
import numpy as np
import pytest

from filmstocks import lab

CATALOG = json.loads((pathlib.Path(__file__).resolve().parent.parent / "stocks.json").read_text())
GREY = colour.cctf_encoding(np.full(3, lab.MID), function="sRGB")


def test_empty_lab_changes_nothing():
    x = np.random.default_rng(0).uniform(0, 1, (50, 3))
    assert np.array_equal(lab.apply(x, {}), x)


def test_lean_keeps_grey_luminance_and_tints_it():
    out = colour.cctf_decoding(lab.apply(GREY, {"lean": [0.2, 0, -0.2]}), function="sRGB")
    assert out @ lab.LUMA == pytest.approx(lab.MID, abs=1e-6)
    assert out[0] > out[1] > out[2]


def test_lean_lift_and_saturation_keep_mid_grey_and_contrast_its_pivot():
    for settings in ({"blackLift": 0.03}, {"saturation": 0.5}):
        assert np.allclose(lab.apply(GREY, settings), GREY, atol=1e-6), settings
    pivot = colour.cctf_encoding(np.full(3, lab.PIVOT), function="sRGB")
    ends = np.array([[0.0] * 3, [1.0] * 3])
    for c in (0.3, -0.3):
        assert np.allclose(lab.apply(pivot, {"contrast": c}), pivot, atol=1e-6)
        assert np.allclose(lab.apply(ends, {"contrast": c}), ends, atol=1e-6)
    lifted = colour.cctf_decoding(lab.apply(np.zeros(3), {"blackLift": 0.03}), function="sRGB")
    assert np.allclose(lifted, 0.03)


def test_rejects_unknown_or_out_of_range():
    with pytest.raises(ValueError):
        lab.check({"warmth": 1})
    with pytest.raises(ValueError):
        lab.check({"blackLift": 0.2})


@pytest.mark.parametrize("stock_id", [k for k in CATALOG if CATALOG[k].get("kind", "film") == "film"])
def test_catalogue_entries_are_complete(stock_id):
    entry = CATALOG[stock_id]
    lab.check(entry.get("lab", {}))
    assert 0 <= entry["exposureOffset"] < 2
    effects = entry["effects"]
    assert set(effects) == {"grain", "grainSize", "halation"}
    assert all(0 <= v <= 0.6 for v in effects.values())  # subtle defaults
