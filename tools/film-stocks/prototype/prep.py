"""Decode RAFs for the prototypes: LibRaw linear decode at half size, sRGB primaries, scaled so
its overall brightness (log-average) matches the camera JPEG embedded in the RAF, then
sRGB-encoded and saved as raws/<name>_srgb.npy. Prints each frame's ISO, DR mode, exposure
comp and the brightness gain.

    python prep.py ../../../samples/*.RAF /path/to/more/*.RAF

The RAFs are copied (linked) into raws/ so the other scripts find them by name.
"""
import io, os, sys, shutil
import numpy as np, rawpy, exiv2
from PIL import Image
from spektrafilm_lut_creator.color_spaces import encode_cctf, decode_cctf

W = np.array([0.2126, 0.7152, 0.0722])


def mlog(a):
    y = a @ W
    y = y[y > 1e-4]
    return np.exp(np.mean(np.log(y)))


def metadata(path):
    im = exiv2.ImageFactory.open(path)
    im.readMetadata()
    keys = {'Exif.Photo.ISOSpeedRatings': 'ISO', 'Exif.Photo.ExposureBiasValue': 'comp',
            'Exif.Fujifilm.DevelopmentDynamicRange': 'DR', 'Exif.Fujifilm.FilmMode': 'film'}
    return {keys[d.key()]: d.print() for d in im.exifData() if d.key() in keys}


def prep(path):
    name = os.path.splitext(os.path.basename(path))[0]
    os.makedirs('raws', exist_ok=True)
    dest = os.path.join('raws', name + '.RAF')
    if not os.path.exists(dest):
        try:
            os.symlink(os.path.abspath(path), dest)
        except OSError:
            shutil.copy(path, dest)
    with rawpy.imread(dest) as r:
        lin = r.postprocess(use_camera_wb=True, output_bps=16, half_size=True, no_auto_bright=True,
                            gamma=(1, 1), output_color=rawpy.ColorSpace.sRGB).astype(np.float64) / 65535
        thumb = r.extract_thumb()
    jpg = np.asarray(Image.open(io.BytesIO(thumb.data)).convert('RGB')).astype(float) / 255
    gain = mlog(decode_cctf(jpg, 'sRGB')) / mlog(lin)
    out = np.clip(encode_cctf(np.clip(lin * gain, 0, None), 'sRGB'), 0, 1)
    np.save(f'raws/{name}_srgb.npy', out.astype(np.float32))
    print(name, metadata(dest), f'gain {np.log2(gain):+.2f} EV, sensor-clipped {(lin.max(-1) > 0.98).mean()*100:.2f}%')


if __name__ == '__main__':
    for p in sys.argv[1:]:
        prep(p)
