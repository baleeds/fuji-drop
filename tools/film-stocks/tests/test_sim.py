"""Bake-side checks: `python -m pytest tests` from tools/film-stocks (venv active)."""
import numpy as np
import pytest

from filmstocks import logspace, stockfile
from filmstocks.sim import LUMA, Simulation


@pytest.mark.parametrize("film, paper, slide", [
    ("kodak_portra_400", "kodak_portra_endura", False),
    ("fujifilm_provia_100f", None, True),  # slides are scanned, no paper
])
def test_stock_matches_mid_grey(film, paper, slide):
    sim = Simulation(film, paper)
    assert sim.positive == slide
    assert sim.paper == paper
    grey = sim.render(np.full(3, logspace.MIDDLE_GREY))
    linear = np.where(grey <= 0.04045, grey / 12.92, ((grey + 0.055) / 1.055) ** 2.4)
    assert abs(linear @ LUMA - logspace.MIDDLE_GREY) < 0.002
    assert sim.table(5).shape == (5, 5, 5, 3)


def test_negative_needs_paper():
    with pytest.raises(ValueError, match="paper"):
        Simulation("kodak_portra_400")


def test_stock_file_round_trip(tmp_path):
    table = np.random.default_rng(0).uniform(0, 1, (4, 4, 4, 3))
    stockfile.write(tmp_path / "t.stock", {"id": "t"}, table)
    header, back = stockfile.read(tmp_path / "t.stock")
    assert header["size"] == 4 and header["format"] == stockfile.FORMAT
    assert np.abs(back - table).max() < 1e-3  # half floats


def test_stock_file_refuses_newer_format(tmp_path):
    stockfile.write(tmp_path / "t.stock", {"id": "t", "format": stockfile.FORMAT + 1}, np.zeros((2, 2, 2, 3)))
    with pytest.raises(ValueError, match="format"):
        stockfile.read(tmp_path / "t.stock")
