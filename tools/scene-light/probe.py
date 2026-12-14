"""Spike: can MobileCLIP tell the light a photo was taken in? (docs/AUTO-PLAN.md, skin ceiling)

Scores each photo against a few prompts per lighting class (zero-shot) and prints the class
probabilities. Input: the contact sheets' renders (build/auto-sheets/<sample>/<image>.jpg,
from `LIGHTSMITH_SAMPLES=1 swift test --filter AutoSheetTests`).

    .venv/bin/python probe.py [--model MobileCLIP2-S0] [--image opened] [--labels labels.txt]

labels.txt (optional): the owner's answer for each frame (format in the file: a photo line,
then `class Y/N` pairs; several Ys allowed). Prints whether the model's pick is one of them.
"""
import argparse
import pathlib
import time

import open_clip
import torch
from PIL import Image

ROOT = pathlib.Path(__file__).resolve().parents[2]

CLASSES = {
    "sun": ["a photo taken in bright direct sunlight",
            "a photo in harsh midday sun with hard shadows",
            "a sunny day photo with strong contrast"],
    "shade": ["a photo taken in open shade",
              "a photo of people in the shade on a sunny day",
              "a photo in soft shade under trees"],
    "overcast": ["a photo taken on an overcast day",
                 "a photo under a cloudy grey sky with soft flat light"],
    "golden": ["a photo taken at golden hour",
               "a photo in warm low evening sunlight",
               "a photo lit by the setting sun"],
    "dusk": ["a photo taken at dusk",
             "a photo taken at blue hour after sunset",
             "a photo in dim twilight"],
    "indoor": ["a photo taken indoors",
               "a photo taken inside under artificial light",
               "an indoor photo lit by lamps"],
    "night": ["a photo taken at night",
              "a night photo lit by firelight or street lights"],
}


def text_embeddings(model, tokenizer, classes):
    """One unit vector per class: its prompts' embeddings, each normalised, averaged."""
    with torch.no_grad():
        text = []
        for prompts in classes.values():
            t = model.encode_text(tokenizer(prompts))
            t = t / t.norm(dim=-1, keepdim=True)
            m = t.mean(0)
            text.append(m / m.norm())
        return torch.stack(text)


def read_labels(path):
    """{sample: {classes marked Y}}, photos with no Y left out."""
    labels, sample = {}, None
    for line in path.read_text().splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        if not line.startswith(" "):
            sample = line.split()[0]
            continue
        words = line.split()
        ys = {c for c, v in zip(words[::2], words[1::2]) if v.upper() == "Y"}
        if sample and ys:
            labels[sample] = ys
    return labels


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", default="MobileCLIP2-S0")
    ap.add_argument("--pretrained", default=None)
    ap.add_argument("--image", default="opened", help="which sheet image: opened, camera, owner")
    ap.add_argument("--labels", default=None)
    a = ap.parse_args()

    pretrained = a.pretrained or dict(open_clip.list_pretrained())[a.model]
    model, _, preprocess = open_clip.create_model_and_transforms(a.model, pretrained=pretrained)
    model.eval()
    tokenizer = open_clip.get_tokenizer(a.model)

    names = list(CLASSES)
    text = text_embeddings(model, tokenizer, CLASSES)
    scale = float(model.logit_scale.exp())  # the model's own (100 for CLIPs, ~110 SigLIP)

    sheets = ROOT / "build/auto-sheets"
    files = sorted(p / f"{a.image}.jpg" for p in sheets.iterdir() if (p / f"{a.image}.jpg").exists())
    labels = read_labels(pathlib.Path(a.labels)) if a.labels else {}
    print(f"{a.model} ({pretrained}), {a.image}.jpg, {len(files)} photos")
    print("sample     " + " ".join(f"{n:>8}" for n in names) + "   best")
    right = total = 0
    seconds = 0.0
    for f in files:
        image = preprocess(Image.open(f).convert("RGB")).unsqueeze(0)
        t0 = time.time()
        with torch.no_grad():
            v = model.encode_image(image)
        seconds += time.time() - t0
        v = v / v.norm(dim=-1, keepdim=True)
        p = (scale * v @ text.T).softmax(-1)[0]
        best = names[int(p.argmax())]
        sample = f.parent.name
        mark = ""
        if sample in labels:
            total += 1
            ok = best in labels[sample]
            right += ok
            mark = "  ok" if ok else f"  (owner: {'/'.join(sorted(labels[sample]))})"
        print(f"{sample:10s} " + " ".join(f"{x:8.2f}" for x in p.tolist()) + f"   {best}{mark}")
    print(f"image encoder: {1000 * seconds / max(len(files), 1):.0f} ms per photo on this Mac's CPU")
    if total:
        print(f"agrees with the owner on {right} of {total}")


if __name__ == "__main__":
    main()
