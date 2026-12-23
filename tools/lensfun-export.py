"""Lensfun's lens calibrations as LightsmithKit's Resources/LensShading.json (CC BY-SA 3.0, licence
in Resources/LENSFUN_LICENSE.txt).

Reads Lensfun's XML database (a folder of *.xml; lensfunpy's copy is lensfunpy/db_files) and keeps,
per lens, its calibration's crop factor and aspect ratio and:
  vignetting: [focal mm, f-number, k1, k2, k3], "pa" model, the farthest focus distance measured;
  distortion: [focal mm, model, k1, k2, k3], model 0 ptlens (a, b, c), 1 poly3 (k1), 2 poly5 (k1, k2);
              rectilinear lenses only (a fisheye's is relative to its own projection).

    python3 -I tools/lensfun-export.py <lensfun db folder> Packages/LightsmithKit/Sources/LightsmithKit/Resources/LensShading.json
"""
import glob, json, os, sys
import xml.etree.ElementTree as ET


def plain(el, tag):
    """The element's `tag` text without a lang attribute (Lensfun's English name)."""
    for child in el.findall(tag):
        if 'lang' not in child.attrib:
            return (child.text or '').strip()
    child = el.find(tag)
    return (child.text or '').strip() if child is not None else None


def aspect(text):
    if not text:
        return 1.5
    if ':' in text:
        a, b = (float(x) for x in text.split(':'))
        return max(a, b) / min(a, b)
    v = float(text)
    return max(v, 1 / v)


def f(el, name, default=0.0):
    return float(el.attrib.get(name, default))


folder, out_path = sys.argv[1], sys.argv[2]
lenses, seen = [], set()
for path in sorted(glob.glob(os.path.join(folder, '*.xml'))):
    for lens in ET.parse(path).getroot().findall('lens'):
        maker, model = plain(lens, 'maker'), plain(lens, 'model')
        calib = lens.find('calibration')
        crop = round(float(lens.findtext('cropfactor') or 1), 3)
        # The same lens on several mounts is listed once per crop factor (its calibrations differ).
        if not maker or not model or calib is None or (maker, model, crop) in seen:
            continue
        lens_type = (lens.findtext('type') or 'rectilinear').strip()
        vig = {}
        for v in calib.findall('vignetting'):
            if v.attrib.get('model') != 'pa':
                continue
            key = (round(f(v, 'focal'), 2), round(f(v, 'aperture'), 2))
            distance = f(v, 'distance', 1000)
            if key not in vig or distance > vig[key][0]:
                vig[key] = (distance, [round(f(v, k), 6) for k in ('k1', 'k2', 'k3')])
        dist = {}
        if lens_type == 'rectilinear':
            for d in calib.findall('distortion'):
                m = d.attrib.get('model')
                if m == 'ptlens':
                    row = [0, f(d, 'a'), f(d, 'b'), f(d, 'c')]
                elif m == 'poly3':
                    row = [1, f(d, 'k1'), 0.0, 0.0]
                elif m == 'poly5':
                    row = [2, f(d, 'k1'), f(d, 'k2'), 0.0]
                else:
                    continue
                dist[round(f(d, 'focal'), 2)] = [row[0]] + [round(x, 6) for x in row[1:]]
        if not vig and not dist:
            continue
        seen.add((maker, model, crop))
        entry = {'maker': maker, 'model': model, 'crop': crop,
                 'aspect': round(aspect(lens.findtext('aspect-ratio')), 4)}
        if vig:
            entry['vignetting'] = [[fo, ap, *k] for (fo, ap), (_, k) in sorted(vig.items())]
        if dist:
            entry['distortion'] = [[fo, *row] for fo, row in sorted(dist.items())]
        lenses.append(entry)

json.dump({'source': 'Lensfun database (lensfun.github.io), CC BY-SA 3.0', 'lenses': lenses},
          open(out_path, 'w'), separators=(',', ':'))
print(len(lenses), 'lenses;', sum('vignetting' in l for l in lenses), 'with vignetting,',
      sum('distortion' in l for l in lenses), 'with distortion')
