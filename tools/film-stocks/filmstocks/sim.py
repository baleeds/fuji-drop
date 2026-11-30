"""spektrafilm, wrapped as the film engine uses it: scene-linear light in, display sRGB out.

A stock is a film (negative or slide) plus, for a negative, the print paper it's printed on; a
slide is scanned directly. spektrafilm's `lut_mode` turns off its spatial and random effects
(grain, halation, diffusion) and its own scanner levels, so this module applies:

- a fixed input gain, chosen so linear mid-grey (0.18) comes out at display mid-grey (luminance
  0.18 linear) after the scan: every stock starts at the same brightness;
- scanner levels per channel: black from the darkest light the log range covers, white from
  the brightest, measured at that gain, so each stock spans the full display range.

Both use the same levels, so mid-grey matching holds in the final table (unlike the planning
prototype: `docs/FILM-PLAN.md`, M0).
"""
import numpy as np
from spektrafilm.runtime.params_builder import digest_params, init_params
from spektrafilm.runtime.pipeline import SimulationPipeline
from spektrafilm_lut_creator.color_spaces import encode_cctf, get

from . import logspace

LUMA = np.array([0.2126, 0.7152, 0.0722])
# The log range's ends: the darkest and brightest light the table takes.
ENDS = np.array([[logspace.to_linear(0.0)] * 3, [logspace.to_linear(1.0)] * 3])


class Simulation:
    def __init__(self, film, paper=None):
        """`paper`: the print profile a negative is printed on; none for a slide."""
        p = init_params(film_profile=film, **({"print_profile": paper} if paper else {}))
        p.debug.lut_mode = True
        primaries = get("sRGB").primaries
        p.io.input_color_space = primaries
        p.io.output_color_space = primaries
        p.io.input_cctf_decoding = False
        p.io.output_cctf_encoding = False
        p = digest_params(p)
        self.positive = bool(p.film.is_positive)
        if self.positive:
            p.io.scan_film = True  # slides are viewed (scanned) directly, not printed
        if not self.positive and not paper:
            raise ValueError(f"{film} is a negative: name the paper it's printed on")
        self.film, self.paper = film, (None if self.positive else paper)
        self.pipe = SimulationPipeline(p)
        self.gain = self._match_mid_grey()
        self.black, self.white = self._run(ENDS * self.gain)
        grey = (self._run(np.full(3, logspace.MIDDLE_GREY) * self.gain) - self.black) / (self.white - self.black)
        if abs(grey @ LUMA - logspace.MIDDLE_GREY) > 0.002:
            raise ValueError(f"{film}: mid-grey can't be matched within ±6 stops of gain "
                             f"(luminance {grey @ LUMA:.4f}, gain {np.log2(self.gain):+.2f} stops)")

    def _run(self, linear):
        """spektrafilm's linear output (sRGB primaries) for linear input (…, 3), as given."""
        a = np.asarray(linear, dtype=np.float32)
        return np.asarray(self.pipe.process(a.reshape(1, -1, 3)), dtype=float).reshape(a.shape)

    def _match_mid_grey(self):
        """Input gain (bisection in stops) that puts linear mid-grey at mid-grey luminance after
        the scanner levels: one pipeline run per step (grey and the two ends together)."""
        grey = np.full((1, 3), logspace.MIDDLE_GREY)
        lo, hi = -6.0, 6.0
        for _ in range(24):  # 12 stops / 2^24: far below anything visible
            mid = (lo + hi) / 2
            y, black, white = self._run(np.concatenate([grey, ENDS]) * 2.0 ** mid)
            # Negatives print brighter with more exposure, slides scan brighter too.
            if ((y - black) / (white - black)) @ LUMA < logspace.MIDDLE_GREY:
                lo = mid
            else:
                hi = mid
        return 2.0 ** ((lo + hi) / 2)

    def render(self, linear):
        """Display sRGB (encoded, 0…1) for scene-linear input, clipped to the log range first
        exactly as the table's input is."""
        x = np.clip(np.asarray(linear, dtype=float), ENDS[0], ENDS[1])
        y = np.clip((self._run(x * self.gain) - self.black) / (self.white - self.black), 0.0, 1.0)
        return np.clip(encode_cctf(y, "sRGB"), 0.0, 1.0)

    def table(self, n):
        """The stock as an n³ table over log codes: [b][g][r] → display sRGB (encoded)."""
        g = np.linspace(0.0, 1.0, n)
        b, gg, r = np.meshgrid(g, g, g, indexing="ij")
        return self.render(logspace.to_linear(np.stack([r, gg, b], -1)))
