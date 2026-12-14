"""Converts EfficientViT-Seg B2 (ADE20K) into SceneMasksModel.mlpackage for LightsmithKit.

    python3.12 -m venv .venv && .venv/bin/pip install -r requirements.txt
    .venv/bin/python convert.py [path/to/efficientvit_seg_b2_ade20k.pt]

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
OUT = os.path.join(ROOT, "Packages/LightsmithKit/Sources/LightsmithKit/Resources/SceneMasksModel.mlpackage")
FIXTURES = os.path.join(ROOT, "Packages/LightsmithKit/Tests/LightsmithKitTests/Fixtures")

# Function name -> (height, width). One fixed-size function per aspect, sharing weights. 512 px
# short side, near the scale B2 was trained at (ADE20K, 512 crops): at 768 it read a lakeside
# portrait's treeline as wall. The colour-guided upsample (`GuidedMask`) makes up the edges.
# Enumerated input shapes converted fine but crashed Core ML on load (SIGBUS) on macOS 26.
FUNCTIONS = {"landscape": (512, 768), "portrait": (768, 512), "square": (512, 512)}


def main():
    import shutil, tempfile
    model = load(sys.argv[1] if len(sys.argv) > 1 else None)
    tmp = tempfile.mkdtemp()
    desc = ct.utils.MultiFunctionDescriptor()
    for name, (h, w) in FUNCTIONS.items():
        # torch.export: the model reads tensor shapes at run time, which tracing bakes in badly.
        traced = torch.export.export(model, (torch.rand(1, 3, h, w) * 255,)).run_decompositions({})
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
        f"Scene masks ({', '.join(GROUPS)}) from EfficientViT-Seg B2 "
        "trained on ADE20K. Output: soft masks at 1/8 input resolution. Functions: "
        + ", ".join(f"{n} {w}x{h}" for n, (h, w) in FUNCTIONS.items()))
    mlmodel.author = f"{MODEL_ID}, converted by tools/scene-segmentation/convert.py"
    mlmodel.license = "Apache-2.0 (EfficientViT code and weights, MIT Han Lab)"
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
