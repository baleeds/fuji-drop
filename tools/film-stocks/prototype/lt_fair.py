exec(open('lt_metrics.py').read())
from scipy.ndimage import sobel, map_coordinates, zoom as nzoom
def band_mask(L, edit): return ((L >= -4) & (L < -1)) if edit == 'sh' else (L >= 1.5)
def target_change(lin, ev, L, fn, k, edit, P0):
    g = fn(L, k if edit == 'sh' else 0, -k if edit == 'hi' else 0)
    P = Lstar(finish(lin, ev, g)); return np.mean((P - P0)[band_mask(L, edit)]), P, g
def calibrate(lin, ev, L, fn, edit, goal, P0):
    lo, hi = 0.0, 3.0
    for _ in range(14):
        k = (lo+hi)/2; d, _, _ = target_change(lin, ev, L, fn, k, edit, P0)
        if (d < goal) if edit == 'sh' else (d > goal): lo = k
        else: hi = k
    return (lo+hi)/2
def halo_index(L, P0, P):
    """Edge step change near (6-12 px) minus far (35-55 px): 0 = no halo, in L* units."""
    Lg = gaussian_filter(L, 2); gx, gy = sobel(Lg, 1), sobel(Lg, 0); mag = np.hypot(gx, gy)
    ys, xs = np.nonzero(mag > np.percentile(mag, 99.3))
    if len(ys) > 4000: s = np.random.default_rng(0).choice(len(ys), 4000, replace=False); ys, xs = ys[s], xs[s]
    nx, ny = gx[ys, xs]/mag[ys, xs], gy[ys, xs]/mag[ys, xs]
    def step(img, d0, d1):
        ds = np.arange(d0, d1+1)
        a = np.mean([map_coordinates(img, [ys + ny*d, xs + nx*d], order=1, mode='nearest') for d in ds], 0)
        b = np.mean([map_coordinates(img, [ys - ny*d, xs - nx*d], order=1, mode='nearest') for d in ds], 0)
        return a - b
    near = step(P, 6, 12) - step(P0, 6, 12); far = step(P, 35, 55) - step(P0, 35, 55)
    return np.mean(np.abs(near - far))
