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
- ~~Masks found in the photo are left as they are after a removal.~~ Changed (owner, Dec 9,
  after trying it: a removed person still showed through People and the Subject): **the masks are
  measured again with the removals in** ("Masks after a removal" below).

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
- **The patch is light** (owner, Dec 9, from step 1's tests), kept with the ring's light when
  filled and the noise reduction it was filled at. When exposure or white balance change, each of
  its channels is scaled by the ring's light now over then (step 1, more tests). When noise
  reduction changes, it is filled again (same).
- **Saved as files of the keeper**, as a brush's pixels are (`saveDrawn`, content-addressed): the
  fill at the model's size (512 px, half-float EXR), its feathered hole (8-bit, at most 1024 px)
  and the area marked. The edit refers to them; nothing is filled again when the photo opens, and
  the phone and the Mac render the same patch. (Built in step 3: at full resolution, the stump's
  patch was a 30 MB file and its fill took 870 MB more; the fill has no more detail than 512 px.)

### Masks after a removal

Decided by the owner (Dec 9), over cutting the removed areas out of the masks at render time:
measure again.

- **What's measured:** everything the keeper's masks have (people, skin, faces, the Subject, the
  scene, the classes, baked and matted), from the reference decode with the edit's shown, filled
  removals put in (`ReferenceDecode.settings(for:removals:)`; the half-size matting decode too).
  The scene model's own input (a metered RAW render, not the decode) gets the patches scaled to
  its ring's light there (`RemovalPatches.applyMatched`).
- **Saved** as a `PhotoMeasurements` record of the keeper, by "<the keeper's masks' generation>
  <the fills' hashes, in order>" (`LibraryPhotoItem.removalMeasurements`), so variants with the same
  removals share it, the eye and Undo switch back without measuring, and Regenerate measures them
  again. Every device keeps every set; of two devices' records for one set, the first by name.
  Never pruned yet.
- **The editors** use the saved record at once when the removals change; else the keeper's masks
  until measured. The phone measures only once the fills are done and Remove's draw mode has
  ended (never alongside LaMa), and holds Remove and Fill Again while it measures; the Mac
  measures as soon as no fill is under way. The mask list's spinner shows meanwhile.
- **Previews and exports** (`LightsmithLibrary.masks(for:)`) measure and save them if they aren't
  saved, as for the keeper's own masks; with the fills' files missing, the keeper's masks.
- An edit's mask versions (from undoing a Regenerate) don't apply to them: always the latest.
- Auto still reads the photo without removals.

## Measured (from the spike, iPhone 16 unless said)

- LaMa 512: 426 ms a fill (GPU), the first 1.9 s; 134 ms on the M2 Max. 99 MB (fp16).
- Memory: 66 MB loaded, peak 415 MB after 11 fills, 83 MB after release. The app's limit is about
  3,376 MB; with a photo open and edited, about 2.2–2.5 GB free. Never alongside the Subject matte
  or while masks are being made or baked.
- Larger holes come out soft (the stump, ~11 % of the frame, crop 5.7× the model's size). LaMa at
  768 and 1024 is worse, not sharper.

## Step 1: the fill on the decoded light (Dec 9)

`tools/lama/early.py` with `tools/lama/earlyprobe` (Swift, LightsmithKit), on the spike's three photos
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

### After trying it (owner, Dec 9)

- **Undo while marking** steps back one tap, stroke or brush stroke at a time (the phone's draw
  bar Undo, ⌘Z on the Mac); with nothing left to step back, it takes back the last removal.
  Built: both apps build.
- **The red stays Vision's selection as it is**: no edge refinement for Remove, and the widened
  area the fill takes isn't shown (asked, and decided it's fine).
- **Masks after a removal** measured again (above). Built: both apps build; kit tests pass.
  DSCF0934 (M2 Max, `RemovalTests.testARemovedPersonIsOutOfTheMasks`): its people (Vision's
  person widened 8 px) removed, the person mask 4.04 % of the frame before, 0.00 % after; every mask
  measured again in 1.26 s; the Subject went from 4.36 % (the people) to 74.30 % (Vision picked
  something else). Not yet timed on the iPhone.

## Not known yet

- How the ring gain does at the preview's size (the editor's 1500 px decode) against full size.
- That the analysis maps (dehaze, local Highlights and Shadows) are measured from the picture
  without the patch: whether it shows.
- The fill's time and memory on the phone.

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
   Built (Dec 9; version 22, as main had taken 21 for Upright):
   - `Removal` (`Editor/Removal.swift`): kind (object, brushed), the area (`MaskFile`, reference
     size), the patch (`RemovalPatch`: the EXR's hash, the hole's file, the crop's place and side
     in full-resolution decode pixels, the decode's size, the ring's light, the noise reduction),
     shown. `EditSettings.removals`, `Part.removals`; edits with removals save as 22. Hidden or
     unfilled ones change nothing.
   - **In the decode:** `EditRenderer.decode` puts the shown, filled removals in
     (`RemovalPatches.apply`), so the analysis, the editors' previews, the zoomed view and exports
     all have them. The masks' reference decode uses its own settings, without them (decided).
     `sameDecode` and `MeasurementKey` include the removals' patches, so a decode or an analysis
     made without a patch isn't reused with it.
   - **The gain** (ring now over then) is measured once per decode's settings on a decode at the
     analysis size (1500 px), the removals before it put in, and kept (8 settings); renders apply
     it as numbers. Measured inside each render's graph instead, Core Image wrote the stump's crop
     black in a full-resolution JPEG while the averages over it read right.
   - **The fill** (`RemovalFill`): the RAW decoded only at the scale that gives the crop 512 px
     (1.25× over, then scaled), the hole made at up to 1024 px, the model's input and output as in
     step 1. The whole fill takes the model gate's heavy turn ("LaMa512 fill", metered in
     render.log), the model's call inside it ("LaMa512", `GatedModel`, not kept, CPU and GPU);
     a heavy call inside a heavy turn no longer waits for it (`ModelGate.run`).
   - **The model** is in the kit's resources (`LaMa512.mlpackage`, 99 MB, Git LFS, as SceneLight
     84 MB and SubjectMatte 80 MB are), with `LAMA_LICENSE.txt` (Apache-2.0).
   - **The library:** `saveRemoval` (EXR and hole, ahead of the variant); `loadDrawn` loads the
     removals' EXRs into `RemovalPatches` as it loads brushes; `hasDrawn` waits for them.
   - Measured on this Mac (M2 Max), the spike's masks (`RemovalTests.testFillsOnPhotos`): about
     1.0 s a fill; added to the footprint, the whole fill 199–433 MB (stump 433), the model's call
     166–285 MB; EXR 0.7–1.0 MB.
   - `RemovalTests` (10): saving and reading, what changes the decode, the noise check, the heavy
     turn nesting, the fixture's bright square filled to match round it (0.94 / 0.49 / 1.15 against
     0.90 / 0.39 / 1.14), gain 1 at the fill's settings, the patch following a white balance and
     exposure change (within 3 % of the ring's change), a fill not loaded left out. The kit's
     other tests pass but `testPartsCoverEveryToolValue`, failing on main as well (`focal35` in
     no part). Both apps build.
4. **Mac:** the Remove tool, its draw bar and its list.
   Built (Dec 9); tried by the owner the same day: "works really well".
   - **The tool row:** Remove after Crop (⌘7, `EditorTool.remove`, the eraser icon). Not in the
     phone's row yet (`onPhone`).
   - **No draw mode on the Mac** (owner, Dec 9, after trying the first build: the bar had too many
     buttons): while the Remove tab is open, clicks and strokes on the picture mark; another tab
     drops what's marked and not removed. No Done, Cancel or Undo Removal.
   - **Marking** (`RemovalDraft` in the kit): an object selected by Vision (as Select Object: the
     same clicks, strokes and circling) and what's brushed (the masks' brush, its Size and Feather
     in the panel, [ and ]); the area is the two together (a new file when both are used). Shown
     red over the picture, nothing dimmed (`MaskOverlay`'s `removing`). Marking pauses while a fill
     is under way.
   - **The bar over the picture:** Object / Brush, Add / Subtract (an object's selecting, the
     brush's erase; ⌥ switches for a moment), Remove (↵).
   - **⌘Z** (owner, Dec 9): takes back a removal whole, as any step. With something marked and
     not yet removed, ⌘Z (and Esc) clears that first.
   - **The panel:** the list of removals ("Object 1", "Brushed 2"), each with an eye, Fill Again
     (the removals before it in) and ✕. Reset Remove deletes them all.
   - **Fills** run off the main thread (`Background.editor`), one at a time; each is an undo step,
     its files saved ahead of the edit (the brushes' queue). After noise reduction changes and
     nothing's dragged, removals filled at other noise reduction are filled again one at a time,
     as part of that step (undo brings back the old fill with the old noise reduction); a fill
     that fails isn't tried again until noise reduction changes.
   - Each stroke and selection is saved with the keeper as it's made, as the masks' are, also
     when it's then cleared or cancelled.
   - While something's marked the zoomed-in sharp render isn't drawn (as with Show Mask).
   - A test more in `RemovalTests`: a draft's area (object and brush together, one alone, none). Both apps build.
5. **Phone:** the same, the fill timed in render.log.
   Built (Dec 9); tried by the owner on the iPhone 16 the same day: "it works!"
   - **The tool row:** seven icons, Remove (the eraser) after Crop.
   - **Draw mode**, as the masks' on the phone: the Remove tool (or the panel's Remove Something)
     fills the screen with the picture; one finger marks, two zoom and pan. The draw bar: Object /
     Brush, Add / Subtract, the brush's Size and Feather when brushing, a line on what to do,
     Undo (the last removal made in this draw mode, whole: the phone has no undo of its own),
     Remove, Done. What's marked shows red (the Mac's `RemovalDraft`).
   - **The panel:** Remove Something, then the removals ("Object 1", "Brushed 2"), each with an
     eye, Fill Again and ✕.
   - **Fills** as on the Mac, by the same code (`RemovalFills` in the kit, used by both apps:
     one at a time; what's marked made into the area off the main thread; removals filled at
     other noise reduction filled again once nothing's dragged; a fill under way when the photo
     closes is dropped). Each fill is written to render.log:
     "removal filled (new | again | for noise reduction) in N s, crop N px, EXR N KB", or why it
     failed.
   - Both apps build.
