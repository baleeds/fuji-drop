"""Bake and check the app's film stocks.

    python -m filmstocks bake [id …] [--size N] [--out DIR]   write <id>.stock (default: all, into the app)
    python -m filmstocks check [id …]                           baked file vs full simulation, ΔE2000
    python -m filmstocks fixture id                             patch set for the app's StockTests
    python -m filmstocks standard-curve DIR                     measure the Standard stock (README)

Run from tools/film-stocks with the venv active (see README).
"""
import argparse
import functools
import json
import pathlib
import shutil
import subprocess
import sys
import time

import colour
import numpy as np

from . import ends, lab, logspace, patches, standard, stockfile
from .sim import LUMA, Simulation

TOOLS = pathlib.Path(__file__).resolve().parent.parent
REPO = TOOLS.parent.parent
KIT = REPO / "Packages/LightsmithKit"
STOCKS = KIT / "Sources/LightsmithKit/Resources/Stocks"
FIXTURES = KIT / "Tests/LightsmithKitTests/Fixtures"
CATALOG = TOOLS / "stocks.json"
STANDARD_CURVE = TOOLS / "standard-curve.json"
NEUTRAL = "standard"  # the id of Neutral (Standard)
DEFAULT_SIZE = 48  # points per side of a stock's table, unless it sets its own `size`
SPEKTRAFILM_COMMIT = "3bb2c2d2801ff68b92019cf1dbcbb133d60832bc"
ATTRIBUTION = ("Made with spektrafilm by Andrea Volpato "
               "(https://github.com/andreavolpato/spektrafilm), CC BY-SA 4.0")


def catalog():
    return json.loads(CATALOG.read_text())


def spektrafilm_source():
    """The spektrafilm checkout (installed editable: `pip install -e`)."""
    import spektrafilm
    src = pathlib.Path(spektrafilm.__file__).resolve().parents[2]
    if not (src / "SPEKTRAFILM_LICENSE.txt").exists():
        sys.exit(f"spektrafilm isn't an editable checkout (no SPEKTRAFILM_LICENSE.txt in {src}); "
                 "install it with `pip install --no-deps -e <checkout>` (README)")
    return src


def spektrafilm_commit():
    src = spektrafilm_source()
    commit = subprocess.run(["git", "-C", str(src), "rev-parse", "HEAD"],
                            capture_output=True, text=True).stdout.strip()
    if commit != SPEKTRAFILM_COMMIT:
        sys.exit(f"spektrafilm at {src} is {commit or 'not a git checkout'}, expected {SPEKTRAFILM_COMMIT}")
    return commit


@functools.cache
def _neutral():
    return StandardSource(catalog()[NEUTRAL])


def neutral_grey(t):
    """Neutral's grey for scene light `t` stops from mid-grey (`StandardSource.grey`), for
    `ends.Ends`."""
    return _neutral().grey(t)


class FilmSource:
    """A spektrafilm simulation: a film, and the paper a negative is printed on."""
    kind = "film"

    def __init__(self, entry):
        self.sim = Simulation(entry["film"], entry.get("print"))
        self.offset = entry["exposureOffset"]
        self.lab = entry.get("lab", {})
        lab.check(self.lab)
        self.effects = entry.get("effects")
        self.ends_settings = entry.get("ends", {})
        ends.check(self.ends_settings)
        self.ends = None
        if self.ends_settings:
            def grey(t):
                return colour.cctf_decoding(self._film(logspace.grey(t)), function="sRGB") @ LUMA
            self.ends = ends.Ends(grey, neutral_grey, **self.ends_settings)

    def _film(self, linear):
        """Through the film and the lab: no `ends`."""
        return lab.apply(self.sim.render(np.asarray(linear, dtype=float) * 2.0 ** self.offset), self.lab)

    def render(self, linear):
        return self._film(self.ends.apply(linear) if self.ends else linear)

    def table(self, n):
        # The grid's light is the film's (its exposure offset in): back to the app's for `render`.
        return self.render(logspace.grid(n) / 2.0 ** self.offset)

    def header(self):
        out = {"film": self.sim.film, "print": self.sim.paper, "attribution": ATTRIBUTION,
               "bake": {"spektrafilm": spektrafilm_commit(), "inputGain": round(float(self.sim.gain), 6),
                        "exposureOffset": self.offset, "lab": self.lab}}
        if self.ends_settings:
            out["bake"]["ends"] = self.ends_settings
        if self.effects:
            out["effects"] = self.effects
        return out

    def summary(self):
        return f"gain {np.log2(self.sim.gain):+.3f} stops, {self.offset:+.2f} EV over Standard"


class StandardSource:
    """Core Image's default render, as measured in `standard-curve.json` (`standard.py`): Neutral
    (id `standard`) as it is, or with a `look` (Classic: `standard.Model`). Only Neutral carries
    the exposure constant (where every edit starts)."""
    kind = "standard"

    def __init__(self, entry):
        # Stops more exposure than Neutral to look as bright (Classic: its softer curve reads
        # a little brighter), folded into the input's mid-grey as a film's is.
        self.offset = entry.get("exposureOffset", 0.0)
        self.look = entry.get("look", {})
        self.model = standard.Model(json.loads(STANDARD_CURVE.read_text()), self.look)
        self.constant = entry.get("exposureConstant")

    def render(self, linear):
        return standard.encode(self.model.render(np.asarray(linear, dtype=float) * 2.0 ** self.offset))

    def table(self, n):
        return self.model.table(n)

    def grey(self, t):
        """Grey's display luminance (linear, clipped to 1) for scene light `t` stops from mid-grey:
        the curve with its black offset at the exposure constant (where edits start; the app
        takes it off before the table)."""
        return np.clip(self.model.render(logspace.grey(t), exposure=self.constant), 0, 1) @ LUMA

    def header(self):
        doc = self.model.doc
        out = {"attribution": "Measured from Core Image's default RAW render",
               "blackOffset": doc["blackOffset"],
               "bake": {"curve": STANDARD_CURVE.name, "samples": doc["samples"]}}
        if self.constant is not None:
            out["exposureConstant"] = self.constant
        if self.look:
            out["bake"]["look"] = self.look
        if self.offset:
            out["bake"]["exposureOffset"] = self.offset
        return out

    def summary(self):
        return f"black offset {self.model.doc['blackOffset']} (applied by the app), {self.offset:+.2f} EV over Neutral"


class Stock:
    """A catalog entry and what it's baked from (`kind`: film, the default, or standard)."""

    def __init__(self, stock_id):
        self.id = stock_id
        self.entry = catalog()[stock_id]
        kind = self.entry.get("kind", "film")
        self.source = {"film": FilmSource, "standard": StandardSource}[kind](self.entry)

    @property
    def kind(self):
        return self.source.kind

    def render(self, linear):
        """Display sRGB (encoded) for scene-linear sRGB light: the reference the table is checked against."""
        return self.source.render(linear)

    def table(self, n):
        return self.source.table(n)

    def header(self):
        return {"id": self.id, "name": self.entry["name"], "description": self.entry["description"],
                "kind": self.kind, "input": logspace.header(self.source.offset), "output": "sRGB",
                **self.source.header()}

    def summary(self):
        return self.source.summary()


def bake(ids, size, out):
    out.mkdir(parents=True, exist_ok=True)
    films = False
    for stock_id in ids:
        t = time.time()
        stock = Stock(stock_id)
        films |= stock.kind == "film"
        path = out / f"{stock_id}.stock"
        # A stock may need a finer table (`size` in stocks.json: Velvia's steep toe); `--size`
        # overrides it.
        n = size or stock.entry.get("size", DEFAULT_SIZE)
        stockfile.write(path, stock.header(), stock.table(n))
        print(f"{path}: {n}³, {stock.summary()}, {time.time() - t:.1f} s")
    if films:
        shutil.copy(spektrafilm_source() / "SPEKTRAFILM_LICENSE.txt", out / "SPEKTRAFILM_LICENSE.txt")


def check(ids, directory):
    worst = 0.0
    for stock_id in ids:
        header, table = stockfile.read(directory / f"{stock_id}.stock")
        stock = Stock(stock_id)
        x = patches.standard_set()
        want = stock.render(x)
        mid = header["input"]["middleGrey"]
        got = stockfile.apply(table, logspace.to_code(x, mid))
        de = patches.delta_e(want, got)
        grey = stockfile.apply(table, logspace.to_code(np.full(3, mid), mid))
        luma = colour.cctf_decoding(grey, function="sRGB") @ LUMA
        print(f"{stock_id}: {len(x)} patches, ΔE2000 mean {de.mean():.3f}, max {de.max():.3f}; "
              f"mid-grey → sRGB {grey.round(4)}, luminance {luma:.4f}")
        worst = max(worst, de.max())
    return worst


def fixture(stock_id):
    stock = Stock(stock_id)
    x = patches.standard_set()
    y = stock.render(x)
    source = "the full spektrafilm simulation" if stock.kind == "film" else "the Standard model (standard-curve.json)"
    doc = {
        "stock": stock_id,
        "about": f"Scene-linear sRGB patches and the display sRGB (encoded) {source} gives for "
                 "them. Written by `python -m filmstocks fixture` (tools/film-stocks).",
        "patches": [{"linear": [float(f"{v:.7g}") for v in a], "display": [float(f"{v:.7g}") for v in b]}
                    for a, b in zip(x, y)],
    }
    path = FIXTURES / f"stock-{stock_id}-patches.json"
    path.write_text(json.dumps(doc, indent=1) + "\n")
    print(f"{path}: {len(x)} patches")


def main():
    ap = argparse.ArgumentParser(prog="filmstocks")
    sub = ap.add_subparsers(dest="cmd", required=True)
    b = sub.add_parser("bake")
    b.add_argument("ids", nargs="*")
    b.add_argument("--size", type=int, help=f"points per side (default: the stock's, else {DEFAULT_SIZE})")
    b.add_argument("--out", type=pathlib.Path, default=STOCKS)
    c = sub.add_parser("check")
    c.add_argument("ids", nargs="*")
    c.add_argument("--dir", type=pathlib.Path, default=STOCKS)
    f = sub.add_parser("fixture")
    f.add_argument("id")
    s = sub.add_parser("standard-curve")
    s.add_argument("dir", type=pathlib.Path)
    a = ap.parse_args()
    ids = getattr(a, "ids", None) or list(catalog())
    if a.cmd == "bake":
        bake(ids, a.size, a.out)
    elif a.cmd == "check":
        if check(ids, a.dir) >= 1.0:
            sys.exit("ΔE2000 ≥ 1 on some patch")
    elif a.cmd == "fixture":
        fixture(a.id)
    else:
        doc, offsets = standard.measure(a.dir)
        standard.save(doc, STANDARD_CURVE)
        rows = standard.fidelity(doc, a.dir)
        print(f"{STANDARD_CURVE}: {len(doc['stopsIn'])} curve points, black offset {doc['blackOffset']} "
              f"(per decode {min(offsets):.6f}…{max(offsets):.6f}); model vs Core Image, ΔE2000 mean "
              f"{np.mean([r[1] for r in rows]):.2f}, worst decode {max(r[1] for r in rows):.2f}")


if __name__ == "__main__":
    main()
