"""Converts SegFormer-B0 (ADE20K) into SceneMasksModel.mlpackage for FujiDropKit.

    python3 -m venv .venv && .venv/bin/pip install torch transformers coremltools pillow
    .venv/bin/python convert.py

Runs on Linux or macOS. Writes the model plus a parity fixture (reference outputs from PyTorch)
that the Swift tests compare Core ML against.
"""
import json, os, sys
import numpy as np
import torch
import coremltools as ct
from PIL import Image

sys.path.insert(0, os.path.dirname(__file__))
from scene_model import GROUPS, MODEL_ID, load

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "../.."))
OUT = os.path.join(ROOT, "Packages/FujiDropKit/Sources/FujiDropKit/Resources/SceneMasksModel.mlpackage")
FIXTURES = os.path.join(ROOT, "Packages/FujiDropKit/Tests/FujiDropKitTests/Fixtures")

# (height, width): landscape 3:2, portrait 2:3, square. Short side 512, as the model was trained.
SHAPES = [(512, 768), (768, 512), (512, 512)]


def _interpolate_by_scale():
    """SegFormer's decode head resizes each stage to the size of stage 1, which traces as a
    shape-dependent resize that Core ML can't map with enumerated input shapes. The stages are
    exactly 1x, 2x, 4x and 8x smaller (inputs are multiples of 32), so resize by scale instead."""
    original = torch.nn.functional.interpolate

    def patched(input, size=None, scale_factor=None, **kw):
        if size is not None and scale_factor is None:
            sh, sw = int(size[0]) / input.shape[-2], int(size[1]) / input.shape[-1]
            if sh == sw and sh == int(sh):
                return original(input, scale_factor=float(sh), **kw)
        return original(input, size=size, scale_factor=scale_factor, **kw)

    torch.nn.functional.interpolate = patched


def main():
    _interpolate_by_scale()
    model = load()
    example = torch.rand(1, 3, *SHAPES[0]) * 255
    traced = torch.jit.trace(model, example, check_trace=False)

    image = ct.ImageType(
        name="image",
        shape=ct.EnumeratedShapes(shapes=[(1, 3, h, w) for h, w in SHAPES], default=(1, 3, *SHAPES[0])),
        color_layout=ct.colorlayout.RGB,
    )
    mlmodel = ct.convert(
        traced,
        inputs=[image],
        outputs=[ct.TensorType(name="masks", dtype=np.float32)],
        minimum_deployment_target=ct.target.iOS18,
        compute_precision=ct.precision.FLOAT16,
    )
    mlmodel.short_description = (
        "Scene masks (sky, vegetation, water, terrain, building, ground, person) from SegFormer-B0 "
        "trained on ADE20K. Output: soft masks at 1/4 input resolution.")
    mlmodel.author = f"{MODEL_ID}, converted by tools/scene-segmentation/convert.py"
    mlmodel.license = "NVIDIA Source Code License for SegFormer (non-commercial use only)"
    mlmodel.user_defined_metadata["groups"] = json.dumps(list(GROUPS))
    mlmodel.user_defined_metadata["shapes"] = json.dumps(SHAPES)
    mlmodel.save(OUT)
    print("wrote", OUT)

    # Parity fixture: PyTorch output on the test photo, for the Swift test to compare against.
    src = os.path.join(FIXTURES, "scene-landscape.jpg")
    if os.path.exists(src):
        img = Image.open(src).convert("RGB").resize((SHAPES[0][1], SHAPES[0][0]), Image.BILINEAR)
        x = torch.from_numpy(np.asarray(img).copy()).permute(2, 0, 1)[None].float()
        with torch.no_grad():
            y = model(x)[0].numpy()
        ref = {
            "groups": list(GROUPS),
            "coverage": {g: float(y[i].mean()) for i, g in enumerate(GROUPS)},
            # Dominant group per cell (-1 = everything else), for an agreement check.
            "argmax": np.where(y.max(0) > 1 - y.sum(0), y.argmax(0), -1).astype(int).tolist(),
        }
        json.dump(ref, open(os.path.join(FIXTURES, "scene-landscape.reference.json"), "w"))
        print("wrote parity fixture", {k: round(v, 3) for k, v in ref["coverage"].items()})


if __name__ == "__main__":
    main()
