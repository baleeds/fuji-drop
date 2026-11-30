import numpy as np
from scipy.ndimage import uniform_filter, gaussian_filter, zoom
exec(open('tone_on_stock.py').read())
Wt = np.array([0.2126, 0.7152, 0.0722])
LUT = read_cube('baked/portra400_log48.cube')

def guided(I, p, r, eps):
    f = lambda a: uniform_filter(a, size=2*r+1, mode='reflect')
    mI, mp = f(I), f(p); cov = f(I*p) - mI*mp; var = f(I*I) - mI*mI
    a = cov/(var+eps); b = mp - a*mI
    return f(a)*I + f(b)

def stopsmap(lin, ev):
    return np.log2(np.maximum((lin*2**ev) @ Wt, 1e-6)/0.18)

def w_shadow(L): return 1 - smooth(-4.5, -0.5, L)
def w_high(L): return smooth(0.3, 3.0, L)

# Each method returns a gain map in stops (applied to the light before the stock).
def gain_global_naive(L, sh, hi):   # the first prototype
    return light_curve(L, shadows=sh, highlights=hi) - L
def gain_global_good(L, sh, hi):    # smooth lift/compress, slope-limited: Y' = Y(1 + a k/(Y+k))
    Y = 0.18*2**L
    g = np.zeros_like(L)
    if sh: k = 0.18*2**-2.0; a = 2**(1.6*sh) - 1; g += np.log2(1 + a*k/(Y + k))
    if hi: k = 0.18*2**1.0;  a = 2**(-1.4*hi) - 1; g -= np.log2(1 + a*Y/(Y + k)*0 + a*(Y/(Y+k)))
    return g
def gain_local(L, sh, hi, frac=0.02):
    r = max(2, int(frac*max(L.shape))); base = guided(L, L, r, 0.25)
    return 1.6*sh*w_shadow(base) + 1.4*hi*w_high(base)
def gain_multiscale(L, sh, hi):
    bases = [guided(L, L, max(2, int(f*max(L.shape))), 0.25) for f in (0.01, 0.04, 0.12)]
    base = 0.5*bases[0] + 0.3*bases[1] + 0.2*bases[2]
    return 1.6*sh*w_shadow(base) + 1.4*hi*w_high(base)

METHODS = {'A global (first try)': gain_global_naive, 'B global (well designed)': gain_global_good,
           'C local (single scale)': gain_local, 'D local (multi-scale)': gain_multiscale}

def finish(lin, ev, g):
    return render(lin*(2**g)[..., None], LUT, ev)

def disp_stops(rgb):
    return np.log2(np.maximum(rgb @ Wt, 1e-4))

def texture(Ld, sigma=1.5):
    return Ld - gaussian_filter(Ld, sigma)
