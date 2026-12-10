"""Remove an object from a full-resolution render: crop, fill with a Core ML model (MI-GAN, LaMa), composite.

    remove.py RENDER_DIR NAME MASKS_JSON MODEL

RENDER_DIR holds removeprobe's full.png and preview.jpg. The mask is NAME's polygons in
MASKS_JSON (preview coordinates). Writes into RENDER_DIR:
  hole.png         the widened hole at full resolution
  (each name ends in -MODEL, the model file's name)
  model-in.png     the crop as the model sees it, at its size (hole blacked out), and model-out.png
  after.png        the full-resolution result
  compare.jpg      before | after, cropped round the object, at full resolution
"""
import json
import sys
import time
from pathlib import Path

import coremltools as ct
import numpy as np
from PIL import Image, ImageDraw, ImageFilter

Image.MAX_IMAGE_PIXELS = None
REF = 512           # the widening and feather below are in px of a 512 fill, at any model size
MARGIN = 0.4        # crop side = hole's longer side × (1 + 2 × MARGIN): the hole ~ half the crop across
WIDEN_AT_512 = 6    # px at the model's scale: the object's fringe goes into the hole
FEATHER_AT_512 = 2  # px at the model's scale: the composite's soft edge, outside the drawn outline

render_dir, name, masks_json, model_path = Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3]), sys.argv[4]
tag = Path(model_path).stem  # outputs are named per model, so fills can be compared
spec = json.loads(masks_json.read_text())[name]
full = Image.open(render_dir / "full.png").convert("RGB")
W, H = full.size
pw, ph = Image.open(render_dir / "preview.jpg").size
sx, sy = W / pw, H / ph

# GPU: LaMa's FFTs overflow fp16 on the Neural Engine (tools/lama/README.md).
model = ct.models.MLModel(model_path, compute_units=ct.ComputeUnit.CPU_AND_GPU)
R = model.get_spec().description.input[0].type.multiArrayType.shape[-1]  # the size it was converted at

# The drawn outline at full resolution.
drawn = Image.new("L", (W, H), 0)
d = ImageDraw.Draw(drawn)
for poly in spec["polygons"]:
    d.polygon([(x * sx, y * sy) for x, y in poly], fill=255)
drawn_np = np.asarray(drawn) > 127
ys, xs = np.nonzero(drawn_np)
x0, x1, y0, y1 = xs.min(), xs.max() + 1, ys.min(), ys.max() + 1

# A square crop round it, inside the picture.
side = int(min(max(x1 - x0, y1 - y0) * (1 + 2 * MARGIN), W, H))
side = max(side, REF)  # the same crop at every model size, so fills compare
cx, cy = (x0 + x1) / 2, (y0 + y1) / 2
left = int(min(max(cx - side / 2, 0), W - side))
top = int(min(max(cy - side / 2, 0), H - side))
box = (left, top, left + side, top + side)
scale = side / REF  # full-resolution px per px of a 512 fill

crop = np.asarray(full.crop(box)).astype(np.float32) / 255
hole = Image.fromarray((drawn_np[top:top + side, left:left + side] * 255).astype(np.uint8))

# Widen by WIDEN_AT_512 px of a 512 fill.
widen = max(1, round(WIDEN_AT_512 * scale))
hole_small = hole.resize((max(1, side // 4),) * 2, Image.BILINEAR)  # dilate at quarter size: fast
k = max(3, (widen // 4) * 2 + 1)
hole_small = hole_small.filter(ImageFilter.MaxFilter(k))
hole = Image.fromarray(np.maximum(np.asarray(hole), np.asarray(hole_small.resize((side, side), Image.BILINEAR))))
hole_np = np.asarray(hole).astype(np.float32) / 255 > 0.5

if spec.get("keep_flames"):
    r, g, b = crop[..., 0], crop[..., 1], crop[..., 2]
    flames = (r > 0.62) & (r - b > 0.30) & (r > g)
    fl = Image.fromarray((flames * 255).astype(np.uint8)).filter(ImageFilter.MaxFilter(5))
    flames = np.asarray(fl) > 127
    print(f"flames kept out of the hole: {(flames & hole_np).mean() * 100:.2f} % of the crop")
    hole_np &= ~flames

# The model's view: the crop at R, keep = 1, fill = 0.
img_r = np.asarray(Image.fromarray((crop * 255).astype(np.uint8)).resize((R, R), Image.LANCZOS)).astype(np.float32) / 255
hole_r = np.asarray(Image.fromarray((hole_np * 255).astype(np.uint8)).resize((R, R), Image.BILINEAR)) > 20
keep_r = (~hole_r).astype(np.float32)
t0 = time.time()
out = model.predict({"image": img_r.transpose(2, 0, 1)[None], "mask": keep_r[None, None]})["filled"][0].transpose(1, 2, 0)
print(f"fill {time.time() - t0:.3f} s on this Mac; crop {side}×{side} px ({side / R:.2f}× the model's {R}), "
      f"hole {hole_r.mean() * 100:.1f} % of the crop")
Image.fromarray(((img_r * keep_r[..., None]) * 255).astype(np.uint8)).save(render_dir / f"model-in-{tag}.png")
Image.fromarray((out.clip(0, 1) * 255).astype(np.uint8)).save(render_dir / f"model-out-{tag}.png")

# Back to full resolution, composited with a feathered hole (never softer than the drawn outline).
fill = np.asarray(Image.fromarray((out.clip(0, 1) * 255).astype(np.uint8)).resize((side, side), Image.LANCZOS)).astype(np.float32) / 255
alpha = Image.fromarray((hole_np * 255).astype(np.uint8)).filter(ImageFilter.GaussianBlur(FEATHER_AT_512 * scale))
alpha = np.maximum(np.asarray(alpha).astype(np.float32) / 255, hole_np.astype(np.float32) * 0)
alpha = np.where(hole_np, np.maximum(alpha, 0.999), alpha)[..., None]
result = crop * (1 - alpha) + fill * alpha

after = full.copy()
after.paste(Image.fromarray((result.clip(0, 1) * 255).astype(np.uint8)), box[:2])
after.save(render_dir / f"after-{tag}.png")
Image.fromarray((hole_np * 255).astype(np.uint8)).save(render_dir / f"hole-{tag}.png")
before_c, after_c = full.crop(box), after.crop(box)
cmp = Image.new("RGB", (side * 2 + 16, side), (255, 255, 255))
cmp.paste(before_c, (0, 0))
cmp.paste(after_c, (side + 16, 0))
cmp.save(render_dir / f"compare-{tag}.jpg", quality=92)
print("wrote", render_dir / f"compare-{tag}.jpg")
