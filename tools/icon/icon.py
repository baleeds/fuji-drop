"""Draws the app icon (a sun rising behind three ridges, blue, green and red, each outlined like a
histogram channel) as SVG for the light, dark and tinted appearances, plus the bare artwork ("mark")
the connect screen shows. Render with render.sh.

The ridges are smooth curves through a handful of points (Catmull-Rom, written out as cubic Beziers),
so the SVG stays small and opens cleanly in a vector editor."""
import sys

# Geometry, shared by every appearance. Ridges run past both edges; points are (x, y) in a 1024 square.
BLUE = [(-20, 618), (110, 572), (230, 548), (320, 510), (405, 478), (470, 458), (545, 466), (640, 498),
        (700, 520), (830, 532), (950, 566), (1044, 590)]
GREEN = [(-20, 676), (90, 662), (200, 610), (300, 640), (420, 700), (520, 742), (620, 712), (720, 700),
         (820, 728), (920, 698), (1044, 676)]
RED = [(-20, 952), (100, 918), (200, 898), (300, 920), (420, 916), (540, 890), (640, 836), (740, 786),
       (850, 826), (950, 868), (1044, 872)]
SUN = (477, 470, 240)  # centre x, centre y, radius: left of centre, behind the blue summit
STROKE = 14

# Colours per appearance: dawn for light, night for dark, greys on black for tinted (iOS tints by luminance).
PALETTES = {
    "light": dict(
        sky='<linearGradient id="sky" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#FFF6EA"/>'
            '<stop offset=".5" stop-color="#F7E6DA"/><stop offset="1" stop-color="#EEDCE0"/></linearGradient>',
        sun=("#FFE6A8", "#FFB95C", "#FF9F0A"),
        blue=("#C7D2F7", "#3D6FF0"), green=("#A9DEC6", "#1FAF6E"), red=("#EDB3C4", "#C98399", "#EF4A72")),
    "dark": dict(
        sky='<radialGradient id="sky" cx=".48" cy=".28" r=".75"><stop offset="0" stop-color="#2E2F47"/>'
            '<stop offset=".6" stop-color="#1B2040"/><stop offset="1" stop-color="#11142A"/></radialGradient>',
        sun=("#FFE3A1", "#F0A043", "#FFA500"),
        blue=("#24267F", "#2E6BFF"), green=("#10666D", "#3ED682"), red=("#8F4D69", "#4A2840", "#FF4A6A")),
    "tinted": dict(
        sky='<linearGradient id="sky" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#000"/>'
            '<stop offset="1" stop-color="#000"/></linearGradient>',
        sun=("#E6E6E6", "#B4B4B4", "#FFFFFF"),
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


def artwork(mode):
    c = PALETTES[mode]
    x, y, r = SUN

    def band(pts, fill):
        return f'<path d="{smooth(pts)} L1044 1044 L-20 1044 Z" fill="{fill}"/>'

    def line(pts, colour):
        return (f'<path d="{smooth(pts)}" fill="none" stroke="{colour}" stroke-width="{STROKE}" '
                f'stroke-linecap="round" stroke-linejoin="round"/>')

    defs = (c["sky"] +
            f'<radialGradient id="sun" cx=".42" cy=".35" r=".75"><stop offset="0" stop-color="{c["sun"][0]}"/>'
            f'<stop offset="1" stop-color="{c["sun"][1]}"/></radialGradient>'
            # The nearest ridge darkens toward the bottom edge, so the eye goes up to the sun.
            f'<linearGradient id="near" x1="0" y1="780" x2="0" y2="1024" gradientUnits="userSpaceOnUse">'
            f'<stop offset="0" stop-color="{c["red"][0]}"/><stop offset="1" stop-color="{c["red"][1]}"/></linearGradient>')
    body = (f'<rect width="1024" height="1024" fill="url(#sky)"/>'
            f'<circle cx="{x}" cy="{y}" r="{r}" fill="url(#sun)"/>'
            f'<circle cx="{x}" cy="{y}" r="{r}" fill="none" stroke="{c["sun"][2]}" stroke-width="{STROKE}"/>'
            + band(BLUE, c["blue"][0]) + line(BLUE, c["blue"][1])
            + band(GREEN, c["green"][0]) + line(GREEN, c["green"][1])
            + band(RED, "url(#near)") + line(RED, c["red"][2]))
    return defs, body


def icon(mode):
    # Square and full-bleed: iOS and macOS round the corners themselves.
    if mode == "mark":  # the light artwork in a rounded square on a clear background, for the connect screen
        defs, body = artwork("light")
        defs += '<clipPath id="tile"><rect width="1024" height="1024" rx="229"/></clipPath>'
        body = f'<g clip-path="url(#tile)">{body}</g>'
    else:
        defs, body = artwork(mode)
    return (f'<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">\n'
            f'  <defs>{defs}</defs>\n  {body}\n</svg>\n')


if __name__ == "__main__":
    for mode in ("light", "dark", "tinted", "mark"):
        open(f"{sys.argv[1]}/icon-{mode}.svg", "w").write(icon(mode))
