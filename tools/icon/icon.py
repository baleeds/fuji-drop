"""Draws the Keepers app icon (a stack of prints, the top one lifted out and kept) as SVG
for the light, dark and tinted appearances, plus the bare artwork ("mark") the connect screen shows. Render with render.sh."""
import sys

def photo(pid, sky, sun, hills, sat=1.0):
    return f'''
  <linearGradient id="sky{pid}" x1="0" y1="0" x2="0" y2="1">
    <stop offset="0" stop-color="{sky[0]}"/><stop offset="1" stop-color="{sky[1]}"/>
  </linearGradient>'''

def print_card(pid, cx, cy, angle, w, h, sky, sun, hills, shadow):
    b = 24  # white border
    x, y = -w / 2, -h / 2
    iw, ih = w - 2 * b, h - 2 * b
    ix, iy = x + b, y + b
    return f'''
  <g transform="translate({cx} {cy}) rotate({angle})">
    <rect x="{x}" y="{y}" width="{w}" height="{h}" rx="16" fill="#000" opacity="{shadow}" filter="url(#blur)" transform="translate(0 {18 if shadow > .3 else 10})"/>
    <rect x="{x}" y="{y}" width="{w}" height="{h}" rx="16" fill="#FBF8F1"/>
    <clipPath id="clip{pid}"><rect x="{ix}" y="{iy}" width="{iw}" height="{ih}" rx="6"/></clipPath>
    <g clip-path="url(#clip{pid})">
      <rect x="{ix}" y="{iy}" width="{iw}" height="{ih}" fill="url(#sky{pid})"/>
      <circle cx="{ix + iw * 0.66}" cy="{iy + ih * 0.50}" r="{ih * 0.15}" fill="{sun}"/>
      <path d="M{ix} {iy + ih * 0.72} Q{ix + iw * 0.28} {iy + ih * 0.46} {ix + iw * 0.55} {iy + ih * 0.70} T{ix + iw} {iy + ih * 0.62} V{iy + ih} H{ix} Z" fill="{hills[0]}"/>
      <path d="M{ix} {iy + ih * 0.86} Q{ix + iw * 0.42} {iy + ih * 0.70} {ix + iw} {iy + ih * 0.84} V{iy + ih} H{ix} Z" fill="{hills[1]}"/>
    </g>
  </g>'''

def icon(mode):
    if mode == "light":
        bg = '<rect width="1024" height="1024" fill="url(#bg)"/>'
        bgdef = '<linearGradient id="bg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#2C5A4F"/><stop offset="1" stop-color="#15322C"/></linearGradient>'
    elif mode == "dark":
        bg = '<rect width="1024" height="1024" fill="url(#bg)"/>'
        bgdef = '<linearGradient id="bg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#1A2422"/><stop offset="1" stop-color="#0B100F"/></linearGradient>'
    elif mode == "mark":  # the icon's artwork without a background, for the connect screen
        bg = bgdef = ''
    else:  # tinted: iOS recolours a greyscale image, so black background, luminance only
        bg = '<rect width="1024" height="1024" fill="#000"/>'
        bgdef = ''

    grey = mode == "tinted"
    def c(colour, g):
        return g if grey else colour

    back_sky = (c("#B9C7C9", "#8A8A8A"), c("#DCD7CC", "#A8A8A8"))
    mid_sky = (c("#9FC2D6", "#909090"), c("#E8D6B8", "#B4B4B4"))
    top_sky = (c("#FFC77A", "#E6E6E6"), c("#FF8A5B", "#BDBDBD"))
    defs = bgdef + photo(1, back_sky, 0, 0) + photo(2, mid_sky, 0, 0) + photo(3, top_sky, 0, 0)

    cards = (
        print_card(1, 540, 610, 11, 560, 420, back_sky, c("#EFEDE6", "#C8C8C8"), (c("#8EA39B", "#6A6A6A"), c("#6F857D", "#555")), 0.25) +
        print_card(2, 480, 590, -9, 560, 420, mid_sky, c("#FFF4DE", "#D8D8D8"), (c("#6E9A86", "#707070"), c("#4C7564", "#585858")), 0.25) +
        print_card(3, 520, 430, -3, 600, 450, top_sky, c("#FFF1C9", "#FFFFFF"), (c("#3F7A63", "#7A7A7A"), c("#245446", "#5C5C5C")), 0.45)
    )
    # The "kept" check, echoing the app's green saved circle.
    check = f'''
  <g transform="translate(768 252)">
    <circle r="92" fill="#000" opacity=".3" filter="url(#blur)" transform="translate(0 10)"/>
    <circle r="92" fill="{c('#34C759', '#FFFFFF')}"/>
    <circle r="92" fill="none" stroke="{c('#FFFFFF', '#000000')}" stroke-width="{14 if not grey else 0}"/>
    <path d="M-40 2 L-12 32 L44 -32" fill="none" stroke="{c('#FFFFFF', '#000000')}" stroke-width="22" stroke-linecap="round" stroke-linejoin="round"/>
  </g>'''
    return f'''<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">
  <defs>
    <filter id="blur" x="-20%" y="-20%" width="140%" height="140%"><feGaussianBlur stdDeviation="18"/></filter>
    {defs}
  </defs>
  {bg}{cards}{check}
</svg>'''

for mode in ("light", "dark", "tinted", "mark"):
    open(f"{sys.argv[1]}/icon-{mode}.svg", "w").write(icon(mode))
