"""Convert MI-GAN 512 (Places2) to Core ML and time it on this Mac.

Model I/O (all 1x?x512x512 float16 multiarrays, NCHW):
  image: RGB in [0, 1]
  mask:  1 = keep, 0 = fill
  output "filled": RGB in [0, 1], already composited (kept pixels unchanged)
"""
import sys, time
from pathlib import Path

import numpy as np
import torch
import coremltools as ct

DL = Path(sys.argv[1])            # migan-dl directory
OUT = Path(sys.argv[2])           # output directory
sys.path.insert(0, str(DL / "MI-GAN"))
from lib.model_zoo.migan_inference import Generator  # noqa: E402

R = 512


class Wrapped(torch.nn.Module):
    def __init__(self, g):
        super().__init__()
        self.g = g

    def forward(self, image, mask):
        img = image * 2 - 1
        x = torch.cat([mask - 0.5, img * mask], dim=1)
        y = self.g(x)
        y = (y * 0.5 + 0.5).clamp(0, 1)
        return image * mask + y * (1 - mask)


g = Generator(resolution=R)
g.load_state_dict(torch.load(DL / "weights/migan_512_places2.pt", weights_only=True, map_location="cpu"))
g.eval()
m = Wrapped(g).eval()

# Test input: smooth gradient image with a square hole in the middle.
rng = np.random.default_rng(0)
yy, xx = np.mgrid[0:R, 0:R] / R
image = np.stack([xx, yy, 0.5 * (xx + yy)])[None].astype(np.float32)
image += rng.normal(0, 0.02, image.shape).astype(np.float32)
image = image.clip(0, 1)
mask = np.ones((1, 1, R, R), np.float32)
mask[..., 160:352, 160:352] = 0

ti, tm = torch.from_numpy(image), torch.from_numpy(mask)
with torch.no_grad():
    ref = m(ti, tm).numpy()
    traced = torch.jit.trace(m, (ti, tm))

t0 = time.time()
ml = ct.convert(
    traced,
    inputs=[ct.TensorType("image", shape=(1, 3, R, R)), ct.TensorType("mask", shape=(1, 1, R, R))],
    outputs=[ct.TensorType("filled")],
    minimum_deployment_target=ct.target.iOS17,
    compute_precision=ct.precision.FLOAT16,
)
print(f"converted in {time.time() - t0:.1f}s")
OUT.mkdir(parents=True, exist_ok=True)
path = OUT / "MIGAN512.mlpackage"
ml.save(str(path))
print("saved", path)

feed = {"image": image, "mask": mask}
hole = mask[0, 0] == 0
for name, cu in [("ALL", ct.ComputeUnit.ALL), ("CPU_AND_NE", ct.ComputeUnit.CPU_AND_NE),
                 ("CPU_AND_GPU", ct.ComputeUnit.CPU_AND_GPU), ("CPU_ONLY", ct.ComputeUnit.CPU_ONLY)]:
    t0 = time.time()
    mm = ct.models.MLModel(str(path), compute_units=cu)
    load = time.time() - t0
    out = mm.predict(feed)["filled"]  # warm-up
    times = []
    for _ in range(20):
        t0 = time.time()
        mm.predict(feed)
        times.append(time.time() - t0)
    err = np.abs(out - ref)[:, :, hole].max()
    print(f"{name:12s} load {load*1000:7.0f} ms  median {np.median(times)*1000:6.1f} ms  "
          f"min {min(times)*1000:6.1f} ms  max|diff| in hole vs torch {err:.4f}")
