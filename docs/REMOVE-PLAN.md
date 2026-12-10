# Remove: taking things out of a photo

Dec 9, 2026. Follows the fill spike (`docs/remove-spike.md`, brought over from the `remove-spike`
branch with `tools/lama` and `tools/migan`) and uses the object selecting built for masks
(`docs/MASKS-PLAN.md`, M5 step 4).

## Decided (owner, Dec 9)

- **Remove is a tool, not a kind of mask.** A mask says where sliders apply; a removal changes
  the picture itself, once, and everything after it (masks too) sees the cleaned picture. A photo
  has a list of removals, each shown, hidden, deleted or filled again.
- **The tool row:** Stock · Light · Color · Detail · Masks, a divider, then Crop · Remove. Left of
  the divider, panels of sliders; right of it, tools that change what's in the frame. One row on
  the phone (icons only, about 54 pt each with seven), no scrolling. Crop before Remove, the order
  people work in. On the Mac, ⌘1–⌘5 stay the panels, Crop ⌘6, Remove ⌘7.
- **Crop stays as it is for now.** Whether it becomes a full-screen tool on the phone like Remove is
  decided after Remove has been used on the phone.
- **The draw bar's Add / Remove becomes Add / Subtract**, as the Selection strip already says, so
  "Remove" means only the tool.
- **Model: LaMa 512** (Big-LaMa, `tools/lama`), on the GPU. Its Places2 training data is
  non-commercial only; there are no plans to sell the app.
- **As early as possible in the render:** the fill is applied to the decoded light, before Light,
  Color, Stock, Detail and the masks, so later edits apply over the patch as over the rest.
- **Masks found in the photo are left as they are** after a removal (a removed person stays in
  People). Ideally finding masks again would leave a removed person out; not in this plan.

## How it works for the person editing

Proposed by Claude, the owner said yes to it as a whole (Dec 9):

1. **Remove** in the tool row goes straight into draw mode (the phone: the picture fills the
   screen, the bar at the bottom; the Mac: the bar at the bottom of the picture, as for Select
   Object).
2. **Object / Brush** in the bar. Object (first): tap, paint over or circle a thing and Vision
   selects it, as Select Object; Add / Subtract to change it (e.g. add its shadow, which Vision
   doesn't take). Brush: exactly what's painted, for wires, dust and spots.
3. The area shows tinted red, not in the mask colour.
4. **Remove** in the bar fills it, and the result shows; the bar stays for the next one. **Undo
   Removal** takes the last back. **Done** leaves draw mode; **Cancel** puts back what was there
   when drawing began.
5. Outside draw mode the panel lists the removals ("Object", "Brushed"), each with an eye (shown
   or not, to compare), ✕, and **Fill Again**.

## How it works underneath

- **The area** is kept in the decoded picture's coordinates (before crop, straighten and quarter
  turns), as brushes and selections are. An object's area is Vision's selection, **not matted**:
  removal wants the area a little wider than the thing, not its exact edge. It is widened (the
  spike: 6 px at 512) before filling.
- **The fill** (the spike's `remove.py`): a square crop round the area, its longer side × 1.8, at
  least 512 px; scaled to 512, filled, scaled back, composited with a 2 px (at 512) feather; pixels
  outside the area unchanged.
- **The patch is light** (owner, Dec 9, from step 1's tests), kept with the decode round it as it was when filled (at least a ring
  round the hole) and the noise reduction it was filled at. When exposure or white balance change,
  each of its channels is scaled by the current decode over the kept one in that ring (step 1, more
  tests). When noise reduction changes, it is filled again (same).
- **Saved as files of the keeper**, as a brush's pixels are (`saveDrawn`, content-addressed): the
  filled patch at full resolution and its area. The edit refers to them; nothing is filled again
  when the photo opens, and the phone and the Mac render the same patch.

## Measured (from the spike, iPhone 16 unless said)

- LaMa 512: 426 ms a fill (GPU), the first 1.9 s; 134 ms on the M2 Max. 99 MB (fp16).
- Memory: 66 MB loaded, peak 415 MB after 11 fills, 83 MB after release. The app's limit is about
  3,376 MB; with a photo open and edited, about 2.2–2.5 GB free. Never alongside the Subject matte
  or while masks are being made or baked.
- Larger holes come out soft (the stump, ~11 % of the frame, crop 5.7× the model's size). LaMa at
  768 and 1024 is worse, not sharper.

## Step 1: the fill on the decoded light (Dec 9)

`tools/lama/early.py` with `tools/lama/earlyprobe` (Swift, FujiDropKit), on the spike's three photos
and masks; LaMa 512 converted again (M2 Max, CPU + GPU: 95 ms a fill). Sheets:
`build/remove-early/DSCF*/sheet.jpg` (local only).

- **Encoding for the model:** the crop of the decode (scene-linear, extended linear sRGB) scaled so
  its 99.5th percentile outside the hole is 1, clipped to 0…1, the sRGB curve; the fill decoded back
  the same way and composited into the decode, then rendered the rest of the way.
- **Early against late** (filled on the finished picture, as the spike did), at the edit the app
  opens with: mean difference in the hole 3.4–3.7 (fence), 5.8–6.6 (sunglasses), 6.8–7.7 (stump) of
  255 per channel. They look alike: the same boards, hair and soft stump background.
- **Exposure changed afterwards** (+1 stop): the patch moved by the editor's approximation (a gain)
  matches the patch filled again at +1 exactly (0.0 of 255). Exposure is a gain on the decode
  (`maxDecoderExposure` 0).
- **White balance changed afterwards** (+40 mired and +20 tint; −50 and −15; −0.7 stop and +30): the
  editor's approximation (`approximate`, Core Image's temperature and tint) differs from the real
  decode at the new settings by 0.05–0.21 stop per channel, measured in a ring of real picture round
  the hole: a visible seam (e.g. the sky where the sunglasses were turns bluer than round it).
- **A 3×3 fitted from the decode at the patch's settings to the decode at the new ones** (least
  squares on both at 1/8 size, clipped and very dark pixels left out), applied to the patch: 0.000–
  0.004 stop from the real decode in the ring, on all three photos and all settings (but see the
  ISO 2500 photo below). Each channel's
  gain fitted in the ring did nearly as well. The hole's mean then differs from a patch filled
  again at the new settings by under 7 of 255, which is LaMa filling a little differently, not a
  seam.
- Pasting the patch's pixels as they are, without moving it: 13–46 of 255 off, plainly wrong.

### More tests: high ISO, noise reduction (Dec 9)

Added DSCF2440 (ISO 2500, indoors under tungsten lights, opened with noise reduction 0.40
luminance, 0.76 colour, sharpening 0.69) with two hand-drawn masks: the "DO NOT TOUCH" sign on the
fountain's tiled floor and the fire alarm on a plain wall. Texture is measured as fine detail
(luminance less a 1.5 px blur) in the hole over that in the ring: 1 as grainy as round it.

- **The 3×3 over the whole picture fails here:** 0.007–0.059 stop from the real decode in the ring
  after a white-balance change (0.000–0.004 on the other three photos); fitted on single pixels
  1/8 apart, before 8×8 block means, up to 0.101. It isn't the identity when only noise
  reduction changes (up to 0.04 stop), so the decode at this ISO isn't one colour transform.
- **The ring gain** (each channel scaled by the decode at the new settings over the decode at the
  patch's, median in the ring; no other decode): the hole's mean within 0.1–1.5 of 255 of a patch
  filled again on DSCF2440, and as good as the 3×3 on the other three photos. A 3×3 fitted in the
  crop only (outside the hole) did the same as the ring gain.
- **Noise reduction changed afterwards, ISO 2500:** the kept patch keeps the noise it was filled
  with. Noise reduction off: the patch's texture 0.40 (sign) and 0.34 (wall) of the ring's, against
  0.81 and 0.95 filled again: a smooth rectangle on the grainy wall, plain to see. Stronger (0.9
  luminance): 1.75 on the wall against 1.33 filled again, hardly seen. Colour: within 4 of 255.
- **Noise reduction changed afterwards, ISO 200–400** (fence, stump): off makes no difference (the
  file's own is Apple's, luminance 0); stronger leaves the patch a little grainier (0.85 against
  0.65; 0.24 against 0.20), not seen.
- **Fills are smoother than round them anyway**, at the settings they were filled at: texture 0.64
  (fence, crop 1.5× the model's size), 0.14 (stump, 5.7×), 0.81 and 1.18 (ISO 2500, 1.0×). The
  spike's "soft" large fills, measured.
- A full-resolution decode written to half floats and read back renders within 2 of 255 of a direct
  render.

## Not known yet

- How the ring gain does at the preview's size (the editor's 1500 px decode) against full size.
- That the analysis maps (dehaze, local Highlights and Shadows) are measured from the picture
  without the patch: whether it shows.
- Memory for the full-resolution crop and composite.
- Where the 99 MB model lives (in the app, or fetched when Remove is first used).

## Steps

Mac first, then the phone; each tried by the owner before the next.

1. **Spike: the fill on the decoded light.** Done (Dec 9, above).
2. **Add / Subtract** in both draw bars (the rename), and the tool row's divider and order, Remove
   not yet in it.
   Built (Dec 9, not yet tried): the draw bars' picker reads Add / Subtract on both, the mask strip's
   titles (`MaskSelection.Mode`) (the hints and help with it; the model's `selectRemoves` is `selectSubtracts`). The tools in the order Stock,
   Light, Color, Detail, Masks, Crop (Detail and Masks swapped, so on the Mac Detail is ⌘4 and Masks
   ⌘5), a divider before Crop (`EditorTool.changesFrame`; the tool list now one enum for both
   apps, in `Apps/Shared/EditorTool.swift`): on the phone a thin line, on the Mac a
   divider between the tabs. A part's Remove (trash) in its menu stays: it deletes the part.
   Both apps build.
3. **Kit:** removals in the edit (`EditSettings`, version 21: each one's area, patch file and
   whether shown; a new `Part`), the patch composited after decoding, the files saved and loaded
   with the keeper, the fill itself (LaMa, the spike's crop and composite) with tests on a made-up
   picture.
4. **Mac:** the Remove tool, its draw bar and its list.
5. **Phone:** the same, the fill timed in render.log.
