"""Draws the app icon (three ridges, blue, green and red, each outlined like a histogram channel, seen
through a hexagon like an aperture) as SVG: the day artwork for iOS in light mode, the night artwork for iOS in dark mode
and for the Mac, the tinted appearance, and the artwork in a rounded tile ("mark") the connect screen shows. Render with render.sh.

The ridges are smooth curves through a handful of points (Catmull-Rom, written out as cubic Beziers),
so the SVG stays small and opens cleanly in a vector editor."""
import math
import sys

# Geometry, shared by every appearance. Ridges run past both edges; points are (x, y) in a 1024 square.
BLUE = [(-20, 618), (110, 572), (230, 548), (320, 510), (405, 478), (470, 458), (545, 466), (640, 498),
        (700, 520), (830, 532), (950, 566), (1044, 590)]
GREEN = [(-20, 676), (90, 662), (200, 610), (300, 640), (420, 700), (520, 742), (620, 712), (720, 700),
         (820, 728), (920, 698), (1044, 676)]
RED = [(-20, 952), (100, 918), (200, 898), (300, 920), (420, 916), (540, 890), (640, 836), (740, 786),
       (850, 826), (950, 868), (1044, 872)]
STROKE = 14
# The frame: a hexagon, point up, centred. The ridges are scaled into it (taller than wide, so they read
# at small sizes) with the blue summit a quarter of the way down; they and their bands are clipped to it.
FRAME_R = 430
FRAME = [(512 + FRAME_R * math.cos(math.radians(-90 + 60 * i)), 512 + FRAME_R * math.sin(math.radians(-90 + 60 * i)))
         for i in range(6)]
FRAME_STROKE = 30
# Each corner is rounded off along a fifth of each side it joins.
FRAME_ROUND = 0.2

# Colours: day for iOS light mode, night for dark mode and the Mac, greys on black for tinted (iOS tints by luminance).
PALETTES = {
    "night": dict(
        sky='<radialGradient id="sky" cx=".48" cy=".28" r=".75"><stop offset="0" stop-color="#2E2F47"/>'
            '<stop offset=".6" stop-color="#1B2040"/><stop offset="1" stop-color="#11142A"/></radialGradient>',
        inside=("#34365A", "#1E2244"), frame="#FFA500",
        blue=("#3236A6", "#4F86FF"), green=("#178890", "#5BEB9A"), red=("#B0607F", "#653652", "#FF6680")),
    "day": dict(
        sky='<radialGradient id="sky" cx=".48" cy=".28" r=".75"><stop offset="0" stop-color="#FFFFFF"/>'
            '<stop offset=".6" stop-color="#F3F1EC"/><stop offset="1" stop-color="#E6E3DC"/></radialGradient>',
        inside=("#FFF6E3", "#FBE9C8"), frame="#F29500",
        blue=("#8FA8FF", "#2E6BFF"), green=("#7FDDB8", "#17B565"), red=("#F5A3B5", "#E07A93", "#F0365A")),
    "tinted": dict(
        sky='<linearGradient id="sky" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#000"/>'
            '<stop offset="1" stop-color="#000"/></linearGradient>',
        inside=("#1A1A1A", "#0C0C0C"), frame="#FFFFFF",
        blue=("#3C3C3C", "#A8A8A8"), green=("#2C2C2C", "#949494"), red=("#222222", "#141414", "#808080")),
}


def smooth(pts):
    """A Catmull-Rom curve through pts, as cubic Beziers."""
    p = [pts[0]] + pts + [pts[-1]]
    d = f"M{p[1][0]:.1f} {p[1][1]:.1f}"
    for i in range(1, len(p) - 2):
        p0, p1, p2, p3 = p[i - 1], p[i], p[i + 1], p[i + 2]
        c1 = (p1[0] + (p2[0] - p0[0]) / 6, p1[1] + (p2[1] - p0[1]) / 6)
        c2 = (p2[0] - (p3[0] - p1[0]) / 6, p2[1] - (p3[1] - p1[1]) / 6)
        d += f" C{c1[0]:.1f} {c1[1]:.1f} {c2[0]:.1f} {c2[1]:.1f} {p2[0]:.1f} {p2[1]:.1f}"
    return d


def rounded(pts, share):
    """A closed polygon (clockwise on screen) with each corner replaced by an arc that meets the sides a
    share of their length from the corner."""
    n, d = len(pts), ""
    for i, (x, y) in enumerate(pts):
        (px, py), (nx, ny) = pts[i - 1], pts[(i + 1) % n]
        side = math.hypot(nx - x, ny - y)
        t = share * side
        a = (x + (px - x) / math.hypot(px - x, py - y) * t, y + (py - y) / math.hypot(px - x, py - y) * t)
        b = (x + (nx - x) / side * t, y + (ny - y) / side * t)
        turn = math.pi - math.acos(((px - x) * (nx - x) + (py - y) * (ny - y)) / (math.hypot(px - x, py - y) * side))
        r = t / math.tan(turn / 2)
        d += f"{'M' if i == 0 else 'L'}{a[0]:.1f} {a[1]:.1f} A{r:.1f} {r:.1f} 0 0 1 {b[0]:.1f} {b[1]:.1f} "
    return d + "Z"


def artwork(mode):
    c = PALETTES[mode]
    xs, ys = [p[0] for p in FRAME], [p[1] for p in FRAME]
    x0, y0, w, h = min(xs), min(ys), max(xs) - min(xs), max(ys) - min(ys)
    sx = w / 1000
    sy = sx * 1.2
    tx, ty = x0 - 10 * sx, y0 + 0.25 * h - 458 * sy  # 458: the blue summit
    stroke = STROKE * 1.5 / sx  # in the ridges' own units, so it stays a line at icon scale
    frame = rounded(FRAME, FRAME_ROUND)

    def band(pts, fill):  # closed far below the frame, which clips it
        return f'<path d="{smooth(pts)} L1044 2400 L-20 2400 Z" fill="{fill}"/>'

    def line(pts, colour):
        return (f'<path d="{smooth(pts)}" fill="none" stroke="{colour}" stroke-width="{stroke:.1f}" '
                f'stroke-linecap="round" stroke-linejoin="round"/>')

    defs = (c["sky"] +
            f'<radialGradient id="inside" cx=".5" cy=".3" r=".8"><stop offset="0" stop-color="{c["inside"][0]}"/>'
            f'<stop offset="1" stop-color="{c["inside"][1]}"/></radialGradient>'
            # The nearest ridge darkens toward the bottom, so the eye goes up.
            f'<linearGradient id="near" x1="0" y1="780" x2="0" y2="1044" gradientUnits="userSpaceOnUse">'
            f'<stop offset="0" stop-color="{c["red"][0]}"/><stop offset="1" stop-color="{c["red"][1]}"/></linearGradient>'
            f'<clipPath id="frame"><path d="{frame}"/></clipPath>')
    ridges = (band(BLUE, c["blue"][0]) + line(BLUE, c["blue"][1])
              + band(GREEN, c["green"][0]) + line(GREEN, c["green"][1])
              + band(RED, "url(#near)") + line(RED, c["red"][2]))
    body = (f'<rect width="1024" height="1024" fill="url(#sky)"/>'
            f'<g clip-path="url(#frame)"><rect width="1024" height="1024" fill="url(#inside)"/>'
            f'<g transform="translate({tx:.1f} {ty:.1f}) scale({sx:.4f} {sy:.4f})">{ridges}</g></g>'
            f'<path d="{frame}" fill="none" stroke="{c["frame"]}" stroke-width="{FRAME_STROKE}" stroke-linejoin="round"/>')
    return defs, body


def icon(mode):
    # Square and full-bleed: iOS and macOS round the corners themselves.
    if mode == "mark":  # the night artwork in a rounded square on a clear background, for the connect screen
        defs, body = artwork("night")
        defs += '<clipPath id="tile"><rect width="1024" height="1024" rx="229"/></clipPath>'
        body = f'<g clip-path="url(#tile)">{body}</g>'
    else:
        defs, body = artwork(mode)
    return (f'<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">\n'
            f'  <defs>{defs}</defs>\n  {body}\n</svg>\n')


if __name__ == "__main__":
    for mode in ("day", "night", "tinted", "mark"):
        open(f"{sys.argv[1]}/icon-{mode}.svg", "w").write(icon(mode))
