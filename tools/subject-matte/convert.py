"""Converts MEMatte ViT-S (real-world checkpoint) into SubjectMatte.mlpackage for LightsmithKit.

    python3.12 -m venv .venv && .venv/bin/pip install -r requirements.txt
    .venv/bin/python convert.py path/to/MEMatte_ViTS_realworld.pth [photo.png trimap.png]

The checkpoint is MEMatte's "ViT-S, real-world" (https://github.com/linyiheng123/MEMatte). With a
photo and trimap (any size; fitted into the landscape or portrait function and padded), it also
compares Core ML with PyTorch (macOS only).
"""
import json, os, shutil, sys, tempfile, time

import numpy as np
import torch
import coremltools as ct

sys.path.insert(0, os.path.dirname(__file__))
from matte_model import SubjectMatte

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "../.."))
OUT = os.path.join(ROOT, "Packages/LightsmithKit/Sources/LightsmithKit/Resources/SubjectMatte.mlpackage")

# Function name -> (height, width): the half-size picture's long edge on the X-T1 (2448) and its
# 2:3 short edge, each rounded up to a multiple of 32. Other shapes are fitted inside and padded.
# One fixed-size function per orientation, sharing weights (enumerated shapes crashed Core ML on
# load on macOS 26, tools/scene-segmentation).
FUNCTIONS = {"landscape": (1632, 2464), "portrait": (2464, 1632)}
# Tokens per routed block (2, 5, 8, 11): MEMatte kept up to 410, 8358, 7568 and 0 of 16016 on the
# sample photos at 2448 (Subject, trimap 3 % in, 1.5 % out); its result moved visibly at 6144.
KEEP = [1024, 10240, 10240, 1024]


def main():
    weights = sys.argv[1]
    tmp = tempfile.mkdtemp()
    desc = ct.utils.MultiFunctionDescriptor()
    for name, (h, w) in FUNCTIONS.items():
        model = SubjectMatte(h, w, KEEP).load(weights)
        example = (torch.rand(1, 3, h, w), torch.rand(1, 1, h, w))
        traced = torch.export.export(model, example).run_decompositions({})
        ml = ct.convert(
            traced,
            inputs=[ct.ImageType(name="image", shape=(1, 3, h, w), scale=1 / 255, color_layout=ct.colorlayout.RGB),
                    ct.ImageType(name="trimap", shape=(1, 1, h, w), scale=1 / 255, color_layout=ct.colorlayout.GRAYSCALE)],
            outputs=[ct.ImageType(name="alpha", color_layout=ct.colorlayout.GRAYSCALE_FLOAT16)],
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
        "Alpha matte from a picture and a trimap (0 sure out, 128 unsure, 255 sure in), MEMatte ViT-S "
        "real-world. Functions: " + ", ".join(f"{n} {w}x{h}" for n, (h, w) in FUNCTIONS.items()))
    mlmodel.author = "MEMatte (Lin et al., AAAI 2025), converted by tools/subject-matte/convert.py"
    mlmodel.license = "MIT per MEMatte's README (no LICENSE file in the repository)"
    mlmodel.user_defined_metadata["functions"] = json.dumps(FUNCTIONS)
    mlmodel.user_defined_metadata["keep"] = json.dumps(KEEP)
    shutil.rmtree(OUT, ignore_errors=True)
    mlmodel.save(OUT)
    print("wrote", OUT)

    if len(sys.argv) > 3:
        compare(weights, sys.argv[2], sys.argv[3])


def compare(weights, photo, trimap):
    from PIL import Image
    pic, tri = Image.open(photo).convert("RGB"), Image.open(trimap).convert("L")
    name = "landscape" if pic.width >= pic.height else "portrait"
    h, w = FUNCTIONS[name]
    k = min(w / pic.width, h / pic.height)
    sw, sh = round(pic.width * k), round(pic.height * k)
    canvas, tcanvas = Image.new("RGB", (w, h)), Image.new("L", (w, h))
    canvas.paste(pic.resize((sw, sh), Image.LANCZOS)); tcanvas.paste(tri.resize((sw, sh), Image.NEAREST))
    x = torch.from_numpy(np.asarray(canvas).copy()).permute(2, 0, 1)[None].float() / 255
    t = torch.from_numpy(np.asarray(tcanvas).copy())[None, None].float() / 255
    with torch.no_grad():
        ref = SubjectMatte(h, w, KEEP).load(weights)(x, t)[0, 0].numpy()
    ml = ct.models.MLModel(OUT, function_name=name, compute_units=ct.ComputeUnit.ALL)
    for i in range(3):
        start = time.time()
        out = ml.predict({"image": canvas, "trimap": tcanvas})["alpha"]
        print(f"Core ML {name}, run {i + 1}: {time.time() - start:.2f} s")
    a = np.asarray(out, np.float32)  # GRAYSCALE_FLOAT16: 0…1
    unsure = np.asarray(tcanvas) == 128
    d = np.abs(a - ref)[unsure] * 255
    print(f"Core ML vs PyTorch over the unsure pixels: mean {d.mean():.2f}, >8 levels {np.mean(d > 8) * 100:.3f} %, max {d.max():.1f}")


if __name__ == "__main__":
    main()
