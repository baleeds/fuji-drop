"""Bake and check the app's film stocks.

    python -m filmstocks bake [id …] [--size 48] [--out DIR]   write <id>.stock (default: all, into the app)
    python -m filmstocks check [id …]                           baked file vs full simulation, ΔE2000
    python -m filmstocks fixture id                             patch set for the app's StockTests

Run from tools/film-stocks with the venv active (see README).
"""
import argparse
import json
import pathlib
import shutil
import subprocess
import sys
import time

import colour
import numpy as np

from . import logspace, patches, stockfile
from .sim import LUMA, Simulation

TOOLS = pathlib.Path(__file__).resolve().parent.parent
REPO = TOOLS.parent.parent
KIT = REPO / "Packages/FujiDropKit"
STOCKS = KIT / "Sources/FujiDropKit/Resources/Stocks"
FIXTURES = KIT / "Tests/FujiDropKitTests/Fixtures"
CATALOG = TOOLS / "stocks.json"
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


def simulation(stock_id):
    entry = catalog()[stock_id]
    return entry, Simulation(entry["film"], entry.get("print"))


def bake(ids, size, out):
    commit = spektrafilm_commit()
    out.mkdir(parents=True, exist_ok=True)
    for stock_id in ids:
        t = time.time()
        entry, sim = simulation(stock_id)
        header = {
            "id": stock_id,
            "name": entry["name"],
            "description": entry["description"],
            "film": sim.film,
            "print": sim.paper,
            "input": logspace.header(),
            "output": "sRGB",
            "attribution": ATTRIBUTION,
            "bake": {"spektrafilm": commit, "inputGain": round(float(sim.gain), 6)},
        }
        path = out / f"{stock_id}.stock"
        stockfile.write(path, header, sim.table(size))
        print(f"{path}: {size}³, gain {np.log2(sim.gain):+.3f} stops, {time.time() - t:.1f} s")
    shutil.copy(spektrafilm_source() / "SPEKTRAFILM_LICENSE.txt", out / "SPEKTRAFILM_LICENSE.txt")


def check(ids, directory):
    worst = 0.0
    for stock_id in ids:
        header, table = stockfile.read(directory / f"{stock_id}.stock")
        _, sim = simulation(stock_id)
        x = patches.standard_set()
        want = sim.render(x)
        got = stockfile.apply(table, logspace.to_code(x))
        de = patches.delta_e(want, got)
        grey = stockfile.apply(table, logspace.to_code(np.full(3, logspace.MIDDLE_GREY)))
        luma = colour.cctf_decoding(grey, function="sRGB") @ LUMA
        print(f"{stock_id}: {len(x)} patches, ΔE2000 mean {de.mean():.3f}, max {de.max():.3f}; "
              f"mid-grey → sRGB {grey.round(4)}, luminance {luma:.4f} (target {logspace.MIDDLE_GREY})")
        worst = max(worst, de.max())
    return worst


def fixture(stock_id):
    _, sim = simulation(stock_id)
    x = patches.standard_set()
    y = sim.render(x)
    doc = {
        "stock": stock_id,
        "about": "Scene-linear sRGB patches and the display sRGB (encoded) the full spektrafilm "
                 "simulation gives for them. Written by `python -m filmstocks fixture` "
                 "(tools/film-stocks).",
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
    b.add_argument("--size", type=int, default=48)
    b.add_argument("--out", type=pathlib.Path, default=STOCKS)
    c = sub.add_parser("check")
    c.add_argument("ids", nargs="*")
    c.add_argument("--dir", type=pathlib.Path, default=STOCKS)
    f = sub.add_parser("fixture")
    f.add_argument("id")
    a = ap.parse_args()
    ids = getattr(a, "ids", None) or list(catalog())
    if a.cmd == "bake":
        bake(ids, a.size, a.out)
    elif a.cmd == "check":
        if check(ids, a.dir) >= 1.0:
            sys.exit("ΔE2000 ≥ 1 on some patch")
    else:
        fixture(a.id)


if __name__ == "__main__":
    main()
