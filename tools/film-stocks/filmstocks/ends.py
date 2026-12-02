"""A stock's toe and shoulder, moved toward Neutral's (`docs/AUTO-PLAN.md`, A7) by changing where
the light lands on the film's curve: a tone curve on the scene light, before the film, as
pre-flashing film lifts its shadows.

Auto solves on Neutral, so a film shouldn't make you want Highlights or Shadows of its own; the
films' toes crushed shadows hard. Per stock (`stocks.json` → `ends`): `toe` and `shoulder`, 0…1,
the share of the move that puts the stock's grey on Neutral's output, blended in from `TOE[0]`
to `TOE[1]` stops of scene light (below mid-grey) and `SHOULDER[0]` to `SHOULDER[1]` (above).
Mid-tones (±1 stop) are untouched, so each stock keeps its punch.

A pixel's light is scaled (its scene colour kept) by its luminance's move; the film then
renders it as it renders anything at that brightness. Multiplying the film's output instead carried the bottom of its curve, where the
channels part (Kodachrome's red falls off slowest), up into view.
"""
import numpy as np

from . import logspace

LUMA = np.array([0.2126, 0.7152, 0.0722])
TOE = (-1.0, -3.0)
SHOULDER = (1.0, 2.25)
KEYS = {"toe", "shoulder"}
# Neutral's grey (display luminance) between which the move is measured.
FLOOR, CEILING = 0.005, 0.95


def check(ends):
    if set(ends) - KEYS or not all(0 <= v <= 1 for v in ends.values()):
        raise ValueError("ends: toe and shoulder, 0…1")


def _ramp(t, edge):
    """0 at `edge[0]`, 1 at `edge[1]` (either way round), smoothstep between."""
    x = np.clip((t - edge[0]) / (edge[1] - edge[0]), 0, 1)
    return x * x * (3 - 2 * x)


class Ends:
    """`stock` and `neutral`: grey's display luminance (linear, 0…1) for scene light `t` stops
    from mid-grey (both at the same light: the stock's exposure offset in).

    For each light level, the stops that put the stock's grey on Neutral's output (`match`),
    only where Neutral has some light and isn't white (`FLOOR`, `CEILING`): beyond those its
    black offset and clip would ask for jumps of several stops the table can't follow, so the
    move is held at its last value there (the curve shifts on into black or white). The
    setting scales the move, blended in by `TOE` and `SHOULDER`."""

    def __init__(self, stock, neutral, toe=0.0, shoulder=0.0):
        t = np.linspace(logspace.MIN_STOPS, logspace.MAX_STOPS, 1121)
        # Strictly increasing for the inverse: flat stretches (the film's black and white) get a
        # negligible rise.
        s = np.maximum.accumulate(np.clip(stock(t), 0, 1)) + np.arange(t.size) * 1e-9
        n = np.clip(neutral(t), 0, 1)
        match = np.interp(n, s, t) - t
        lit = (n > FLOOR) & (n < CEILING)
        first, last = np.argmax(lit), t.size - 1 - np.argmax(lit[::-1])
        match[:first], match[last + 1:] = match[first], match[last]
        w = toe * _ramp(t, TOE) + shoulder * _ramp(t, SHOULDER)
        self.t = t
        self.moved = np.maximum.accumulate(t + w * match)

    def stops(self, t):
        """Where light at `t` stops is moved to (stops)."""
        return np.interp(t, self.t, self.moved)

    def apply(self, linear):
        """Scene-linear light (…, 3) moved along the film's curve, its colour kept."""
        x = np.asarray(linear, dtype=float)
        t = np.log2(np.maximum(x @ LUMA, 1e-12) / logspace.MIDDLE_GREY)
        return x * (2.0 ** (self.stops(t) - t))[..., None]
