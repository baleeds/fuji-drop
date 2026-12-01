"""The Standard stock's model (`filmstocks/standard.py`, `standard-curve.json`)."""
import json
import pathlib

import numpy as np

from filmstocks import logspace, standard

DOC = json.loads((pathlib.Path(__file__).resolve().parent.parent / "standard-curve.json").read_text())


def test_curve_rises_and_lifts_mid_grey():
    curve = standard.Curve(DOC["stopsIn"], DOC["stopsOut"])
    x = logspace.MIDDLE_GREY * 2.0 ** np.linspace(-14, 7, 400)
    y = curve(x)
    assert np.all(np.diff(y) >= 0)
    lift = np.log2(curve(np.array([logspace.MIDDLE_GREY]))[0] / logspace.MIDDLE_GREY)
    assert 0.9 < lift < 1.2  # Apple's curve lifts mid-grey about a stop
    # Linear through zero below the measured range (no kink at the end of the samples).
    tiny = np.array([-1e-4, 0.0, 1e-6, 1e-5])
    assert np.allclose(curve(tiny), tiny * curve.low_gain)


def test_black_offset_is_neutral_and_scales_with_exposure():
    model = standard.Model(DOC)
    grey = np.full((1, 3), 3 * DOC["blackOffset"])
    at0 = model.render(grey, 0)
    at1 = model.render(grey, 1)
    assert np.allclose(at0, at0.mean(), rtol=1e-4)  # neutral in, neutral out (matrices keep white to ~1e-5)
    assert at1.mean() < at0.mean()  # more black taken at a higher exposure
    assert np.allclose(model.render(np.full((1, 3), DOC["blackOffset"]), 0), 0, atol=1e-9)
    assert np.allclose(model.render(grey), model.curve(grey), rtol=1e-4)  # no exposure: boost alone


def test_table_keeps_values_outside_display_range():
    t = standard.Model(DOC).table(9)
    assert t.shape == (9, 9, 9, 3)
    assert t.max() > 1  # headroom over white
    assert t.min() < 0  # below black and outside sRGB
    grey = t[4, 4, 4]  # code 0.5 = 1 stop below mid-grey, all channels
    assert np.allclose(grey, grey.mean(), rtol=1e-4)


def test_classic_is_warmer_softer_and_more_colourful_at_the_same_brightness():
    catalog = json.loads((pathlib.Path(__file__).resolve().parent.parent / "stocks.json").read_text())
    neutral, classic = standard.Model(DOC), standard.Model(DOC, catalog["classic"]["look"])
    luma = standard.LUMA
    grey = np.full((1, 3), logspace.MIDDLE_GREY)
    n, c = neutral.render(grey)[0], classic.render(grey)[0]
    assert abs(np.log2((c @ luma) / (n @ luma))) < 0.02  # as bright
    assert c[0] > c[2] and np.allclose(n, n.mean(), rtol=1e-4)  # warmer
    # Softer: less difference, in stops, between a shadow and a highlight.
    lo, hi = grey * 2.0 ** -3, grey * 2.0 ** 2
    spread = lambda m: np.log2((m.render(hi)[0] @ luma) / (m.render(lo)[0] @ luma))
    assert spread(classic) < spread(neutral)
    # More colourful: a muted green moves further from its luminance.
    green = np.array([[0.10, 0.18, 0.08]])
    chroma = lambda m: np.ptp(m.render(green)[0]) / (m.render(green)[0] @ luma)
    assert chroma(classic) > chroma(neutral)
    # Still unclipped: headroom and colours outside sRGB, as Neutral's.
    t = classic.table(9)
    assert t.max() > 1 and t.min() < 0
