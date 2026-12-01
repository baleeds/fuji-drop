import numpy as np
from PIL import Image
exec(open('localtone.py').read())
from scipy.ndimage import gaussian_filter
def Lstar(rgb):
    Y = decode_cctf(np.clip(rgb, 0, 1), 'sRGB') @ Wt
    return np.where(Y > 0.008856, 116*np.cbrt(Y) - 16, 903.3*Y)
def load(f, size=1600):
    enc = np.load(f'raws/{f}_srgb.npy'); im = Image.fromarray((enc*255+.5).astype(np.uint8)); im.thumbnail((size, size))
    return decode_cctf(np.asarray(im).astype(float)/255, 'sRGB')
photos = [('DSCF3377', 1.31), ('DSCF2977', 1.11), ('DSCF2065', 1.31)]
bands = [(-6, -3, 'deep shadow'), (-3, -1, 'shadow'), (-1, 1, 'mid'), (1, 2.5, 'bright'), (2.5, 6, 'highlight')]
