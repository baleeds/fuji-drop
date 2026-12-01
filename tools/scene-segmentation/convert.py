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


# Function name -> (height, width). One fixed-size function per aspect, sharing weights.
# Enumerated input shapes converted fine but crashed Core ML on load (SIGBUS) on macOS 26.
FUNCTIONS = {"landscape": (512, 768), "portrait": (768, 512), "square": (512, 512)}


def main():
    import shutil, tempfile
    _interpolate_by_scale()
    model = load()
    tmp = tempfile.mkdtemp()
    desc = ct.utils.MultiFunctionDescriptor()
    for name, (h, w) in FUNCTIONS.items():
        traced = torch.jit.trace(model, torch.rand(1, 3, h, w) * 255, check_trace=False)
        ml = ct.convert(
            traced,
            inputs=[ct.ImageType(name="image", shape=(1, 3, h, w), color_layout=ct.colorlayout.RGB)],
            outputs=[ct.TensorType(name="masks", dtype=np.float32)],
            minimum_deployment_target=ct.target.iOS18,
            compute_precision=ct.precision.FLOAT16,
            skip_model_load=True,
        )
        path = os.path.join(tmp, f"{name}.mlpackage")
        ml.save(path)
        desc.add_function(path, src_function_name="main", target_function_name=name)
    desc.default_function_name = "landscape"
    combined = os.path.join(tmp, "combined.mlpackage")
    ct.utils.save_multifunction(desc, combined)

    mlmodel = ct.models.MLModel(combined, skip_model_load=True)
    mlmodel.short_description = (
        "Scene masks (sky, vegetation, water, mountain, building, ground, person) from SegFormer-B0 "
        "trained on ADE20K. Output: soft masks at 1/4 input resolution. Functions: "
        + ", ".join(f"{n} {w}x{h}" for n, (h, w) in FUNCTIONS.items()))
    mlmodel.author = f"{MODEL_ID}, converted by tools/scene-segmentation/convert.py"
    mlmodel.license = "NVIDIA Source Code License for SegFormer (non-commercial use only)"
    mlmodel.user_defined_metadata["groups"] = json.dumps(list(GROUPS))
    mlmodel.user_defined_metadata["functions"] = json.dumps(FUNCTIONS)
    shutil.rmtree(OUT, ignore_errors=True)
    mlmodel.save(OUT)
    print("wrote", OUT)

    # Parity fixture: PyTorch output on the test photo, for the Swift test to compare against.
    src = os.path.join(FIXTURES, "scene-landscape.jpg")
    if os.path.exists(src):
        h, w = FUNCTIONS["landscape"]
        img = Image.open(src).convert("RGB").resize((w, h), Image.BILINEAR)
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
