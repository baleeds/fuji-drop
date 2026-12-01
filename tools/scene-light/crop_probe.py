"""Spike, second try: classify the light on the people, from a crop around their faces.

Faces from SkinLumaProbeTests (build/auto-sheets/skin-luma.json: centres and widths in the
1500 px masks' frame, top-left origin). Each photo's crop: the union of its faces, widened
to 3 face widths around each, on camera.jpg. Photos with no faces use the whole frame.
"""
import json, pathlib, sys
import open_clip, torch
from PIL import Image
from probe import read_labels, ROOT

CLASSES = {
    "sun": ["a photo of a person in bright direct sunlight", "a person's face lit by harsh sun with hard shadows"],
    "shade": ["a photo of a person in the shade", "a person's face in soft open shade"],
    "overcast": ["a photo of a person on an overcast day", "a person in soft flat light under a grey sky"],
    "golden": ["a photo of a person lit by golden hour sunlight", "a person's face lit by low warm evening sun"],
    "dusk": ["a photo of a person at dusk", "a person in dim blue twilight after sunset"],
    "indoor": ["a photo of a person indoors", "a person lit by indoor lights"],
    "night": ["a photo of a person at night", "a person lit by firelight in the dark"],
}
model_name = sys.argv[1] if len(sys.argv) > 1 else "MobileCLIP2-S2"
model, _, pre = open_clip.create_model_and_transforms(model_name, pretrained=dict(open_clip.list_pretrained())[model_name])
model.eval(); tok = open_clip.get_tokenizer(model_name)
names = list(CLASSES)
with torch.no_grad():
    text = []
    for n in names:
        t = model.encode_text(tok(CLASSES[n])); t = t / t.norm(dim=-1, keepdim=True); m = t.mean(0); text.append(m / m.norm())
    text = torch.stack(text)
faces = {}
for f in json.loads((ROOT / "build/auto-sheets/skin-luma.json").read_text()):
    faces.setdefault(f["sample"], []).append(f)
labels = read_labels(pathlib.Path("labels.txt"))
right = total = 0
for sample in sorted(faces):
    im = Image.open(ROOT / f"build/auto-sheets/{sample}/camera.jpg").convert("RGB")
    s = max(im.size) / 1500
    boxes = [(f["x"] - 1.5 * f["width"], f["y"] - 1.5 * f["width"], f["x"] + 1.5 * f["width"], f["y"] + 2.0 * f["width"]) for f in faces[sample]]
    box = [max(0, min(b[0] for b in boxes) * s), max(0, min(b[1] for b in boxes) * s),
           min(im.width, max(b[2] for b in boxes) * s), min(im.height, max(b[3] for b in boxes) * s)]
    crop = im.crop(tuple(int(v) for v in box))
    with torch.no_grad():
        v = model.encode_image(pre(crop).unsqueeze(0)); v = v / v.norm(dim=-1, keepdim=True)
    p = (100 * v @ text.T).softmax(-1)[0]; best = names[int(p.argmax())]
    ok = best in labels.get(sample, {best}); total += 1; right += ok
    print(f"{sample} {' '.join(f'{x:5.2f}' for x in p.tolist())}  {best:8s} {'ok' if ok else '(owner: ' + '/'.join(labels[sample]) + ')'}")
print("classes:", " ".join(names)); print(f"agrees on {right} of {total} photos with faces")
