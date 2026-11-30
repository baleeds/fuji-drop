"""Bake exposure-matched sRGB->sRGB film LUTs with spektrafilm (CC BY-SA 4.0 data, GPLv3 code)."""
import sys, numpy as np
from spektrafilm.runtime.params_builder import digest_params, init_params
from spektrafilm.runtime.pipeline import SimulationPipeline
from spektrafilm_lut_creator.color_spaces import decode_cctf, encode_cctf, get

def pipeline(film, paper):
    p = init_params(film_profile=film, print_profile=paper)
    p.debug.lut_mode = True
    prim = get("sRGB").primaries
    p.io.input_color_space = prim; p.io.output_color_space = prim
    p.io.input_cctf_decoding = False; p.io.output_cctf_encoding = False
    p = digest_params(p)
    if p.film.is_positive:
        p.io.scan_film = True          # slides are viewed (scanned) directly, not printed
    return SimulationPipeline(p), p.film.is_positive

def run(pipe, lin):
    return np.asarray(pipe.process(lin.astype(np.float32)), dtype=float)

def levels(pipe, gain):
    """Output for input black and white at `gain` (linear): the scanner's black and white points."""
    ends = run(pipe, np.array([[[0.0, 0.0, 0.0], [1.0, 1.0, 1.0]]]) * gain)[0]
    return ends[0], ends[1]

def scan(y, black, white):
    """Scanner white/black-point correction, per channel (lut_mode turns spektrafilm's off)."""
    return (y - black) / (white - black)

def matched_gain(pipe, target=0.18):
    """Gain on the input so linear mid-grey comes out at `target` after levels (bisection in stops)."""
    lo, hi = -6.0, 6.0
    grey = np.full((1, 1, 3), 0.18)
    for _ in range(40):
        mid = (lo + hi) / 2
        b, w = levels(pipe, 2 ** mid)
        y = scan(run(pipe, grey * 2 ** mid)[0, 0], b, w)
        lum = 0.2126 * y[0] + 0.7152 * y[1] + 0.0722 * y[2]
        # Negatives print brighter with more exposure, slides too (scanned positive).
        if lum < target: lo = mid
        else: hi = mid
    return 2 ** ((lo + hi) / 2)

def bake(film, paper, out, n=33):
    pipe, positive = pipeline(film, paper)
    gain = matched_gain(pipe)
    g = np.linspace(0, 1, n)
    b, gg, r = np.meshgrid(g, g, g, indexing="ij")          # red fastest when flattened
    enc = np.stack([r, gg, b], -1).reshape(n * n, n, 3)
    lin = decode_cctf(enc, "sRGB") * gain
    black, white = levels(pipe, gain)
    res = encode_cctf(np.clip(scan(run(pipe, lin), black, white), 0, None), "sRGB").reshape(-1, 3)
    res = np.clip(res, 0, 1)
    with open(out, "w") as f:
        f.write(f'TITLE "{film} on {"(scanned)" if positive else paper}"\n')
        f.write("# spektrafilm by Andrea Volpato - https://github.com/andreavolpato/spektrafilm - CC BY-SA 4.0\n")
        f.write(f"# Baked sRGB->sRGB, mid-grey matched (input gain {gain:.3f}), scanner levels per channel, lut_mode (no grain/halation)\n")
        f.write(f"LUT_3D_SIZE {n}\n")
        for v in res: f.write(f"{v[0]:.6f} {v[1]:.6f} {v[2]:.6f}\n")
    print(f"{out}: gain {gain:.3f} ({np.log2(gain):+.2f} stops), positive={positive}")

if __name__ == "__main__":
    bake(sys.argv[1], sys.argv[2], sys.argv[3])
