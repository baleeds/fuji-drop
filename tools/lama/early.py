"""Remove step 1 (docs/REMOVE-PLAN.md): fill the decoded light, not the finished picture.

    early.py RAF OUT_DIR NAME MASKS_JSON MODEL [VARIANTS]

NAME is the mask's key in MASKS_JSON and the folder under OUT_DIR (it may differ from the RAF's name).
VARIANTS: a comma-separated list of the s1 names below (default all).

With earlyprobe (./earlyprobe) and the spike's hand-drawn masks (../migan/masks.json), on one photo:

  late    the fill on the finished picture, as the spike did (s0, the edit the app opens with)
  early   the fill on the decode (scene-linear light, encoded for the model and back), rendered the
          rest of the way
Then for other exposures and white balances (s1), the early patch made at s0:
  fresh   filled again on s1's own decode: what the patch should look like
  moved   moved to s1 as the editor moves a decode (`EditRenderer.approximate`)
  matched moved, then each channel scaled to match s1's decode in a ring round the hole
  matrix  s0's patch through a 3×3 fitted from s0's whole decode to s1's (8×8 block means)
  ringgain s0's patch, each channel scaled by s1's decode over s0's in the ring (no second decode:
          s0's ring kept with the patch)
  local   s0's patch through a 3×3 fitted from s0's crop to s1's, the hole left out (4×4 block means)
  pasted  s0's pixels as they are (what not moving it gives)

Writes OUT_DIR/NAME/sheet.jpg (rows of crops) and prints the figures.
"""
import json
import subprocess
import sys
import time
from pathlib import Path

import coremltools as ct
import numpy as np
from PIL import Image, ImageDraw, ImageFilter

Image.MAX_IMAGE_PIXELS = None
HERE = Path(__file__).resolve().parent
PROBE = HERE / "earlyprobe/.build/release/earlyprobe"
REF, MARGIN, WIDEN_AT_512, FEATHER_AT_512 = 512, 0.4, 6, 2
# s1: (name, stops, mireds, tint[, (luminance NR, colour NR, sharpening)]); s0 is (0, 0, 0), the file's own NR
VARIANTS = [("warm", 0, 40, 20), ("cool", 0, -50, -15), ("up1", 1, 0, 0), ("down07-warm", -0.7, 30, 0),
            ("nr-none", 0, 0, 0, (0, 0, 0.9)), ("nr-strong", 0, 0, 0, (0.9, 1, 0.3))]
ONLY = sys.argv[6].split(",") if len(sys.argv) > 6 else None  # variants to run (default all)
if ONLY:
    VARIANTS = [v for v in VARIANTS if v[0] in ONLY]

raf, out_dir, name, masks_json, model_path = sys.argv[1], Path(sys.argv[2]), sys.argv[3], Path(sys.argv[4]), sys.argv[5]
d = out_dir / name
spec = json.loads(masks_json.read_text())[name]
model = ct.models.MLModel(model_path, compute_units=ct.ComputeUnit.CPU_AND_GPU)


def probe(*a):
    subprocess.run([str(PROBE), *map(str, a)], check=True, stdout=subprocess.DEVNULL)


def read_f16(stem):
    size = json.loads((d / f"{stem}.json").read_text())
    return np.fromfile(d / f"{stem}.f16", np.float16).reshape(size["height"], size["width"], 4)[..., :3].astype(np.float32)


def write_f16(stem, rgb):
    h, w, _ = rgb.shape
    rgba = np.concatenate([rgb, np.ones((h, w, 1), np.float32)], axis=2).astype(np.float16)
    rgba.tofile(d / f"{stem}.f16")
    (d / f"{stem}.json").write_text(json.dumps({"width": w, "height": h}))


def oetf(x):  # sRGB encode, 0…1
    x = np.clip(x, 0, 1)
    return np.where(x <= 0.0031308, 12.92 * x, 1.055 * np.power(x, 1 / 2.4) - 0.055)


def eotf(y):
    return np.where(y <= 0.04045, y / 12.92, np.power((y + 0.055) / 1.055, 2.4))


def fill(crop01, hole):
    """LaMa on a crop (0…1, side×side) with hole (bool): the fill at the crop's size."""
    side = crop01.shape[0]
    img = np.asarray(Image.fromarray((crop01 * 255 + 0.5).astype(np.uint8)).resize((REF, REF), Image.LANCZOS)) / 255.0
    hole_r = np.asarray(Image.fromarray((hole * 255).astype(np.uint8)).resize((REF, REF), Image.BILINEAR)) > 20
    keep = (~hole_r).astype(np.float32)
    t0 = time.time()
    o = model.predict({"image": img.transpose(2, 0, 1)[None].astype(np.float32), "mask": keep[None, None]})["filled"][0]
    fill.seconds = time.time() - t0
    o = o.transpose(1, 2, 0).clip(0, 1)
    # Back up in float, so an encoded fill keeps more than 8 bits on its way back to light.
    return np.stack([np.asarray(Image.fromarray(o[..., c].astype(np.float32), "F").resize((side, side), Image.LANCZOS))
                     for c in range(3)], axis=2).clip(0, 1)


# The hole, as ../migan/remove.py makes it, from the 1500 px preview's polygons.
s0_render = Image.open(d / "s0-render.png").convert("RGB")
W, H = s0_render.size
pw, ph = Image.open(d / "preview.jpg").size
drawn = Image.new("L", (W, H), 0)
dr = ImageDraw.Draw(drawn)
for poly in spec["polygons"]:
    dr.polygon([(x * W / pw, y * H / ph) for x, y in poly], fill=255)
drawn_np = np.asarray(drawn) > 127
ys, xs = np.nonzero(drawn_np)
x0, x1, y0, y1 = xs.min(), xs.max() + 1, ys.min(), ys.max() + 1
side = max(int(min(max(x1 - x0, y1 - y0) * (1 + 2 * MARGIN), W, H)), REF)
cx, cy = (x0 + x1) / 2, (y0 + y1) / 2
left, top = int(min(max(cx - side / 2, 0), W - side)), int(min(max(cy - side / 2, 0), H - side))
sl = (slice(top, top + side), slice(left, left + side))
scale = side / REF
hole = Image.fromarray((drawn_np[sl] * 255).astype(np.uint8))
widen = max(1, round(WIDEN_AT_512 * scale))
small = hole.resize((max(1, side // 4),) * 2, Image.BILINEAR).filter(ImageFilter.MaxFilter(max(3, (widen // 4) * 2 + 1)))
hole_np = np.maximum(np.asarray(hole), np.asarray(small.resize((side, side), Image.BILINEAR))) > 127
if spec.get("keep_flames"):  # bright orange in front: kept out of the hole, as the spike did
    c = np.asarray(s0_render.crop((left, top, left + side, top + side))) / 255.0
    flames = (c[..., 0] > 0.62) & (c[..., 0] - c[..., 2] > 0.30) & (c[..., 0] > c[..., 1])
    hole_np &= ~(np.asarray(Image.fromarray((flames * 255).astype(np.uint8)).filter(ImageFilter.MaxFilter(5))) > 127)
alpha = np.asarray(Image.fromarray((hole_np * 255).astype(np.uint8)).filter(ImageFilter.GaussianBlur(FEATHER_AT_512 * scale))) / 255.0
alpha = np.where(hole_np, 1.0, alpha)[..., None]
# A ring just outside the feathered edge: real picture in every version, for matching and measuring.
grown = np.asarray(Image.fromarray((hole_np * 255).astype(np.uint8)).filter(ImageFilter.MaxFilter(2 * round(8 * scale) + 1))) > 127
grown2 = np.asarray(Image.fromarray((grown * 255).astype(np.uint8)).filter(ImageFilter.MaxFilter(2 * round(10 * scale) + 1))) > 127
ring = grown2 & ~grown
print(f"{name}: crop {side} px at ({left}, {top}), hole {hole_np.mean() * 100:.1f} % of it, ring {ring.sum()} px")

# Orientation check: the decode's rows match the render's (correlation of luminance).
lin0 = read_f16("s0-linear")
lum_lin = oetf(lin0[sl].mean(axis=2) / max(np.percentile(lin0[sl], 99.5), 1e-6))
lum_png = np.asarray(s0_render.crop((left, top, left + side, top + side)).convert("L")) / 255.0
print(f"  decode vs render rows: corr {np.corrcoef(lum_lin.ravel(), lum_png.ravel())[0, 1]:.3f}, "
      f"flipped {np.corrcoef(lum_lin[::-1].ravel(), lum_png.ravel())[0, 1]:.3f}")
direct = np.asarray(Image.open(d / "s0-direct.png").convert("RGB")).astype(int)
print(f"  render from the written decode vs direct: max diff {np.abs(direct - np.asarray(s0_render).astype(int)).max()} (8-bit)")


def early_patch(lin):
    """The fill on a decode's crop: encoded (scaled so its 99.5th percentile, outside the hole, is 1;
    sRGB curve), filled, decoded back to light."""
    crop = lin[sl]
    k = 1 / max(np.percentile(crop[~hole_np], 99.5), 1e-6)
    filled = fill(oetf(crop * k), hole_np)
    return eotf(filled) / k, k


def composite(lin, patch):
    out = lin.copy()
    out[sl] = lin[sl] * (1 - alpha) + patch * alpha
    return out


inner = ~(np.asarray(Image.fromarray(((~hole_np) * 255).astype(np.uint8)).filter(
    ImageFilter.MaxFilter(2 * round(6 * scale) + 1))) > 127)  # the hole, its edge left out


def texture(img):
    """Fine detail (luminance less a 1.5 px blur, 8-bit) in the hole over that in the ring: 1 = as
    grainy as round it, under 1 smoother."""
    lum = img.convert("L")
    hf = np.asarray(lum).astype(float) - np.asarray(lum.filter(ImageFilter.GaussianBlur(1.5))).astype(float)
    return hf[inner].std() / hf[ring].std(), hf[ring].std()


rows = []
crop_of = lambda path: Image.open(path).convert("RGB").crop((left, top, left + side, top + side))

# s0: late and early.
c0 = np.asarray(s0_render.crop((left, top, left + side, top + side))) / 255.0
late = c0 * (1 - alpha) + fill(c0, hole_np) * alpha
late_img = Image.fromarray((late * 255 + 0.5).astype(np.uint8))
t_late = fill.seconds
patch0, k0 = early_patch(lin0)
write_f16("early-s0", composite(lin0, patch0))
probe("finish", raf, d / "early-s0.f16", d / "early-s0.png", 0, 0, 0)
early_img = crop_of(d / "early-s0.png")
diff = np.abs(np.asarray(early_img).astype(float) - np.asarray(late_img).astype(float))[hole_np].mean(axis=0)
print(f"  s0: fill {t_late * 1000:.0f} ms; encoding scale {k0:.2f}; early vs late in the hole: mean |diff| "
      f"{diff.round(1).tolist()} (8-bit RGB)")
rows.append(("s0", [crop_of(d / "s0-render.png"), late_img, early_img]))
print(f"  s0 texture, hole / ring: late {texture(late_img)[0]:.2f}, early {texture(early_img)[0]:.2f} "
      f"(ring's detail {texture(early_img)[1]:.1f} of 255)")

for vname, stops, mired, tint, *nr in VARIANTS:
    nr = list(nr[0]) if nr else []
    probe("decode", raf, d, vname, stops, mired, tint, *nr)
    lin1 = read_f16(f"{vname}-linear")
    # fresh
    p1, _ = early_patch(lin1)
    write_f16(f"fresh-{vname}", composite(lin1, p1))
    probe("finish", raf, d / f"fresh-{vname}.f16", d / f"fresh-{vname}.png", stops, mired, tint, *nr)
    # moved: s0's patched decode moved to s1 as the editor moves a decode
    write_f16("early-s0-full", composite(lin0, patch0))
    probe("approx", raf, d / "early-s0-full.f16", d / f"moved-{vname}-all.f16", 0, 0, 0, stops, mired, tint)
    moved_all = read_f16(f"moved-{vname}-all")
    # How well moving matches s1's own decode, in the ring (real picture in both): per channel, in stops.
    ratio = np.median(np.log2(np.maximum(lin1[sl][ring], 1e-4) / np.maximum(moved_all[sl][ring], 1e-4)), axis=0)
    write_f16(f"moved-{vname}", composite(lin1, moved_all[sl]))
    probe("finish", raf, d / f"moved-{vname}.f16", d / f"moved-{vname}.png", stops, mired, tint, *nr)
    write_f16(f"matched-{vname}", composite(lin1, moved_all[sl] * np.exp2(ratio)))
    probe("finish", raf, d / f"matched-{vname}.f16", d / f"matched-{vname}.png", stops, mired, tint, *nr)
    # One 3×3 for the whole picture: least squares on both decodes at 1/8 size, clipped and dark left out.
    # 8×8 block means, not single pixels: noise in s0's values would pull the fit towards zero.
    def blocks(a):
        h, w = (a.shape[0] // 8) * 8, (a.shape[1] // 8) * 8
        return a[:h, :w].reshape(h // 8, 8, w // 8, 8, 3).mean(axis=(1, 3)).reshape(-1, 3)
    a0, a1 = blocks(lin0), blocks(lin1)
    clip0, clip1 = np.percentile(a0.max(axis=1), 99.9), np.percentile(a1.max(axis=1), 99.9)
    ok = (a0.max(axis=1) < 0.8 * clip0) & (a0.min(axis=1) > 0.002) & (a1.max(axis=1) < 0.8 * clip1)
    M = np.linalg.lstsq(a0[ok], a1[ok], rcond=None)[0]
    write_f16(f"matrix-{vname}", composite(lin1, patch0 @ M))
    probe("finish", raf, d / f"matrix-{vname}.f16", d / f"matrix-{vname}.png", stops, mired, tint, *nr)
    mring = np.median(np.log2(np.maximum(lin1[sl][ring], 1e-4) / np.maximum(lin0[sl][ring] @ M, 1e-4)), axis=0)
    g = np.exp2(np.median(np.log2(np.maximum(lin1[sl][ring], 1e-4) / np.maximum(lin0[sl][ring], 1e-4)), axis=0))
    write_f16(f"ringgain-{vname}", composite(lin1, patch0 * g))
    probe("finish", raf, d / f"ringgain-{vname}.f16", d / f"ringgain-{vname}.png", stops, mired, tint, *nr)
    def blocks4(a, keep):
        h, w = (a.shape[0] // 4) * 4, (a.shape[1] // 4) * 4
        b = a[:h, :w].reshape(h // 4, 4, w // 4, 4, 3).mean(axis=(1, 3)).reshape(-1, 3)
        k = keep[:h, :w].reshape(h // 4, 4, w // 4, 4).all(axis=(1, 3)).reshape(-1)
        return b[k]
    outside = ~grown
    c0, c1 = blocks4(lin0[sl], outside), blocks4(lin1[sl], outside)
    okc = (c0.min(axis=1) > 0.002) & (c0.max(axis=1) < 0.8 * np.percentile(c0.max(axis=1), 99.9))
    ML = np.linalg.lstsq(c0[okc], c1[okc], rcond=None)[0]
    write_f16(f"local-{vname}", composite(lin1, patch0 @ ML))
    probe("finish", raf, d / f"local-{vname}.f16", d / f"local-{vname}.png", stops, mired, tint, *nr)
    write_f16(f"pasted-{vname}", composite(lin1, patch0))
    probe("finish", raf, d / f"pasted-{vname}.f16", d / f"pasted-{vname}.png", stops, mired, tint, *nr)
    imgs = {m: crop_of(d / f"{m}-{vname}.png") for m in ["fresh", "moved", "matched", "matrix", "ringgain", "local", "pasted"]}
    ref = np.asarray(imgs["fresh"]).astype(float)[hole_np].mean(axis=0)
    figs = []
    for m in ["moved", "matched", "matrix", "ringgain", "local", "pasted"]:
        a = np.asarray(imgs[m]).astype(float)
        figs.append(f"{m} {(a[hole_np].mean(axis=0) - ref).round(1).tolist()}")
    print(f"  {vname} ({stops:+} stops, {mired:+} mired, tint {tint:+}): moved vs s1's decode in the ring "
          f"{ratio.round(3).tolist()} stops (matrix: {mring.round(3).tolist()}); hole mean vs fresh (8-bit): " + "; ".join(figs))
    print("    texture, hole / ring: " + ", ".join(f"{m} {texture(imgs[m])[0]:.2f}" for m in imgs)
          + f" (ring's detail {texture(imgs['fresh'])[1]:.1f})")
    rows.append((vname, [imgs[m] for m in ["fresh", "moved", "matrix", "ringgain", "local", "pasted"]]))

# The sheet: one row per setting, crops at up to 600 px, labelled.
t = min(side, 600)
cols = max(len(r[1]) for r in rows)
sheet = Image.new("RGB", (cols * (t + 8) + 110, len(rows) * (t + 8)), (255, 255, 255))
dw = ImageDraw.Draw(sheet)
labels = {"s0": ["before", "late", "early"]}
for i, (rn, ims) in enumerate(rows):
    dw.text((6, i * (t + 8) + 6), rn, fill=(0, 0, 0))
    for j, im in enumerate(ims):
        sheet.paste(im.resize((t, t), Image.LANCZOS), (110 + j * (t + 8), i * (t + 8)))
        lab = labels.get(rn, ["fresh", "moved", "matrix", "ringgain", "local", "pasted"])[j]
        dw.text((110 + j * (t + 8) + 6, i * (t + 8) + 6), lab, fill=(255, 255, 0))
sheet.save(d / "sheet.jpg", quality=90)
for f in d.glob("*.f16"):  # 128 MB each
    if not f.name.startswith("s0-"):
        f.unlink()
print("  wrote", d / "sheet.jpg")
