"""Proof: Light adjustments as a curve on the light before the stock (log2 domain), + paper levels after."""
import numpy as np, colour, bake, bake_log
from PIL import Image
exec(open('compare.py').read().split("hand=")[0])   # read_cube, apply_cube
from spektrafilm_lut_creator.color_spaces import decode_cctf

def smooth(a, b, x):
    t = np.clip((x - a) / (b - a), 0, 1); return t * t * (3 - 2 * t)

def light_curve(stops, exposure=0, contrast=0, highlights=0, shadows=0):
    """stops = log2(x / 0.18). Returns new stops: what each tone level now puts on the film."""
    s = stops + exposure
    s = s * (1 + 0.6 * contrast)                       # contrast: steeper/flatter around mid-grey
    s = s + 1.5 * highlights * smooth(0.5, 3.0, s)     # highlights: pull down/push up the bright stops
    s = s + 1.5 * shadows * (1 - smooth(-4.0, -0.5, s)) # shadows: lift/press the dark stops
    return s

def render(lin, lut, ev, whites=0, blacks=0, **kw):
    st = np.log2(np.maximum(lin, 1e-9) / 0.18)
    edited = 0.18 * 2 ** light_curve(st + ev, **kw)
    out = apply_cube(bake_log.to_code(edited), lut)
    # Paper levels after the stock (display-referred): blacks lift/crush, whites dim/brighten.
    lo, hi = 0.06 * blacks, 1 - 0.10 * whites
    return np.clip((out - max(lo, 0)) / (hi - max(lo, 0)) * (1 - max(-lo, 0)) + max(-lo, 0), 0, 1)

def direct(lin, film, paper, ev):
    pipe, _ = bake.pipeline(film, paper); g = bake.matched_gain(pipe)
    b, w = bake.run(pipe, np.array([[[bake_log.to_lin(0.0)] * 3, [bake_log.to_lin(1.0)] * 3]]) * g)[0]
    x = np.clip(lin * 2 ** ev, bake_log.to_lin(0.0), bake_log.to_lin(1.0)) * g
    out = bake.scan(bake.run(pipe, x), b, w)
    return np.clip(bake.encode_cctf(np.clip(out, 0, None), 'sRGB'), 0, 1)

def de2000(a, b):
    la = colour.XYZ_to_Lab(colour.sRGB_to_XYZ(a)); lb = colour.XYZ_to_Lab(colour.sRGB_to_XYZ(b))
    return colour.delta_E(la, lb, method='CIE 2000')
