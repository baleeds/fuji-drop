"""Log-input film LUTs: input code c in 0..1 is scene-linear x = 0.18 * 2**(14c - 8) (sRGB primaries),
output sRGB display. Mid-grey matched, scanner levels per channel."""
import sys, numpy as np, bake
LO, SPAN = -8.0, 14.0
def to_lin(c): return 0.18 * 2 ** (SPAN * c + LO)
def to_code(x): return np.clip((np.log2(np.maximum(x, 1e-12) / 0.18) - LO) / SPAN, 0, 1)
def bake_log(film, paper, out, n=48):
    pipe, positive = bake.pipeline(film, paper)
    gain = bake.matched_gain(pipe)
    black, white = bake.run(pipe, np.array([[[to_lin(0.0)] * 3, [to_lin(1.0)] * 3]]) * gain)[0]
    # Scanner levels: black from the darkest input, white from the film's maximum (paper white).
    g = np.linspace(0, 1, n); b, gg, r = np.meshgrid(g, g, g, indexing="ij")
    code = np.stack([r, gg, b], -1).reshape(n * n, n, 3)
    res = bake.run(pipe, to_lin(code) * gain)
    res = bake.scan(res, black, white)
    res = np.clip(bake.encode_cctf(np.clip(res, 0, None), "sRGB"), 0, 1).reshape(-1, 3)
    with open(out, "w") as f:
        f.write(f'TITLE "{film} log-in"\n# spektrafilm by Andrea Volpato - CC BY-SA 4.0\n')
        f.write(f"# input: 0.18*2^(14c-8) linear sRGB primaries; output sRGB; gain {gain:.3f}\nLUT_3D_SIZE {n}\n")
        for v in res: f.write(f"{v[0]:.6f} {v[1]:.6f} {v[2]:.6f}\n")
    print(out, f"gain {gain:.3f}")
if __name__ == "__main__":
    bake_log(sys.argv[1], sys.argv[2], sys.argv[3])
