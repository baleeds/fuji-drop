#!/usr/bin/env python3
"""How a picture tones a scene beyond one global curve (Dec 21, docs/AUTO-PLAN.md, Exposure).

Reads build/gain-map/ (IPhoneGainMapProbeTests: the X-T1's linear luminance and, in its frame,
the iPhone's picture and Auto's render). For each picture: the best single global curve from
scene stops to output stops (medians per bin), what's left (the local gain map, in stops), how
that splits by scale, and how much of the scene's fine contrast survives. Writes maps.png.

    .venv/bin/python -I tools/gain-map.py [build/gain-map]
"""
import json, os, sys
import numpy as np
from PIL import Image
from scipy import ndimage

folder = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(__file__), '..', 'build', 'gain-map')
meta = json.load(open(os.path.join(folder, 'meta.json')))
w, h = meta['width'], meta['height']
scene = np.fromfile(os.path.join(folder, 'scene.f32'), dtype=np.float32).reshape(h, w).astype(np.float64)


def linear_luma(name):
    rgb = np.asarray(Image.open(os.path.join(folder, name)).convert('RGB')).astype(np.float64) / 255
    lin = np.where(rgb <= 0.04045, rgb / 12.92, ((rgb + 0.055) / 1.055) ** 2.4)
    return lin @ np.array([0.2126, 0.7152, 0.0722]), rgb.max(axis=2)


cover = np.asarray(Image.open(os.path.join(folder, 'cover.png')).convert('L')) > 250
x = np.log2(np.maximum(scene, 1e-5))
# Away from strong edges (the frames' parallax and the registration's few pixels), and not
# clipped or black in the scene.
edges = ndimage.gaussian_gradient_magnitude(ndimage.gaussian_filter(x, 1.0), 1.0)
near_edge = ndimage.binary_dilation(edges > 0.25, iterations=3)
clip = np.percentile(scene, 99.8)
base_valid = cover & ~near_edge & (scene < clip * 0.95) & (scene > np.percentile(scene, 0.5))


def smooth(r, valid, sigma):
    """Normalised (masked) Gaussian: the map's local mean where it's measured."""
    num = ndimage.gaussian_filter(np.where(valid, r, 0), sigma)
    den = ndimage.gaussian_filter(valid.astype(np.float64), sigma)
    return num / np.maximum(den, 1e-6)


def analyse(name):
    out_lin, out_max = linear_luma(name)
    valid = base_valid & (out_max < 0.985) & (out_lin > 0.002)
    y = np.log2(np.maximum(out_lin, 1e-5))
    # The global curve: medians per 1/8 stop, made non-decreasing, interpolated.
    bins = np.arange(np.floor(x[valid].min()), np.ceil(x[valid].max()) + 0.125, 0.125)
    idx = np.digitize(x[valid], bins)
    centres, meds = [], []
    for i in np.unique(idx):
        sel = idx == i
        if sel.sum() >= 150:
            centres.append(x[valid][sel].mean()); meds.append(np.median(y[valid][sel]))
    meds = np.maximum.accumulate(np.array(meds))
    g = np.interp(x, centres, meds)
    r = y - g
    total = y[valid].var()
    explained = 1 - r[valid].var() / total
    # The residual by scale: bands between Gaussian smoothings (fractions of the long edge).
    L = max(w, h)
    fracs = [0.0, 0.005, 0.01, 0.02, 0.05, 0.1, 0.2, 0.4]
    levels = [r] + [smooth(r, valid, f * L) for f in fracs[1:]]
    bands = []
    for a, b, fa, fb in zip(levels, levels[1:], fracs, fracs[1:]):
        bands.append((fa, fb, (a - b)[valid].var()))
    bands.append((fracs[-1], None, (levels[-1] - levels[-1][valid].mean())[valid].var()))
    # Fine contrast kept: detail (under 2 % of the long edge) in the output against the
    # scene's through the curve's slope there.
    dg = np.gradient(np.array(meds), np.array(centres))
    local_slope = np.interp(x, centres, dg)
    sig = 0.02 * L
    dx = (x - smooth(x, valid, sig)) * local_slope
    dy = y - smooth(y, valid, sig)
    keep = valid & (np.abs(dx) < 2)
    kept = (dx[keep] * dy[keep]).sum() / (dx[keep] ** 2).sum()
    return dict(name=name, r=r, valid=valid, explained=explained, total=total, residual=r[valid].var(),
                bands=bands, kept=kept, curve=(centres, meds), smooth=levels)


results = [analyse('iphone.png'), analyse('auto.png')]
for res in results:
    print(f"\n{res['name']}: global curve explains {100 * res['explained']:.1f}% of the output's variance "
          f"(output sd {np.sqrt(res['total']):.2f} stops, left after the curve sd {np.sqrt(res['residual']):.2f})")
    tot = sum(b[2] for b in res['bands'])
    for fa, fb, v in res['bands']:
        label = f"{100 * fa:4.1f}–{100 * fb:4.1f}%" if fb is not None else f"   >{100 * fa:4.0f}%"
        print(f"   scale {label} of the long edge: sd {np.sqrt(v):.3f} stops, {100 * v / tot:5.1f}% of what's left")
    print(f"   fine contrast kept (detail under 2%, through the curve): {res['kept']:.2f}")
    for k in [4, 5]:  # 5 % and 10 % smoothings
        m = res['smooth'][k][res['valid']]
        print(f"   map smoothed at {[0,0.5,1,2,5,10,20,40][k]}%: p5 {np.percentile(m, 5):+.2f}, p50 {np.percentile(m, 50):+.2f}, p95 {np.percentile(m, 95):+.2f} stops")

# The maps: each picture's gain beyond its curve, smoothed at 1 % (blue darker, red brighter,
# ±1 stop), and where it's measured.
def colour(m, valid):
    t = np.clip(m / 1.0, -1, 1)
    rgb = np.stack([np.clip(1 + np.minimum(t, 0), 0, 1), 1 - np.abs(t), np.clip(1 - np.maximum(t, 0), 0, 1)], -1)
    rgb = rgb * 0.85 + 0.15
    rgb[~valid] = 0.25
    return (rgb * 255).astype(np.uint8)


rows = []
for res in results:
    pic = np.asarray(Image.open(os.path.join(folder, res['name'])).convert('RGB'))
    rows.append(np.concatenate([pic, colour(res['smooth'][2], res['valid'])], 1))
Image.fromarray(np.concatenate(rows, 0)).resize((w, h)).save(os.path.join(folder, 'maps.png'))
c, m = results[0]['curve']; ca, ma = results[1]['curve']
print('\ncurves (scene stops → output stops), iPhone | Auto:')
lo, hi = np.percentile(x[base_valid], [1, 99])
print(f'   (scene stops relative to mid-grey 0.18; the scene runs {lo - np.log2(0.18):+.1f} to {hi - np.log2(0.18):+.1f})')
for s in np.arange(np.ceil(lo), hi + 0.01, 0.5):
    print(f"   {s - np.log2(0.18):+.1f}: {np.interp(s, c, m) - np.log2(0.18):+.2f} | {np.interp(s, ca, ma) - np.log2(0.18):+.2f}")
print('maps:', os.path.join(folder, 'maps.png'))
