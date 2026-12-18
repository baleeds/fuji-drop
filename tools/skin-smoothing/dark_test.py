"""Darkness test: does the proposed version find the same blemishes in an underexposed picture?

Each everyday portrait is darkened by 1 to 4 stops, clean and with simulated sensor noise
(photon shot noise and read noise: "base ISO" about a modern APS-C or phone sensor at its lowest
ISO, "high ISO" about ISO 1600–3200 on it), and its healed area compared with the same variant's
at normal exposure: the share still found, and new heals (as a share of the original heal).

Variants: A absolute brightness constants (the first version); B relative to the face's median;
C relative to its bright skin (85th percentile, now the default); D C with the noise gate (now
the default).

    python3 dark_test.py     # a few minutes; writes out/dark_test.json
"""
import os, sys, json; sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prototype as P, cv2, numpy as np
S={x['file'][:-4]:x for x in json.load(open('samples.json'))}
REF = 0.25
def noisy(x, fw_e, rd, rng):
    e = x * fw_e
    return np.maximum((e + rng.normal(0, 1, x.shape) * np.sqrt(e + rd ** 2)) / fw_e, 0).astype(np.float32)
NOISE = {'clean': None, 'base ISO': (20000, 3), 'high ISO': (1200, 2)}
V = {'A absolute (today)': dict(rel=None, gate=False),
     'B relative, median': dict(rel=50, gate=False),
     'C relative, bright (p85)': dict(rel=85, gate=False),
     'D C + noise gate': dict(rel=85, gate=True)}
res = {}
for name in ['eyeroll-flash', 'event-candid', 'candid-office', 'moody-light']:
    rgb8 = cv2.cvtColor(cv2.imread(f'samples/{name}.jpg'), cv2.COLOR_BGR2RGB)
    fs = P.face_skin(rgb8); s = S[name]
    if 'pick' in s:
        px, py = s['pick'][0] * rgb8.shape[1], s['pick'][1] * rgb8.shape[0]
        f = min(fs, key=lambda f: (sum(f['bounds'][::2]) / 2 - px) ** 2 + (sum(f['bounds'][1::2]) / 2 - py) ** 2)
    else: f = max(fs, key=lambda f: f['width'])
    fw = f['width']; x0, y0, x1, y1 = P.crop_box(f, rgb8.shape)
    lin0 = P.srgb_to_linear(rgb8[y0:y1, x0:x1].astype(np.float32) / 255).astype(np.float32)
    skin = f['skin'][y0:y1, x0:x1]; nose = f['nose'][y0:y1, x0:x1]
    grow = cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (2 * int(fw * 0.01) + 1,) * 2)
    def heal(lin, v):
        c = V[v]
        if c['rel'] is None: toe, floor = P.TOE, 0.02
        else:
            ref = float(np.percentile(lin.mean(2)[skin > 0.5], c['rel']))
            toe, floor = P.TOE / REF * ref, 0.02 / REF * ref
        d = {}; P.smooth_proposed(lin, skin, fw, 1.0, d, avoid=nose, toe=toe, floor=floor, noise_gate=c['gate'])
        return d['heal'] > 0.3
    base = {v: heal(lin0, v) for v in V}
    A = base['A absolute (today)']
    res.setdefault('base', {})[name] = {v: (float((base[v] & A).sum() / max((base[v] | A).sum(), 1)), int(base[v].sum())) for v in V}
    rng = np.random.default_rng(1)
    for nz, model in NOISE.items():
        for st in (1, 2, 3, 4):
            dark = lin0 * 2.0 ** -st
            if model: dark = noisy(dark, *model, rng)
            for v in V:
                mk = heal(dark, v); b = base[v]
                found = (mk & b).sum() / max(b.sum(), 1)                     # of the blemishes healed when well exposed
                false = (mk & ~cv2.dilate(b.astype(np.uint8), grow).astype(bool)).sum() / max(b.sum(), 1)  # new heals, against that
                res.setdefault(f'{nz} -{st}', {}).setdefault(v, []).append((float(found), float(false)))
    print(name, 'done', flush=True)
json.dump(res, open('out/dark_test.json', 'w'), indent=1)
print('== at normal exposure: overlap with today, healed px')
for n, d in res['base'].items(): print(f'  {n:14s}', '  '.join(f'{v[:1]}: {x[0]:.2f} ({x[1]})' for v, x in d.items()))
print('== blemishes still found / false heals (share of the well-exposed heal), mean of 4 portraits')
print(f'{"":13s}' + ''.join(f'{v:>27s}' for v in V))
for k, d in res.items():
    if k == 'base': continue
    print(f'{k:13s}' + ''.join(f'{np.mean([a for a,b in d[v]]):>17.0%} / {np.mean([b for a,b in d[v]]):<7.0%}' for v in V))
