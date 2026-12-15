# Stock Refinery

A tool for making new stocks: a base stock refined with the colour editor's tools (ranges,
wheels, curves, warp, Density, Offset), saved as a stock of its own that shows in the stock
grid with its Intensity. The per-photo Color tool keeps the tools for correcting one photo.
Mac first. Grew out of the colour editor prototype of Dec 14, 2026 (below).

## Status

Prototype of the colour editor built on `claude/wizardly-rubin-9zc13t`, not committed. It
lives in the Color tool today; nothing of the Refinery itself is built. The plan's questions were
answered on Dec 14, 2026 (Decisions); two small ones remain under question 1.

## Decisions (owner, Dec 14, 2026)

- **The Refinery makes a new stock** from a base stock. It has ranges, wheels, curves and warp
  (with Density and the Offset wheel).
- **The per-photo Color tool keeps Basic, the editor's ranges and the wheels.** No curves or
  warp there.
- **Every colour wheel is laid out as the vectorscope**: red at about 11 o'clock, yellow 9,
  green lower left, cyan lower right, blue 3, magenta upper right. Drawing only; stored hues are
  unchanged.
- **Wheel drags move at half the pointer's speed**, from where the puck, handle or node is
  grabbed (a click doesn't jump it).
- **Sliders sit by every wheel** (Capture One's), for precision the mouse can't give: Hue,
  Saturation and Luminance under each balance wheel; a range's Centre, Width, Falloff and bands;
  a warp node's Hue, Saturation and Lightness.
- **Wheels scale with the panel's width; the curve box grows a little with it.**

### Stock versions (owner, Dec 14, 2026: questions 1 and 2)

- **A refined stock is its settings, not a bake**: a base stock's id and the editor's values
  (about 1–5 KB as JSON; a 33³ float table would be about 575 KB and clip headroom).
- **Every saved change makes a new version that never changes**, its id a hash of its
  settings. The stock's name points at its latest version.
- **An edit stores only the version it uses.** No copy of the settings in the edit: each
  version's settings exist in one place.
- **Updating photos is an explicit batch.** Saving a stock that photos use asks whether to
  update them; yes moves them all to the new version in one undo step, no leaves them where
  they are. A photo held on an old version is one that wasn't updated.
- **Old versions are kept** while anything might use them. Deleting a stock hides its name;
  its versions stay.
- **Versions live in the library and sync ahead of the edits that use them.** Versions never
  change, so devices can't conflict over one; only the name's pointer can, and photos don't move
  unless updated.

### Intensity (owner, Dec 14, 2026: question 3)

- **A refined stock's Intensity fades the whole look**: the base stock and its refinements
  together, toward Standard. One slider, as on any stock card.
- A photo's Intensity starts at 100 %; the base stock's own amount is part of the refined
  stock's settings.

### Stock and photo together (owner, Dec 14, 2026: question 4)

- **Stacked: the stock's settings first, the photo's on top.** The photo's ranges and dropper
  work on the picture as the stock leaves it; the wheels add.
- **One pass, not two** (the owner ruled out running the editor twice): the stock's and the
  photo's settings in one table, applied one after the other per pixel. One blur: the blurred
  copy is carried through the stock's half and read by the photo's. A test checks how close
  that is to blurring the stock's result.
- **The Color tool shows only the photo's own ranges and wheels**, with a line saying what the
  stock also adjusts (on the Mac, with Edit in Refinery). The stock's settings are never
  controls there.

### Where it runs (owner, Dec 14, 2026: questions 5 and 10)

- **After the stock, on the finished colours, as now.** The dropper picks what's on screen.
- **Colour-checker calibration is not part of the Refinery.** It comes later as a feature of
  its own.

### Scales (owner, Dec 14, 2026: question 6)

- **Locked:** Oklab as the working space; range Saturation (−1 grey, +1 twice the chroma); 8
  ranges in a stock and 8 in a photo; the six curve kinds, stored as points (the rendered
  samples aren't saved); the warp mesh, 12 spokes × 4 rings 0.08 chroma apart.
- **Tuned on X-T1 RAFs against Capture One in milestone 2**, then frozen: range Hue and Hue vs
  Hue (prototype ±60°), range Lightness (prototype ±1 stop), Density's strength, and what
  Uniformity pulls toward (the picked colour, or the range's own average).

### The old mixer and masks (owner, Dec 14, 2026: question 7)

- **The whole frame's old mixer is converted to the editor's ranges when an edit opens.** It
  works in another colour space (the hexcone of sRGB-encoded values), so the conversion is
  close, not exact: old edits can shift slightly. Auto doesn't read the mixer.
- **A converted edit is saved when it next changes**, as the film engine's migration does;
  until then its file stays as it was.
- **Masks keep their old Mixer and Wheels this pass.** They get the new tools later, after the
  Refinery, and their old ones are converted then.

### Presets (owner, Dec 14, 2026: question 8)

- **A preset holds the stock version it was made with**, like a photo.
- **The update prompt counts presets too** ("200 photos and 2 presets").
- **Save Colour as Stock** in Refinery v1: a photo's ranges and wheels made into a new refined
  stock.
- Nothing else about presets changes: they apply whole, with Off · Fixed · Auto per group; a
  refined stock is a value in the Look group.

### Previews (owner, Dec 14, 2026: question 9)

- **The Refinery shows the open photo only, for now.** A strip of reference photos that update
  together comes later.

### iPhone (owner, Dec 14, 2026: question 11)

- **Refined stocks on the iPhone in this pass**: cards in the stock grid with Intensity,
  their versions synced with the library. The Refinery itself is Mac-only.
- **The photo's ranges and wheels on the iPhone in this pass.** Wheels: the existing ones,
  plus the Offset wheel and Hue, Saturation and Luminance sliders. Ranges made by tapping a
  colour in the photo and adjusted by dragging on it (Lightroom mobile's targeted adjustment),
  with sliders for the rest; the wheel's drag handles stay Mac-only.

## What the prototype is

### Engine (`LightsmithKit/Editor/ColorStudio.swift`)

- One Core Image kernel in Oklab, on linear sRGB, after the stock, the old mixer and the wheels
  (`EditRenderer.colourAndEffects`). Extended values carry through: headroom over white, and
  colours outside sRGB are only pulled in as far as they came in, at the same luminance.
- **Ranges** (Capture One's Color Editor): a hue slice (core and falloff), a chroma band and a
  lightness band; Hue (±60°), Saturation, Lightness (±1 stop); Uniformity of hue, saturation
  and lightness, pulling the range toward its picked colour. Up to 8. Presets: the mixer's eight
  colours and Skin.
- **Curves** (Resolve's): Hue vs Hue, Hue vs Sat, Hue vs Lum, Lum vs Sat, Sat vs Sat, Sat vs
  Lum. Monotone cubic, hue curves wrapping; 65 samples each.
- **Warp** (Resolve's Color Warper): 12 spokes × 4 rings over the a–b plane; each node moves
  in a and b and has a lightness in stops.
- **Density** (Resolve's Color Density) and an **Offset** wheel (one tint over every tone).
- The kernel reads its parameters from a small table image; it's a sampling kernel, so
  `tools/build-kernels.sh` now links every kernel with `-framework CoreImage`.
- Which pixels a range, curve or node affects is read from a lightly blurred copy of the
  picture (σ = 0.15 % of the long edge); the change is applied to the sharp pixel.
- Saved in the edit as `studio`, version 30 (`EditSettings.studioVersion`), only when used.
  Show Range (`ColorStudio.showing`) isn't saved.

### Mac UI (`Apps/LightsmithMac/Editor/ColorStudioPanel.swift`, `EditorPanel.swift`)

- Color tool pages: Basic (adds Density), Editor, Warp, Curves, Balance (Offset, Shadows,
  Midtones, Highlights, two by two).
- The wheels show the photo's colours as they reach the editor (`StudioProbe`, a render with
  the editor cleared) and the colour under the pointer.
- A dropper adds a range, or a point on the curve shown, at a clicked colour.
- An older edit's mixer still shows under the Editor page; masks keep the old Mixer and Wheels.
- The iPhone renders these edits; it has no controls for them.

### Measured

- Kernel against the Swift reference, on flat colours (9 colours, ranges, curves, warp,
  Density, Offset, Show Range): within 0.006 (`ColorStudioTests`).
- Banding: on the 768 px test JPEG (`Fixtures/scene-landscape.jpg`) a Blue range at
  Saturation +50, Lightness −50 bands the pale sky. Sampled down one column, the sky's Oklab
  hue holds for 20–25 rows, then steps 4–8°; the range's weight there steps between 0.03 and
  0.55. The blurred read softened the bands but didn't remove them. Not yet tried on a RAF.
- Wheel layout (`WheelLayout`): the balance wheels' six primaries land within 1° of where the
  vectorscope shows them. On the editor's wheels, mapped from Oklab hue through a colour of
  L 0.7, C 0.08: eight muted test colours land within 4°; the skin swatch (0.86, 0.64, 0.52)
  at 126.5°, where the scope shows it at 126.4° (its skin line is drawn at 123°); pure sRGB
  blue 22° off and pure red 8° off.
- Three Lens Blur tests fail; they fail the same way on HEAD without these changes.

## How stocks work today

- Built-in stocks come from `StockLibrary`; an edit naming one the app doesn't have is treated
  as coming from a newer app and opens view-only (`EditSettings.isFromNewerApp`).
- Imported `.cube` looks (`CustomLooks`) are copied into the device's Application Support
  (`Looks/`, named by content hash). An edit stores only the look's id and name
  (`CustomLookRef`); on a device without the table, it isn't found.
- Intensity (`stockAmount`) mixes the stock with Standard.
- The colour editor runs after the stock, on finished (display-referred) values.

## Open questions

1. ~~Linked or copied~~ and 2. ~~where a refined stock lives~~: decided (Stock versions, above).
   Still open within them: a copy inside an edit file moved to another library on its own
   (not needed so far), and the built-in base stocks changing in an app update, which moves
   every refined stock on them.
3. ~~Intensity~~: decided (above).
4. ~~Ranges and wheels in both places~~: decided (above).
5. ~~Where the editor runs~~: decided (above).
6. ~~The prototype's scales~~: decided (above); the tuned ones settle in milestone 2.
7. ~~The old mixer and masks~~: decided (above).
8. ~~Stocks and presets~~: decided (above).
9. ~~The Refinery's previews~~: decided (above).
10. ~~Colour-checker calibration~~: not in the Refinery; a separate feature later.
11. ~~The iPhone~~: decided (above).

## Milestones (proposed order)

1. **Format.** Stock versions, Intensity, stacking and the locked scales (decided); make
   loading safe (a range or field the app can't read mustn't stop the edit opening); fix the
   version.
2. **Engine on real photos.** The editor on X-T1 RAFs against Capture One, tuning the scales
   left open; banding, gamut, headroom; render times against the Mac targets (slider 200 ms,
   100 % sharp area) and the iPhone; the relinked kernels' output against their old builds.
3. **Color tool.** Curves and Warp out; Basic, Editor and Balance stay; the old mixer converted
   to ranges (measure how far converted edits move).
4. **Refinery v1 (Mac).** Its own tool; a base stock and every page; saved as a stock in the
   stock grid with Intensity; Save Colour as Stock.
5. **iPhone.** Refined stocks in the stock grid; the Color tool's wheels (Offset, sliders)
   and ranges (tap and drag on the photo); render times on the phone.
6. **Later:** the Refinery's reference strip; the new colour tools in masks.

## Known gaps in the prototype

- Ranges are read with every field required: a range missing one fails the whole edit.
- No range rename or reorder; slices are symmetric; a hue curve's point can't be dragged across
  0°; no pinned warp nodes.
- Not checked on screen by its author; no VoiceOver or keyboard control; undo steps per drag
  not checked.
- No tests that version-29 edits open unchanged, no real-photo probes, no performance tests, no
  check of the kernel on an iPhone.
