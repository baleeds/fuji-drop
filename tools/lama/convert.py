"""Convert Big-LaMa (TorchScript, as IOPaint ships it) to Core ML at a fixed size, and time it.

    convert.py CACHE_DIR OUT_DIR [SIZE]

Core ML model I/O, NCHW float arrays at SIZE×SIZE, the same as tools/migan's:
  image: RGB 0…1;  mask: 1 = keep, 0 = fill;  filled: RGB 0…1, composited (kept pixels unchanged)
"""
import sys
import time
from pathlib import Path

import coremltools as ct
import numpy as np
import torch

cache, out = Path(sys.argv[1]), Path(sys.argv[2])
R = int(sys.argv[3]) if len(sys.argv) > 3 else 512

lama = torch.jit.load(str(cache / "big-lama.pt"), map_location="cpu").eval()


class Wrapped(torch.nn.Module):
    """LaMa's mask is 1 = fill; ours is 1 = keep. LaMa composites itself, but clamp and recomposite."""

    def __init__(self, m):
        super().__init__()
        self.m = m

    def forward(self, image, mask):
        hole = 1 - mask
        y = self.m(image * mask, hole).clamp(0, 1)
        return image * mask + y * hole


m = Wrapped(lama).eval()
rng = np.random.default_rng(0)
yy, xx = np.mgrid[0:R, 0:R] / R
image = np.stack([xx, yy, 0.5 * (xx + yy)])[None].astype(np.float32)
image = (image + rng.normal(0, 0.02, image.shape)).clip(0, 1).astype(np.float32)
mask = np.ones((1, 1, R, R), np.float32)
mask[..., R * 5 // 16:R * 11 // 16, R * 5 // 16:R * 11 // 16] = 0
ti, tm = torch.from_numpy(image), torch.from_numpy(mask)
with torch.no_grad():
    ref = m(ti, tm).numpy()
    print("torch output range", ref.min(), ref.max())
    traced = torch.jit.trace(m, (ti, tm), check_trace=False)

t0 = time.time()
ml = ct.convert(
    traced,
    inputs=[ct.TensorType("image", shape=(1, 3, R, R)), ct.TensorType("mask", shape=(1, 1, R, R))],
    outputs=[ct.TensorType("filled")],
    minimum_deployment_target=ct.target.iOS17,
    compute_precision=ct.precision.FLOAT16,
)
print(f"converted in {time.time() - t0:.1f}s")
out.mkdir(parents=True, exist_ok=True)
path = out / f"LaMa{R}.mlpackage"
ml.save(str(path))
print("saved", path)

feed = {"image": image, "mask": mask}
hole = mask[0, 0] == 0
# No Neural Engine: its output is wrong (README), and compiling for it took 8 minutes at 768.
for name, cu in [("ALL", ct.ComputeUnit.ALL), ("CPU_AND_GPU", ct.ComputeUnit.CPU_AND_GPU),
                 ("CPU_ONLY", ct.ComputeUnit.CPU_ONLY)]:
    t0 = time.time()
    mm = ct.models.MLModel(str(path), compute_units=cu)
    load = time.time() - t0
    o = mm.predict(feed)["filled"]
    times = []
    for _ in range(10):
        t0 = time.time()
        mm.predict(feed)
        times.append(time.time() - t0)
    err = np.abs(o - ref)[:, :, hole].max()
    print(f"{name:12s} load {load*1000:7.0f} ms  median {np.median(times)*1000:7.1f} ms  max|diff| in hole vs torch {err:.4f}")
