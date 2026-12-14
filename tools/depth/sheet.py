"""Contact sheet of DepthSpikeProbeTests' pictures: per photo, the guide, the depth, the defocus
map now and the map from depth, side by side (docs/depth-spike.md).

    python sheet.py <LIGHTSMITH_OUT> [width of each, default 500]
"""
import sys
from pathlib import Path
from PIL import Image, ImageDraw

out = Path(sys.argv[1])
each = int(sys.argv[2]) if len(sys.argv) > 2 else 500
labels = ["photo", "depth", "blur map now", "blur map from depth"]
for guide in sorted(out.glob("*-1-guide.png")):
    name = guide.name.removesuffix("-1-guide.png")
    parts = [Image.open(out / f"{name}-{i}-{k}.png").convert("RGB")
             for i, k in [(1, "guide"), (2, "depth"), (3, "defocus-now"), (4, "from-depth")]]
    h = round(parts[0].height * each / parts[0].width)
    sheet = Image.new("RGB", (each * 4, h + 24), "white")
    d = ImageDraw.Draw(sheet)
    for i, p in enumerate(parts):
        sheet.paste(p.resize((each, h), Image.LANCZOS), (i * each, 24))
        d.text((i * each + 6, 6), labels[i], fill="black")
    sheet.save(out / f"{name}-sheet.jpg", quality=88)
    print(out / f"{name}-sheet.jpg")
