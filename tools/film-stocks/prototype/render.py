"""Comparison sheets as reviewed during planning. Run after `measure.py exposure` (reads evs.json).

    python render.py sheets  DSCF3478 DSCF2440 ...   # no edit | global | 66/33 | local, H−100 S+100
    python render.py edits   DSCF2977 ...            # Portra with each Light edit, one strip per frame

Writes JPEGs into out/.
"""
import os, sys, json
import numpy as np
from PIL import Image, ImageDraw, ImageFont
exec(open('blend.py').read())

os.makedirs('out', exist_ok=True)
try:
    FONT = ImageFont.truetype('DejaVuSans.ttf', 24)
except OSError:
    FONT = ImageFont.load_default()
EVS = json.load(open('evs.json')) if os.path.exists('evs.json') else {}


def small(f, landscape=900, portrait=(640, 960)):
    enc = np.load(f'raws/{f}_srgb.npy'); im = Image.fromarray((enc*255+.5).astype(np.uint8))
    im.thumbnail(portrait if im.height > im.width else (landscape, landscape))
    return decode_cctf(np.asarray(im).astype(float)/255, 'sRGB')


def sheet(panels, path):
    h, w = panels[0][1].shape[:2]; gap, top = 10, 44
    img = Image.new('RGB', (len(panels)*(w+gap)+gap, h+top+gap), (16, 16, 16)); d = ImageDraw.Draw(img)
    for i, (lab, t) in enumerate(panels):
        x = gap + i*(w+gap); d.text((x+4, 10), lab, fill='white', font=FONT)
        img.paste(Image.fromarray((np.clip(t, 0, 1)*255+.5).astype(np.uint8)), (x, top))
    img.save(path, quality=94); print(path, img.size)


def cmd_sheets(frames):
    mixes = [('global', 1.0), ('66% global / 33% local', 0.66), ('local', 0.0)]
    for f in frames:
        ev = EVS[f]; lin = small(f); L = stopsmap(lin, ev)
        both = lambda wB: blend_fn(wB, 'sh')(L, 1, 0) + blend_fn(wB, 'hi')(L, 0, -1)
        sheet([('Portra 400 · no edit', finish(lin, ev, np.zeros_like(L)))] +
              [(m, finish(lin, ev, both(w))) for m, w in mixes], f'out/sheet_{f}.jpg')


def cmd_edits(frames):
    lut = read_cube('baked/portra400_log48.cube')
    edits = [('no edit', {}), ('Exposure −1', dict(exposure=-1)), ('Exposure +1', dict(exposure=1)),
             ('Contrast −60', dict(contrast=-0.6)), ('Contrast +60', dict(contrast=0.6)),
             ('Highlights −100', dict(highlights=-1)), ('Shadows +100', dict(shadows=1)),
             ('Whites +100', dict(whites=1)), ('Blacks +100', dict(blacks=1))]
    for f in frames:
        lin = small(f, 300, (220, 330)); ev = EVS[f]
        sheet([(lab, render(lin, lut, ev, **kw)) for lab, kw in edits], f'out/edits_{f}.jpg')


if __name__ == '__main__':
    {'sheets': cmd_sheets, 'edits': cmd_edits}[sys.argv[1]](sys.argv[2:])
