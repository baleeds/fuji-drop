"""The toe and shoulder move (`filmstocks/ends.py`) and the catalogue's settings."""
import json
import pathlib

import numpy as np
import pytest

from filmstocks import ends

CATALOG = json.loads((pathlib.Path(__file__).resolve().parent.parent / "stocks.json").read_text())
MID = 0.18


def _curves():
    """A crushed, punchy stock grey and a gentler Neutral one (luminance for stops t)."""
    neutral = lambda t: np.clip(MID * 2.0 ** (0.8 * np.asarray(t)), 0, 1)
    stock = lambda t: np.clip(MID * 2.0 ** (1.1 * np.asarray(t)), 0, 1)
    return stock, neutral


def _grey(stops):
    return np.repeat((MID * 2.0 ** np.asarray(stops, float))[:, None], 3, 1)


def test_off_moves_nothing_and_mid_tones_stay():
    stock, neutral = _curves()
    x = _grey([-4.0, -2.0, -0.5, 0.0, 0.5, 2.0])
    assert np.allclose(ends.Ends(stock, neutral).apply(x), x)
    on = ends.Ends(stock, neutral, toe=1, shoulder=1).apply(x)
    assert np.allclose(on[2:5], x[2:5])  # within ±1 stop: untouched


def test_full_toe_puts_grey_on_neutrals_output():
    stock, neutral = _curves()
    e = ends.Ends(stock, neutral, toe=1)
    for t in (-3.5, -5.0):  # past the ramp, Neutral still lit
        moved = np.log2(e.apply(_grey([t]))[0, 0] / MID)
        assert stock(moved) == pytest.approx(neutral(t), rel=1e-3)
    half = np.log2(ends.Ends(stock, neutral, toe=0.5).apply(_grey([-3.5]))[0, 0] / MID)
    assert -3.5 < half < np.log2(e.apply(_grey([-3.5]))[0, 0] / MID)


def test_colour_is_kept_and_the_move_is_monotonic():
    stock, neutral = _curves()
    e = ends.Ends(stock, neutral, toe=1, shoulder=1)
    x = np.array([[0.004, 0.002, 0.001]])
    out = e.apply(x)
    assert np.allclose(out / out.sum(), x / x.sum())
    t = np.linspace(-8, 6, 400)
    assert np.all(np.diff(e.stops(t)) >= 0)


def test_the_move_is_held_where_neutral_is_black():
    """Below Neutral's black the move stays put instead of jumping (the table can't follow)."""
    stock = lambda t: np.clip(MID * 2.0 ** (1.1 * np.asarray(t)), 0, 1)
    neutral = lambda t: np.clip(MID * 2.0 ** (0.8 * np.asarray(t)) - 0.01, 0, 1)  # black at ~−3.4
    e = ends.Ends(stock, neutral, toe=1)
    move = e.stops(np.array([-7.0, -6.0, -5.0])) - np.array([-7.0, -6.0, -5.0])
    assert np.allclose(move, move[0])


def test_rejects_bad_settings():
    for bad in ({"toe": 1.5}, {"knee": 0.5}):
        with pytest.raises(ValueError):
            ends.check(bad)


@pytest.mark.parametrize("stock_id", [k for k in CATALOG if "ends" in CATALOG[k]])
def test_catalogue_ends_are_valid(stock_id):
    ends.check(CATALOG[stock_id]["ends"])
