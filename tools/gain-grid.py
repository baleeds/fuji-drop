#!/usr/bin/env python3
"""Is the iPhone's local tone a bilateral grid? (Dec 21, docs/AUTO-PLAN.md, Exposure.)

On build/gain-map/ (IPhoneGainMapProbeTests): what one global curve leaves of the iPhone's output
(stops) is fitted by a gain per cell of a grid, tiles across the frame by bins of the scene's
brightness, each pixel's gain blended trilinearly from its cells, the cells held smooth. Scored
on pixels kept out of the fit (alternate 48 px blocks). Bins 1 is a plain smooth gain map, the
control: what the brightness axis adds is the bilateral part. Scored twice: against all that's
left, and against it smoothed at 1 % of the long edge (object-scale, without the registration's
and the sharpening's pixel-scale part).

    .venv/bin/python -I tools/gain-grid.py [build/gain-map]
"""
import json, os, sys
import numpy as np
from PIL import Image
from scipy import ndimage, sparse
from scipy.sparse.linalg import lsqr

folder = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(__file__), '..', 'build', 'gain-map')
meta = json.load(open(os.path.join(folder, 'meta.json')))
w, h = meta['width'], meta['height']
L = max(w, h)
scene = np.fromfile(os.path.join(folder, 'scene.f32'), dtype=np.float32).reshape(h, w).astype(np.float64)
x = np.log2(np.maximum(scene, 1e-5))

rgb = np.asarray(Image.open(os.path.join(folder, sys.argv[2] if len(sys.argv) > 2 else 'iphone.png')).convert('RGB')).astype(np.float64) / 255
lin = np.where(rgb <= 0.04045, rgb / 12.92, ((rgb + 0.055) / 1.055) ** 2.4)
y = np.log2(np.maximum(lin @ np.array([0.2126, 0.7152, 0.0722]), 1e-5))

cover = np.asarray(Image.open(os.path.join(folder, 'cover.png')).convert('L')) > 250
edges = ndimage.gaussian_gradient_magnitude(ndimage.gaussian_filter(x, 1.0), 1.0)
near_edge = ndimage.binary_dilation(edges > 0.25, iterations=3)
valid = (cover & ~near_edge & (scene < np.percentile(scene, 99.8) * 0.95) & (scene > np.percentile(scene, 0.5))
         & (rgb.max(axis=2) < 0.985) & (y > np.log2(0.002)))

# The global curve, as tools/gain-map.py fits it.
bins = np.arange(np.floor(x[valid].min()), np.ceil(x[valid].max()) + 0.125, 0.125)
idx = np.digitize(x[valid], bins)
centres, meds = [], []
for i in np.unique(idx):
    sel = idx == i
    if sel.sum() >= 150:
        centres.append(x[valid][sel].mean()); meds.append(np.median(y[valid][sel]))
meds = np.maximum.accumulate(np.array(meds))
r = y - np.interp(x, centres, meds)
# Left out too: pixels that disagree with their neighbourhood (parallax at edges the edge mask
# missed) or sit over 2 stops off the curve (the screens, whose content changed between shots).
# Without this 1 % of pixels past ±4 stops made most of the variance; the wall's own spread is
# 0.03 stops.
valid &= (np.abs(r - ndimage.median_filter(np.where(valid, r, 0), 7)) < 0.4) & (np.abs(r) < 2)


def smooth(v, sigma):
    num = ndimage.gaussian_filter(np.where(valid, v, 0), sigma)
    return num / np.maximum(ndimage.gaussian_filter(valid.astype(np.float64), sigma), 1e-6)


r_obj = smooth(r, 0.01 * L)
yy, xx = np.mgrid[0:h, 0:w]
held = ((yy // 48 + xx // 48) % 2 == 1)
lo, hi = np.percentile(x[valid], [0.5, 99.5])

# A subsample of the fit's pixels (every 3rd) keeps the solve quick.
fit_px = valid & ~held & ((yy % 3 == 0) & (xx % 3 == 0))
test_px = valid & held


def weights(tiles, nbins, mask):
    """Each masked pixel's trilinear weights over the grid's cells (row: pixel, column: cell)."""
    tx = tiles if w >= h else max(1, round(tiles * w / h))
    ty = max(1, round(tiles * h / w)) if w >= h else tiles
    px, py, pz = xx[mask], yy[mask], x[mask]
    gx = np.clip((px + 0.5) / w * tx - 0.5, 0, tx - 1)
    gy = np.clip((py + 0.5) / h * ty - 0.5, 0, ty - 1)
    gz = np.clip((pz - lo) / (hi - lo) * nbins - 0.5, 0, nbins - 1) if nbins > 1 else np.zeros_like(pz)
    rows, cols, vals = [], [], []
    n = len(px)
    for dx in (0, 1):
        ix = np.minimum(np.floor(gx).astype(int) + dx, tx - 1); fx = 1 - np.abs(gx - (np.floor(gx) + dx))
        for dy in (0, 1):
            iy = np.minimum(np.floor(gy).astype(int) + dy, ty - 1); fy = 1 - np.abs(gy - (np.floor(gy) + dy))
            for dz in (0, 1) if nbins > 1 else (0,):
                iz = np.minimum(np.floor(gz).astype(int) + dz, nbins - 1); fz = 1 - np.abs(gz - (np.floor(gz) + dz)) if nbins > 1 else 1
                rows.append(np.arange(n)); cols.append((iy * tx + ix) * nbins + iz); vals.append(np.clip(fx * fy * fz, 0, 1))
    m = sparse.csr_matrix((np.concatenate(vals), (np.concatenate(rows), np.concatenate(cols))), shape=(n, tx * ty * nbins))
    return m, (tx, ty, nbins)


def smoothness(shape, strength):
    """Differences between neighbouring cells, each axis."""
    tx, ty, nb = shape
    idx = np.arange(tx * ty * nb).reshape(ty, tx, nb)
    rows = []
    for a, b in [(idx[:, :-1, :], idx[:, 1:, :]), (idx[:-1, :, :], idx[1:, :, :]), (idx[:, :, :-1], idx[:, :, 1:])]:
        a, b = a.ravel(), b.ravel()
        if len(a):
            k = len(a)
            rows.append(sparse.csr_matrix((np.r_[np.ones(k), -np.ones(k)], (np.r_[np.arange(k), np.arange(k)], np.r_[a, b])), shape=(k, tx * ty * nb)))
    return sparse.vstack(rows) * strength if rows else None


def fit(tiles, nbins, strength=3.0):
    A, shape = weights(tiles, nbins, fit_px)
    D = smoothness(shape, strength * np.sqrt(A.shape[0] / A.shape[1]) * 0.05)
    M = sparse.vstack([A, D]) if D is not None else A
    b = np.r_[r[fit_px], np.zeros(M.shape[0] - A.shape[0])]
    g = lsqr(M, b, atol=1e-8, btol=1e-8, iter_lim=4000)[0]
    T, _ = weights(tiles, nbins, test_px)
    pred = T @ g
    full = r[test_px]; obj = r_obj[test_px]
    return 1 - (full - pred).var() / full.var(), 1 - (obj - pred).var() / obj.var(), g, shape


print(f"left after the global curve, held-out pixels: sd {r[test_px].std():.3f} stops; object-scale (1 %) sd {r_obj[test_px].std():.3f}")
print("explained on held-out pixels (all that's left | object-scale):")
best = None
for tiles in (4, 8, 16, 32):
    line = f"  {tiles:2d} tiles:"
    for nbins in (1, 4, 8, 16):
        a, o, g, shape = fit(tiles, nbins)
        line += f"   bins {nbins:2d} {100 * a:5.1f}% | {100 * o:5.1f}%"
        if best is None or o > best[0]: best = (o, tiles, nbins, g, shape)
    print(line, flush=True)

# The best grid's gain over the frame, and how fast it changes with the scene's brightness
# (stops of gain per stop of scene: under 0 lowers fine contrast, as a local Shadows does).
o, tiles, nbins, g, shape = best
A, _ = weights(tiles, nbins, valid)
pred = np.full((h, w), np.nan); pred[valid] = A @ g
print(f"\nbest: {tiles} tiles × {nbins} bins, object-scale {100 * o:.1f}%")
tx, ty, nb = shape
G = g.reshape(ty, tx, nb)
if nb > 1:
    step = (hi - lo) / nb
    slopes = np.diff(G, axis=2) / step
    print(f"  gain's slope with scene brightness, stops per stop: p5 {np.percentile(slopes, 5):+.2f}, p50 {np.percentile(slopes, 50):+.2f}, p95 {np.percentile(slopes, 95):+.2f}")
print(f"  gain over the frame: p5 {np.nanpercentile(pred, 5):+.2f}, p50 {np.nanpercentile(pred, 50):+.2f}, p95 {np.nanpercentile(pred, 95):+.2f} stops")
t = np.clip(np.nan_to_num(pred) / 1.0, -1, 1)
img = np.stack([np.clip(1 + np.minimum(t, 0), 0, 1), 1 - np.abs(t), np.clip(1 - np.maximum(t, 0), 0, 1)], -1) * 0.85 + 0.15
img[~valid] = 0.25
pic = np.asarray(Image.open(os.path.join(folder, 'iphone.png')).convert('RGB'))
Image.fromarray(np.concatenate([pic, (img * 255).astype(np.uint8)], 1)).save(os.path.join(folder, 'grid.png'))
print('map:', os.path.join(folder, 'grid.png'))
