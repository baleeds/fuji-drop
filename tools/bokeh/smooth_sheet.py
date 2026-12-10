"""Lens Blur prototype, smoothing (docs/BOKEH-PLAN.md, step 1): the bokeh already in a photo made
smoother, the added blur following the blur already there. One photo and its subject matte in, a
contact sheet out.

    python3 tools/bokeh/smooth_sheet.py PHOTO MATTE [--strength 1] [--out build/bokeh] [--name N]

Columns:

1. Original.
2. The defocus map: the blur already there (σ, px at 1500 px), measured at edges
   (Zhuo & Sim 2011) and spread along the picture's edges. Black is in focus.
3. The first plan's v1 (`contact_sheet.py`): one amount everywhere, faded from the feet.
4. Uniform: a soft kernel of one size (the mean of column 5's) on the background, gathered from
   the background only.
5. Scaled to the defocus map, a flat disc: the added blur ∝ the blur already there, gathered only
   from what's out of focus.
6. Scaled, the soft kernel (no rim).
7. + noise put back = the new v1.

Rows: the whole frame, the subject's head, the brightest part of the background.
"""
import argparse
import os

import cv2
import numpy as np
from scipy import ndimage

from contact_sheet import (LONG_EDGE, RADIUS_AT_ONE, gather, load, luma, noise, sheet, smoothstep, srgb_decode,
                           srgb_encode, variants, weights)

SIGMA0 = 1.0       # the re-blur, px
SIGMA_MAX = 24.0   # the most blur measured, px
STOP = np.sqrt(3)  # added σ that doubles the blur there (Gaussians add in quadrature)
SLICES = 8
CRISP_GRADIENT = 0.04  # a full-size edge this strong (luma per px) ...
CRISP_SIGMA = 1.2      # ... and this sharp (σ, px) is in focus
CRISP_REACH = 6.0      # px round each crisp edge counted as in focus
SHARP_MIN = 12         # an in-focus area narrower than twice this (px), inside blur, is blurred too


# Kernels

def flat(r):
    n = int(np.ceil(r)) + 1
    y, x = np.mgrid[-n:n + 1, -n:n + 1]
    k = np.clip(r + 0.5 - np.hypot(x, y), 0, 1)
    return k / k.sum()


def soft(r):
    """Round, no rim, its edge rolled off: cos² over the radius. σ ≈ 0.36 r."""
    n = int(np.ceil(r)) + 1
    y, x = np.mgrid[-n:n + 1, -n:n + 1]
    d = np.hypot(x, y) / max(r, 0.5)
    k = np.where(d < 1, np.cos(d * np.pi / 2) ** 2, 0)
    return k / k.sum()


# σ of each kernel per unit radius, so a radius can be asked for by the σ it adds.
FLAT_SIGMA, SOFT_SIGMA = 0.5, 0.36


# The defocus map

def guided(I, p, r, eps):
    box = lambda x: ndimage.uniform_filter(x, 2 * r + 1)
    mi, mp = box(I), box(p)
    a = (box(I * p) - mi * mp) / (box(I * I) - mi * mi + eps)
    b = mp - a * mi
    return box(a) * I + box(b)


def defocus(img, a):
    """σ of the blur already there, px. Read at edges (the gradient ratio after a re-blur of σ₀),
    at several scales: the picture shrunk 1, 2, 4 and 8 times, each reading kept where its blur is
    in the range that scale measures well (σ₀ to 2σ₀ there; at full size anything up to 2 px), so a
    soft edge is read where it's an edge at all. Edges of the subject's matte are left out: the
    step from a sharp subject to a soft background reads as sharp, and would keep the background
    round the subject from being smoothed."""
    g = luma(img)
    h, w = g.shape
    num, conf = np.zeros_like(g), np.zeros_like(g)
    crisp = np.zeros_like(g)
    matte_edge = ndimage.binary_dilation((a > 0.02) & (a < 0.98), iterations=4).astype(np.float32)
    for k, lo, hi, floor in ((1, 0.0, 2.0, 0.03), (2, 1.0, 2.0, 0.02), (4, 1.0, 2.0, 0.02), (8, 1.0, 3.0, 0.02)):
        size = (max(w // k, 8), max(h // k, 8))
        gk = cv2.resize(g, size, interpolation=cv2.INTER_AREA) if k > 1 else g
        ek = cv2.resize(matte_edge, size, interpolation=cv2.INTER_AREA) if k > 1 else matte_edge
        gy, gx = np.gradient(gk)
        by, bx = np.gradient(ndimage.gaussian_filter(gk, SIGMA0))
        m0, m1 = np.hypot(gx, gy), np.hypot(bx, by)
        edges = cv2.Canny((np.clip(gk, 0, 1) * 255).astype(np.uint8), 20, 50) > 0
        ratio = m0 / np.maximum(m1, 1e-6)
        sk = SIGMA0 / np.sqrt(np.maximum(ratio ** 2 - 1, 1e-6))
        ok = edges & (ek < 0.01) & (m0 > floor) & (ratio > 1.0) & (sk >= lo) & (sk <= hi)
        if k == 1:
            # Strong, crisp edges at full size: defocus can't make them, so they're in focus.
            crisp = (edges & (ek < 0.01) & (m0 > CRISP_GRADIENT) & (sk < CRISP_SIGMA)).astype(np.float64)
        c = (m0 * ok).astype(np.float32)
        full = lambda x: cv2.resize(x.astype(np.float32), (w, h), interpolation=cv2.INTER_LINEAR) if k > 1 else x
        num += full(c * sk * k)
        conf += full(c)
    sure = conf > 1e-4
    sigma = np.where(sure, num / np.maximum(conf, 1e-9), 0)
    # Spread: the background's readings over the background, the subject's over the subject
    # (normalized convolution), a wide pass filling what the narrow one doesn't reach, then along
    # the picture's edges.
    # Where crisp edges are dense, it's in focus whatever the coarser scales read (their bark,
    # leaves or fabric averaged into soft-looking edges).
    focus = 1 - smoothstep(ndimage.gaussian_filter(crisp, CRISP_REACH), 0.01, 0.05)
    out = np.zeros_like(g)
    for i, part in enumerate((1 - a, a)):
        c = conf * part
        # From near to far: each pass where the one before had nothing in reach, then the
        # part's own mean where even the widest has none (a large flat area: water, a wall).
        spread = np.full_like(g, (sigma * c).sum() / max(c.sum(), 1e-9))
        for r in (150, 40, 8):
            k = gauss2d(r) if r < 60 else None
            if k is None:
                den = ndimage.gaussian_filter(c[::8, ::8], r / 8)
                est = ndimage.gaussian_filter((sigma * c)[::8, ::8], r / 8) / np.maximum(den, 1e-9)
                den = cv2.resize(den.astype(np.float32), (w, h)) * 64
                est = cv2.resize(est.astype(np.float32), (w, h))
            else:
                est = gather(sigma[..., None], c, k)[..., 0]
                den = ndimage.gaussian_filter(c, r)
            trust = smoothstep(den / max(c.mean(), 1e-9), 0.02, 0.3)
            spread = spread + (est - spread) * trust
        spread *= focus
        if i == 0:
            # Outside the subject, sharp only in areas of some size: depth changes smoothly but at
            # an object's edge, so thin sharp things inside blur (a garland's twigs, high-contrast
            # and sharpened in camera) are read wrong, not in focus. A closing: max then min.
            spread = ndimage.grey_closing(spread, size=2 * SHARP_MIN + 1)
        out += spread * part
    return np.clip(guided(g, out, 12, 1e-3), 0, SIGMA_MAX), sure


def gauss2d(sigma):
    n = int(np.ceil(3 * sigma))
    y, x = np.mgrid[-n:n + 1, -n:n + 1]
    k = np.exp(-(x * x + y * y) / (2 * sigma * sigma))
    return k / k.sum()


# Smoothing

def smoothed(lin, w, radius, kernel, slices=SLICES):
    """`lin` gathered by `w` with a kernel of `radius` (px, per pixel), from `slices` fixed ones."""
    rmax = max(float(radius.max()), 1)
    out = [lin]
    for i in range(1, slices + 1):
        k = kernel(rmax * i / slices)
        # Where nothing out of focus is in reach, the pixel keeps its own colour.
        reach = smoothstep(ndimage.convolve(w, k, mode="constant") if k.shape[0] < 9 else
                           __import__("scipy.signal").signal.fftconvolve(w, k, mode="same"), 0.002, 0.02)[..., None]
        out.append(lin + (gather(lin, w, k) - lin) * reach)
    s = np.clip(radius / rmax, 0, 1) * slices
    lo = np.clip(np.floor(s).astype(int), 0, slices - 1)
    t = (s - lo)[..., None]
    stack = np.stack(out)
    yy, xx = np.indices(radius.shape)
    return stack[lo, yy, xx] * (1 - t) + stack[lo + 1, yy, xx] * t


def false_colour(sigma):
    t = np.clip(sigma / SIGMA_MAX, 0, 1)[..., None]
    lo, mid, hi = np.array([0.0, 0.0, 0.0]), np.array([0.1, 0.35, 0.9]), np.array([1.0, 0.85, 0.2])
    return np.where(t < 0.5, lo + (mid - lo) * t * 2, mid + (hi - mid) * (t - 0.5) * 2)


def panels(img, a, strength, rng):
    lin = srgb_decode(img)
    A = a[..., None]
    sigma, sure = defocus(img, a)
    cap = RADIUS_AT_ONE * LONG_EDGE
    added = strength * STOP * sigma           # the σ to add
    bg = 1 - a
    # Gathered only from what's out of focus in the background, choked.
    w = ndimage.grey_erosion(bg * smoothstep(sigma, 0.6, 1.6), size=5)

    out = {"1  Original": img}
    shown = false_colour(sigma)
    shown[sure] = 0.5 * shown[sure] + 0.5  # the edge readings, lighter
    out["2  Defocus map"] = shown
    first, _ = variants(img, a, strength, rng)
    out["3  First plan's v1"] = first["8  + noise back = v1"]

    r_flat = np.clip(added / FLAT_SIGMA, 0, cap)
    r_soft = np.clip(added / SOFT_SIGMA, 0, cap)
    mean_soft = float((r_soft * bg).sum() / max(bg.sum(), 1))
    uniform = gather(lin, weights(a), soft(max(mean_soft, 1)))
    out["4  Uniform, soft"] = srgb_encode(A * lin + (1 - A) * uniform)
    out["5  Scaled, flat disc"] = srgb_encode(A * lin + (1 - A) * smoothed(lin, w, r_flat, flat))
    scaled = A * lin + (1 - A) * smoothed(lin, w, r_soft, soft)
    out["6  Scaled, soft"] = srgb_encode(scaled)
    n, sd = noise(img, a, rng)
    amount = (1 - A) * smoothstep(r_soft, 0, 6)[..., None]
    out["7  + noise = new v1"] = np.clip(out["6  Scaled, soft"] + amount * n, 0, 1)
    info = dict(mean_sigma=float((sigma * bg).sum() / max(bg.sum(), 1)), mean_r=mean_soft, noise=sd,
                edges=int(sure.sum()))
    return out, info


def main():
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("photo")
    p.add_argument("matte")
    p.add_argument("--strength", type=float, default=1.0)
    p.add_argument("--out", default="build/bokeh")
    p.add_argument("--name")
    args = p.parse_args()
    os.makedirs(args.out, exist_ok=True)
    name = args.name or os.path.splitext(os.path.basename(args.photo))[0]
    img, a = load(args.photo, args.matte)
    out, info = panels(img, a, args.strength, np.random.default_rng(1))
    title = ("%s · Lens Blur %.1f · background blur already there σ %.1f px · soft kernel mean radius %.0f px "
             "at %d px · %d edge readings" % (name, args.strength, info["mean_sigma"], info["mean_r"], LONG_EDGE,
                                              info["edges"]))
    path = os.path.join(args.out, f"{name}-smooth.jpg")
    sheet(out, a, title, path, tile=360)
    print(path, "·", title)


if __name__ == "__main__":
    main()
