"""Lens Blur prototype (docs/BOKEH-PLAN.md, step 1): one photo and its subject matte in, a contact
sheet out, with the plan's steps added one at a time, left to right, so each one's worth can be
judged on its own.

    python3 tools/bokeh/contact_sheet.py PHOTO MATTE [--strength 1] [--lama lama_fp32.onnx]

PHOTO is a JPEG/PNG (decoded from sRGB) or a RAF (linear from LibRaw via rawpy). MATTE is the
subject's alpha, white = subject (the app's Subject matte, or any matting tool's), any size.

Columns, each the one before plus one step:

1. Original.
2. Plain Gaussian: the whole picture blurred on sRGB values, under the inverted matte.
3. Background only: blur(img · w) / blur(w), so the subject isn't gathered (no halo).
4. Round disc instead of a Gaussian, the same size (σ = r / 2).
5. Linear light, highlights lifted before blurring (bright points become discs).
6. Hair: the subject's colour recovered under the part-transparent matte, so the sharp
   background no longer shows through it.
7. Fade from the subject's base (v1's stand-in for depth): ground at the feet stays sharp.
8. Noise put back on the blurred area. This is v1.

With --lama, a second sheet (`-fill`) at twice the strength compares v1 with v1 plus a LaMa fill
behind the subject (v1.5), the plan's open question.

Rows: the whole frame, the subject's head (the edge), the brightest part of the background.
Written to build/bokeh/. Everything is done at the reference size, 1500 px on the long edge.
"""
import argparse
import os

import numpy as np
from PIL import Image, ImageDraw, ImageFont
from scipy import ndimage
from scipy.signal import fftconvolve

LONG_EDGE = 1500
RADIUS_AT_ONE = 0.03  # disc radius at strength 1, as a fraction of the long edge
SLICES = 6  # strength slices for the fade


# Colour

def srgb_decode(v):
    return np.where(v <= 0.04045, v / 12.92, ((v + 0.055) / 1.055) ** 2.4)


def srgb_encode(v):
    v = np.clip(v, 0, 1)
    return np.where(v <= 0.0031308, v * 12.92, 1.055 * v ** (1 / 2.4) - 0.055)


def luma(img):
    return img @ np.array([0.2126, 0.7152, 0.0722])


def smoothstep(x, a, b):
    t = np.clip((x - a) / (b - a), 0, 1)
    return t * t * (3 - 2 * t)


# Loading

def load(photo, matte_path):
    """The photo as sRGB-encoded 0…1 (and linear, with headroom when it's a RAF), and the matte, at
    the reference size."""
    if photo.lower().endswith(".raf"):
        import rawpy
        with rawpy.imread(photo) as raw:
            rgb = raw.postprocess(gamma=(1, 1), no_auto_bright=True, output_bps=16, use_camera_wb=True,
                                  highlight_mode=rawpy.HighlightMode.Blend)
        lin = rgb.astype(np.float64) / 65535
        im = Image.fromarray((srgb_encode(lin) * 255).astype(np.uint8))
    else:
        im = Image.open(photo).convert("RGB")
    s = LONG_EDGE / max(im.size)
    size = (round(im.width * s), round(im.height * s))
    img = np.asarray(im.resize(size, Image.LANCZOS), dtype=np.float64) / 255
    a = np.asarray(Image.open(matte_path).convert("L").resize(size, Image.LANCZOS), dtype=np.float64) / 255
    return img, a


# Blurs

def disc(r, ring=0.15):
    """A round aperture: flat, a little brighter at the rim, antialiased over a pixel."""
    n = int(np.ceil(r)) + 1
    y, x = np.mgrid[-n:n + 1, -n:n + 1]
    d = np.hypot(x, y)
    k = np.clip(r + 0.5 - d, 0, 1) * (1 + ring * (d / max(r, 1)) ** 4)
    return k / k.sum()


def gaussian(r):
    sigma = r / 2  # a disc of radius r has σ = r / 2 along each axis
    n = int(np.ceil(3 * sigma))
    y, x = np.mgrid[-n:n + 1, -n:n + 1]
    k = np.exp(-(x * x + y * y) / (2 * sigma * sigma))
    return k / k.sum()


def conv(img, k):
    if img.ndim == 2:
        return fftconvolve(img, k, mode="same")
    return np.stack([fftconvolve(img[..., c], k, mode="same") for c in range(img.shape[2])], -1)


def gather(img, w, k):
    """Weighted average of `img` over the kernel, counting each pixel by `w`. Outside the frame
    counts zero, so the edges need no padding."""
    num = conv(img * w[..., None], k)
    den = conv(w, k)
    return num / np.maximum(den, 1e-6)[..., None]


# The steps

def weights(a, choke_px=2):
    """Background weights: the inverted matte, choked so no subject edge is gathered."""
    w = 1 - a
    return ndimage.grey_erosion(w, size=2 * choke_px + 1)


def lift(lin, r, gain=4.0):
    """Points of light given back the energy clipping took: up to `gain` × at clipped white, but
    only where the bright area is small next to the disc. A bright area as big as the disc (a white
    wall, a shirt) blurs into itself and keeps its level, so lifting it only blows it out; a lamp
    or a glint spreads over dark surroundings and needs the energy to stay bright."""
    l = srgb_encode(luma(lin))
    bright = smoothstep(l, 0.95, 1.0)  # clipped, or nearly: below that the value is its real level
    share = conv(bright, disc(r, ring=0))  # how much of a disc round each pixel is bright
    small = 1 - smoothstep(share, 0.1, 0.4)
    return lin * (1 + (gain - 1) * bright * small)[..., None]


def unmix(img, a, w):
    """The subject's own colour where the matte is part-transparent: I = aF + (1 − a)B, with B the
    nearby background, so F = (I − (1 − a)B) / a."""
    sure = (a < 0.02).astype(np.float64)
    b = gather(img, sure, disc(6))
    f = (img - (1 - a[..., None]) * b) / np.maximum(a, 0.05)[..., None]
    # Where the matte is thin the quotient amplifies every error in B (fringes in the background's
    # colours): lean on the subject's own colour nearby instead, and keep F within reach of it.
    solid = (a > 0.95).astype(np.float64)
    near = gather(img, solid, disc(25))
    near = np.where(conv(solid, disc(25))[..., None] > 0.01, near, img)
    f = np.clip(f, near - 0.12, near + 0.12)
    t = smoothstep(a, 0.15, 0.6)[..., None]
    f = np.clip(near * (1 - t) + f * t, 0, None)
    # Only the see-through edge changes; the solid subject is its own colour.
    return np.where((a[..., None] > 0.02) & (a[..., None] < 0.98), f, img)


def fade(a, h):
    """v1's stand-in for depth: 0 at the row of the subject's feet, 1 a half subject height above
    or below. 1 everywhere when the subject runs off the bottom of the frame (no feet to stand on)."""
    rows = np.where((a > 0.5).any(1))[0]
    top, base = rows[0], rows[-1]
    if base >= h - 3:
        return np.ones(h), None
    y = np.arange(h)
    return smoothstep(np.abs(y - base) / (0.5 * (base - top)), 0, 1), base


def sliced(img, w, r, strength_rows):
    """The background blurred by `strength` per row (0…1 of `r`), from SLICES fixed discs."""
    out = [img]
    for i in range(1, SLICES + 1):
        out.append(gather(img, w, disc(r * i / SLICES)))
    s = np.broadcast_to(strength_rows[:, None] * SLICES, img.shape[:2])
    lo = np.clip(np.floor(s).astype(int), 0, SLICES - 1)
    t = (s - lo)[..., None]
    stack = np.stack(out)  # slice, y, x, c
    yy, xx = np.indices(img.shape[:2])
    return stack[lo, yy, xx] * (1 - t) + stack[lo + 1, yy, xx] * t


def noise(img, a, rng):
    """Noise like the photo's, measured in its flattest background."""
    g = luma(img)
    hp = g - ndimage.gaussian_filter(g, 1.0)
    grad = ndimage.gaussian_gradient_magnitude(g, 2.0)
    bg = a < 0.02
    flat = bg & (grad < np.percentile(grad[bg], 30))
    sigma = 1.4826 * np.median(np.abs(hp[flat])) * 1.6  # the high-pass keeps about 60 % of it
    n = ndimage.gaussian_filter(rng.standard_normal(g.shape), 0.6)
    n *= sigma / n.std()
    chroma = ndimage.gaussian_filter(rng.standard_normal(img.shape), (0.6, 0.6, 0)) * 0.1 * sigma
    return n[..., None] + chroma, sigma


def lama_fill(img, a, model):
    """The subject filled out with LaMa (as Remove does), the subject's area widened first."""
    import onnxruntime as ort
    h, w = img.shape[:2]
    hole = ndimage.binary_dilation(a > 0.02, iterations=int(0.012 * LONG_EDGE))
    side = max(h, w)
    pad = ((0, side - h), (0, side - w))
    sq = np.pad(img, pad + ((0, 0),), mode="reflect")
    m = np.pad(hole.astype(np.float32), pad)
    sq512 = np.asarray(Image.fromarray((sq * 255).astype(np.uint8)).resize((512, 512), Image.BICUBIC),
                       dtype=np.float32) / 255
    m512 = (np.asarray(Image.fromarray((m * 255).astype(np.uint8)).resize((512, 512), Image.BILINEAR)) > 0)
    sess = ort.InferenceSession(model)
    out = sess.run(None, {"image": sq512.transpose(2, 0, 1)[None],
                          "mask": m512.astype(np.float32)[None, None]})[0][0].transpose(1, 2, 0)
    if out.max() > 2:
        out = out / 255
    full = np.asarray(Image.fromarray((np.clip(out, 0, 1) * 255).astype(np.uint8)).resize((side, side), Image.BICUBIC),
                      dtype=np.float64)[:h, :w] / 255
    soft = ndimage.gaussian_filter(hole.astype(np.float64), 2)[..., None]
    return img * (1 - soft) + full * soft, hole


# The variants

def variants(img, a, strength, rng):
    h, w = img.shape[:2]
    r = RADIUS_AT_ONE * LONG_EDGE * strength
    A = a[..., None]
    wgt = weights(a)
    out = {"1  Original": img}

    out["2  Plain Gaussian"] = A * img + (1 - A) * gather(img, np.ones_like(a), gaussian(r))
    out["3  + background only"] = A * img + (1 - A) * gather(img, wgt, gaussian(r))
    out["4  + round disc"] = A * img + (1 - A) * gather(img, wgt, disc(r))

    lin = srgb_decode(img)
    bg_lin = gather(lift(lin, r), wgt, disc(r))
    out["5  + linear, highlights lifted"] = srgb_encode(A * lin + (1 - A) * bg_lin)

    fg_lin = unmix(lin, a, wgt)
    out["6  + hair unmixed"] = srgb_encode(A * fg_lin + (1 - A) * bg_lin)

    rows, base = fade(a, h)
    bg_faded = sliced(lift(lin, r), wgt, r, rows)
    out["7  + fade from the feet"] = srgb_encode(A * fg_lin + (1 - A) * bg_faded)

    n, sigma = noise(img, a, rng)
    amount = (1 - A) * rows[:, None, None]
    out["8  + noise back = v1"] = np.clip(out["7  + fade from the feet"] + amount * n, 0, 1)
    return out, dict(radius=r, base=base, noise=sigma)


def fill_variants(img, a, strength, model, rng):
    h, w = img.shape[:2]
    r = RADIUS_AT_ONE * LONG_EDGE * strength
    A = a[..., None]
    lin = srgb_decode(img)
    fg_lin = unmix(lin, a, weights(a))
    rows, _ = fade(a, h)
    n, _ = noise(img, a, rng)
    amount = (1 - A) * rows[:, None, None]

    def finish(bg):
        return np.clip(srgb_encode(A * fg_lin + (1 - A) * bg) + amount * n, 0, 1)

    v1 = finish(sliced(lift(lin, r), weights(a), r, rows))
    filled, hole = lama_fill(img, a, model)
    # Filled: everything counts (the subject's place holds background now).
    v15 = finish(sliced(lift(srgb_decode(filled), r), np.ones_like(a), r, rows))
    show = filled.copy()
    edge = hole & ~ndimage.binary_erosion(hole, iterations=2)
    show[edge] = np.array([1.0, 0.2, 0.2])  # the filled area's outline
    return {"v1": v1, "LaMa fill (what it sees)": show, "v1.5: v1 + fill": v15}


# The sheet

def crops(img, a, size):
    """The head's edge and the background's brightest spot, as (x, y) of a square's corner."""
    h, w = a.shape
    rows = np.where((a > 0.5).any(1))[0]
    top = rows[0]
    band = a[top:top + max(8, (rows[-1] - top) // 10)] > 0.5
    cx = int(np.mean(np.where(band)[1]))
    head = (cx - size // 2, top - size // 3)
    bright = (luma(img) > 0.92) & (a < 0.02)
    if bright.sum() < 20:
        bright = luma(img) * (a < 0.02)
    score = ndimage.uniform_filter(bright.astype(np.float64), size)
    score[a > 0.1] *= 0.5
    y, x = np.unravel_index(np.argmax(score), score.shape)
    spot = (x - size // 2, y - size // 2)
    clamp = lambda p: (int(np.clip(p[0], 0, w - size)), int(np.clip(p[1], 0, h - size)))
    return [clamp(head), clamp(spot)]


def sheet(panels, a, title, path, tile=420):
    names = list(panels)
    img0 = panels[names[0]]
    h, w = a.shape
    size = int(0.22 * min(h, w))
    boxes = crops(img0, a, size)
    th = round(tile * h / w)
    font = ImageFont.truetype("/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", 17) if os.path.exists(
        "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf") else ImageFont.load_default(17)
    big = ImageFont.truetype("/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf", 22) if os.path.exists(
        "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf") else ImageFont.load_default(22)
    gap, head = 8, 64
    W = len(names) * (tile + gap) + gap
    H = head + th + 2 * (tile + gap) + 2 * gap
    out = Image.new("RGB", (W, H), (24, 24, 24))
    d = ImageDraw.Draw(out)
    d.text((gap, 8), title, fill="white", font=big)
    for i, name in enumerate(names):
        x = gap + i * (tile + gap)
        d.text((x, 38), name, fill=(230, 230, 160), font=font)
        im = Image.fromarray((np.clip(panels[name], 0, 1) * 255).astype(np.uint8))
        out.paste(im.resize((tile, th), Image.LANCZOS), (x, head))
        for j, (bx, by) in enumerate(boxes):
            c = im.crop((bx, by, bx + size, by + size)).resize((tile, tile), Image.LANCZOS)
            out.paste(c, (x, head + th + gap + j * (tile + gap)))
    # Where the crops are, on the first column.
    s = tile / w
    for bx, by in boxes:
        d.rectangle((gap + bx * s, head + by * s, gap + (bx + size) * s, head + (by + size) * s), outline="yellow")
    out.save(path, quality=90)


def main():
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("photo")
    p.add_argument("matte")
    p.add_argument("--strength", type=float, default=1.0)
    p.add_argument("--lama", help="LaMa ONNX (512 px) for the fill sheet")
    p.add_argument("--out", default="build/bokeh")
    p.add_argument("--name")
    args = p.parse_args()
    os.makedirs(args.out, exist_ok=True)
    name = args.name or os.path.splitext(os.path.basename(args.photo))[0]
    rng = np.random.default_rng(1)

    img, a = load(args.photo, args.matte)
    panels, info = variants(img, a, args.strength, rng)
    base = "the feet at row %d" % info["base"] if info["base"] is not None else "no feet in frame: no fade"
    title = "%s · Lens Blur %.1f · disc radius %.0f px at %d px · %s · noise σ %.4f" % (
        name, args.strength, info["radius"], LONG_EDGE, base, info["noise"])
    path = os.path.join(args.out, f"{name}-sheet.jpg")
    sheet(panels, a, title, path)
    print(path, "·", title)

    if args.lama:
        s2 = 2 * args.strength
        fp = fill_variants(img, a, s2, args.lama, rng)
        path = os.path.join(args.out, f"{name}-fill.jpg")
        sheet(fp, a, "%s · Lens Blur %.1f (strong) · v1 against v1 + LaMa fill behind the subject" % (name, s2), path, tile=560)
        print(path)


if __name__ == "__main__":
    main()
