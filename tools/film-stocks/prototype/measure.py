"""Reproduces the numbers in docs/FILM-PLAN.md. Run after prep.py and after baking the Portra
LUT (see README). Each part takes a list of frame names (raws/<name>_srgb.npy):

    python measure.py exposure  DSCF2065 DSCF2977 ...   # film exposure per frame, minus DR stops
    python measure.py blends    DSCF2065 DSCF2977 DSCF3377   # global/local mixes at equal strength
    python measure.py blacks    DSCF1700 DSCF2440 DSCF2120   # black protection: none/uncapped/capped

Frame names default to the three samples in the repo.
"""
import io, sys, json
import numpy as np, rawpy
from PIL import Image
exec(open('blend.py').read())   # lt_fair → lt_metrics → localtone → tone_on_stock (LUT, render, metrics)
import prep

DR_STOPS = {'100': 0, '200': 1, '400': 2}


def film_exposure(f, half=True):
    """Film exposure (EV over the JPEG-matched decode) at which Portra's output matches the
    embedded JPEG's brightness (log-average; `half`: brighter half of the frame only)."""
    lin = load(f, 900)
    with rawpy.imread(f'raws/{f}.RAF') as r:
        th = r.extract_thumb()
    jp = Image.open(io.BytesIO(th.data)).convert('RGB'); jp.thumbnail((900, 900))
    def level(rgb_lin):
        y = np.maximum(rgb_lin @ Wt, 1e-4)
        if half: y = y[y >= np.percentile(y, 50)]
        return np.exp(np.mean(np.log(y)))
    target = level(decode_cctf(np.asarray(jp).astype(float)/255, 'sRGB'))
    lo, hi = -3.0, 4.0
    for _ in range(22):
        m = (lo + hi) / 2
        if level(decode_cctf(render(lin, LUT, m), 'sRGB')) < target: lo = m
        else: hi = m
    return m


def jpeg_gain(f):
    """The brightness gain prep.py applied (EV), recomputed."""
    with rawpy.imread(f'raws/{f}.RAF') as r:
        lin = r.postprocess(use_camera_wb=True, output_bps=16, half_size=True, no_auto_bright=True,
                            gamma=(1, 1), output_color=rawpy.ColorSpace.sRGB).astype(np.float64) / 65535
        th = r.extract_thumb()
    jpg = np.asarray(Image.open(io.BytesIO(th.data)).convert('RGB')).astype(float) / 255
    return np.log2(prep.mlog(decode_cctf(jpg, 'sRGB')) / prep.mlog(lin))


def cmd_exposure(frames):
    evs, rows = {}, []
    for f in frames:
        dr = DR_STOPS.get(''.join(c for c in prep.metadata(f'raws/{f}.RAF').get('DR', '100') if c.isdigit()), 0)
        film, g = film_exposure(f), jpeg_gain(f)
        evs[f] = round(film, 2); rows.append((f, dr, g + film))
    json.dump(evs, open('evs.json', 'w'), indent=1)   # used by render.py
    k = float(np.median([t - dr for _, dr, t in rows]))
    print(f'stock constant (median of total − DR stops): {k:.2f} EV over the LibRaw decode')
    for f, dr, t in rows:
        print(f'  {f}: DR stops {dr}, total {t:.2f}, minus DR {t - dr:.2f}, off {t - dr - k:+.2f}')


def cmd_blends(frames):
    global photos
    photos = [(f, film_exposure(f, half=False)) for f in frames]
    mixes = [('100/0 (global)', 1.0), ('66/33', 0.66), ('50/50', 0.5), ('0/100 (local)', 0.0)]
    for edit, name, goal in [('sh', 'Shadows', 8.0), ('hi', 'Highlights', -12.0)]:
        rows = {m: {'detail': [], 'spill': []} for m, _ in mixes}
        for f, ev in photos:
            lin = load(f); L = stopsmap(lin, ev); P0 = Lstar(finish(lin, ev, np.zeros_like(L)))
            t0 = P0 - gaussian_filter(P0, 1.5); other = (L >= -0.5) & (L < 1.0)
            for m, wB in mixes:
                fn = blend_fn(wB, edit); k = calibrate(lin, ev, L, fn, edit, goal, P0)
                _, P, g = target_change(lin, ev, L, fn, k, edit, P0)
                t = P - gaussian_filter(P, 1.5); sel = band_mask(L, edit)
                rows[m]['detail'].append(np.std(t[sel]) / np.std(t0[sel]))
                rows[m]['spill'].append(np.mean((P - P0)[other]))
        print(f'\n{name} (target band {goal:+.0f} L*): detail kept, mid-tones move (L*)')
        for m, _ in mixes:
            print(f"  {m:16s} {np.mean(rows[m]['detail']):.2f}  {np.mean(rows[m]['spill']):+.1f}")


CAP, WIDTH = -6.0, 2.5


def shadow_gain(L, anchor):
    g = blend_fn(0.8, 'sh')(L, 1, 0)
    if anchor is None: return g
    r = max(2, int(0.02*max(L.shape))); base = guided(L, L, r, 0.25)
    return g * smooth(anchor, anchor + WIDTH, np.minimum(L, base))


def cmd_blacks(frames):
    for f in frames:
        ev = film_exposure(f)
        lin = load(f, 900); L = stopsmap(lin, ev)
        r = max(2, int(0.02*max(L.shape))); p1 = np.percentile(guided(L, L, r, 0.25), 1)
        sel = (L > -4.5) & (L < -1.5); P0 = Lstar(finish(lin, ev, np.zeros_like(L)))
        lift = lambda a: np.mean((Lstar(finish(lin, ev, shadow_gain(L, a))) - P0)[sel])
        print(f'{f}: own black {p1:+.1f}; shadow-band lift (L*): none {lift(None):+.1f}, '
              f'uncapped {lift(p1):+.1f}, capped {lift(min(p1, CAP)):+.1f}')


if __name__ == '__main__':
    cmd, frames = sys.argv[1], sys.argv[2:] or ['DSCF2065', 'DSCF2977', 'DSCF3377']
    {'exposure': cmd_exposure, 'blends': cmd_blends, 'blacks': cmd_blacks}[cmd](frames)
