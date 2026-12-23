#!/usr/bin/env python3
"""What an area tone stage controls, measured on finished pictures (Dec 21, docs/AUTO-PLAN.md,
Exposure): the iPhone's own photos against Auto's renders of the samples and the owner's edits,
by the light Auto's classifier reads. Not pairs: each set's medians, for the stage's strengths
to be tuned until Auto's match the iPhone's.

Each picture's area map: a bilateral grid (8 tiles on the long edge × 4 bins of its own
brightness, each cell its pixels' mean log luminance, the grid smoothed a little, sliced back
trilinearly), in stops from mid-grey (0.18 linear). Per picture:
- area p5 / p50 / p95 and the area range (p95 − p5): how far dark and bright areas sit apart;
- dark share: the frame in areas under −3 stops;
- detail: the spread of what the area map leaves (local contrast inside areas), stops;
- face over frame: the lightest face's skin (p95, from apple-look.json) over the area p50, stops.

Reads build/auto-data/looks/<set>/*.png (AppleLookProbeTests with LIGHTSMITH_LOOK_SAVE=1) and
build/auto-data/apple-look.json.

    .venv/bin/python -I tools/area-stats.py [sets, comma-separated]
"""
import json, os, sys
import numpy as np
from PIL import Image
from scipy import ndimage

root = os.path.join(os.path.dirname(__file__), '..', 'build', 'auto-data')
sets = sys.argv[1].split(',') if len(sys.argv) > 1 else ['iphone', 'auto-before', 'auto', 'owner']
# The latest run's, over apple-look-full.json's (a full run kept, for runs of a few variants).
looks = {}
for f in ['apple-look-full.json', 'apple-look.json']:
    if os.path.exists(os.path.join(root, f)):
        looks.update({(l['set'], l['name']): l for l in json.load(open(os.path.join(root, f)))})
TILES, BINS, LO, HI = 8, 4, -7.0, 2.5


def stops_of(png):
    rgb = np.asarray(Image.open(png).convert('RGB')).astype(np.float64) / 255
    lin = np.where(rgb <= 0.04045, rgb / 12.92, ((rgb + 0.055) / 1.055) ** 2.4)
    return np.log2(np.maximum(lin @ np.array([0.2126, 0.7152, 0.0722]), 1 / 4096) / 0.18)


def area_map(l, tiles=TILES, bins=BINS):
    h, w = l.shape
    tx, ty = (tiles, max(1, round(tiles * h / w))) if w >= h else (max(1, round(tiles * w / h)), tiles)
    yy, xx = np.mgrid[0:h, 0:w]
    gx = (xx + 0.5) / w * tx - 0.5
    gy = (yy + 0.5) / h * ty - 0.5
    gz = np.clip((l - LO) / (HI - LO), 0, 1) * bins - 0.5
    # Splat each pixel into its nearest cell; smooth; slice trilinearly.
    ix, iy, iz = (np.clip(np.rint(g), 0, n - 1).astype(int) for g, n in ((gx, tx), (gy, ty), (gz, bins)))
    s = np.zeros((ty, tx, bins)); c = np.zeros((ty, tx, bins))
    np.add.at(s, (iy, ix, iz), l); np.add.at(c, (iy, ix, iz), 1)
    s = ndimage.gaussian_filter(s, (0.7, 0.7, 0.5), mode='nearest'); c = ndimage.gaussian_filter(c, (0.7, 0.7, 0.5), mode='nearest')
    grid = s / np.maximum(c, 1e-6)
    coords = np.stack([np.clip(gy, 0, ty - 1), np.clip(gx, 0, tx - 1), np.clip(gz, 0, bins - 1)])
    return ndimage.map_coordinates(grid, coords, order=1, mode='nearest')


def face_stops(luma):
    v = luma / 100
    return np.log2(max(((v + 0.055) / 1.055) ** 2.4, 1 / 4096) / 0.18)


rows = []
for st in sets:
    folder = os.path.join(root, 'looks', st)
    for f in sorted(os.listdir(folder)):
        name = f[:-4]
        look = looks.get((st, name))
        if look is None:
            continue
        l = stops_of(os.path.join(folder, f))
        a = area_map(l)
        p5, p50, p95 = np.percentile(a, [5, 50, 95])
        rows.append(dict(set=st, name=name, light=look['light'], area=(p5, p50, p95), range=p95 - p5,
                         dark=(a < -3).mean(), detail=(l - a).std(),
                         face=face_stops(look['faceLuma']) - p50 if look.get('faceLuma') is not None else None))

json.dump(rows, open(os.path.join(root, 'area-stats.json'), 'w'), indent=1)
print('medians (count): area p5 / p50 / p95 stops, range, dark share, detail sd, face over frame (count)')
for light in ['ALL', 'shade', 'sun', 'indoor']:
    for st in sets:
        rs = [r for r in rows if r['set'] == st and (light == 'ALL' or r['light'] == light)]
        if not rs:
            continue
        med = lambda k: np.median([r[k] for r in rs])
        faces = [r['face'] for r in rs if r['face'] is not None]
        print(f"{light:7}{st:12} ({len(rs):2}) area {np.median([r['area'][0] for r in rs]):+5.2f} / {np.median([r['area'][1] for r in rs]):+5.2f} / "
              f"{np.median([r['area'][2] for r in rs]):+5.2f}  range {med('range'):4.2f}  dark {med('dark'):4.2f}  detail {med('detail'):4.2f}  "
              f"face {np.median(faces) if faces else float('nan'):+5.2f} ({len(faces)})")
    print()
