"""Converts a zero-shot light classifier to Core ML for Auto's scene rules (docs/AUTO-PLAN.md, A8).

The model is a CLIP image encoder with the light prompts' text embeddings (probe.py's CLASSES,
averaged per class) baked in as its last layer, so the app runs only the image half and gets
one probability per light class. The class names are in the model's metadata ("classes").

Input "image": the photo as opened, sRGB, square (the app crops the centre, as the probe's
preprocessing does) at the model's size. Output "probabilities": one per class, summing to 1.

    .venv/bin/python convert.py --model ViT-B-32-256 --pretrained datacomp_s34b_b86k

Writes ../../Packages/LightsmithKit/Sources/LightsmithKit/Resources/SceneLight.mlpackage and checks
it against PyTorch on the contact sheets' opened renders (build/auto-sheets/*/opened.jpg).
"""
import argparse
import pathlib

import coremltools as ct
import numpy as np
import open_clip
import torch
from coremltools.optimize.coreml import (OpLinearQuantizerConfig, OpPalettizerConfig, OptimizationConfig,
                                         linear_quantize_weights, palettize_weights)
from PIL import Image

from probe import CLASSES, text_embeddings

ROOT = pathlib.Path(__file__).resolve().parents[2]
OUT = ROOT / "Packages/LightsmithKit/Sources/LightsmithKit/Resources/SceneLight.mlpackage"


class Classifier(torch.nn.Module):
    """Pixels 0…1 → light class probabilities."""

    def __init__(self, visual, mean, std, text, scale):
        super().__init__()
        self.visual = visual
        self.register_buffer("mean", torch.tensor(mean).view(1, 3, 1, 1))
        self.register_buffer("std", torch.tensor(std).view(1, 3, 1, 1))
        self.register_buffer("text", text)
        self.scale = scale

    def forward(self, x):
        v = self.visual((x - self.mean) / self.std)
        v = v / v.norm(dim=-1, keepdim=True)
        return (self.scale * v @ self.text.T).softmax(-1)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", required=True)
    ap.add_argument("--pretrained", required=True)
    ap.add_argument("--licence", required=True, help="the weights' licence, recorded in the model")
    ap.add_argument("--bits", type=int, default=8, help="weights: 8 (linear) or 4/6 (palettized, per group of 16 channels)")
    a = ap.parse_args()

    model, _, preprocess = open_clip.create_model_and_transforms(a.model, pretrained=a.pretrained)
    model.eval()
    tokenizer = open_clip.get_tokenizer(a.model)
    names = list(CLASSES)
    text = text_embeddings(model, tokenizer, CLASSES)
    size = model.visual.image_size
    size = size[0] if isinstance(size, (tuple, list)) else size
    norm = next(t for t in preprocess.transforms if t.__class__.__name__ == "Normalize")
    net = Classifier(model.visual, norm.mean, norm.std, text, float(model.logit_scale.exp())).eval()

    example = torch.rand(1, 3, size, size)
    traced = torch.jit.trace(net, example)
    ml = ct.convert(
        traced,
        inputs=[ct.ImageType(name="image", shape=example.shape, scale=1 / 255.0, color_layout=ct.colorlayout.RGB)],
        outputs=[ct.TensorType(name="probabilities")],
        minimum_deployment_target=ct.target.iOS18,
        compute_precision=ct.precision.FLOAT16,
    )
    if a.bits == 8:
        ml = linear_quantize_weights(ml, OptimizationConfig(global_config=OpLinearQuantizerConfig(mode="linear_symmetric")))
    else:
        ml = palettize_weights(ml, OptimizationConfig(global_config=OpPalettizerConfig(
            nbits=a.bits, granularity="per_grouped_channel", group_size=16)))
    ml.short_description = "Light a photo was taken in (Lightsmith Auto, docs/AUTO-PLAN.md A8): zero-shot CLIP, prompts baked in."
    ml.author = f"open_clip {a.model} ({a.pretrained})"
    ml.license = a.licence
    ml.user_defined_metadata["classes"] = ",".join(names)
    OUT.parent.mkdir(parents=True, exist_ok=True)
    ml.save(str(OUT))
    print(f"wrote {OUT} ({size}px input, classes {names})")

    # Against PyTorch on the sheets, cropped the way the app crops (the centre square).
    sheets = sorted((ROOT / "build/auto-sheets").glob("*/opened.jpg"))
    agree, worst = 0, 0.0
    for f in sheets:
        im = Image.open(f).convert("RGB")
        w, h = im.size
        s = min(w, h)
        im = im.crop(((w - s) // 2, (h - s) // 2, (w + s) // 2, (h + s) // 2)).resize((size, size), Image.BICUBIC)
        with torch.no_grad():
            p_torch = net(torch.from_numpy(np.asarray(im)).permute(2, 0, 1)[None].float() / 255)[0].numpy()
        p_ml = np.asarray(ml.predict({"image": im})["probabilities"]).reshape(-1)
        agree += int(p_torch.argmax() == p_ml.argmax())
        worst = max(worst, float(np.abs(p_torch - p_ml).max()))
    print(f"Core ML vs PyTorch on {len(sheets)} sheets: same pick on {agree}, largest probability gap {worst:.3f}")


if __name__ == "__main__":
    main()
