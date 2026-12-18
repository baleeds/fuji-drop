# Portrait tool, one slider set for masks, Crop and Remove as tool modes

Dec 17, 2026. This started from Stock Refinery milestone 6, the new colour tools in masks
(docs/STOCK-REFINERY-PLAN.md). The owner was worried about how many sliders a panel such as
Masks › People has: 15, plus Color Tools. The mask colour tools are built here (milestone 2).

Everything under "Decided" is the owner's choice. "Build order" is Claude's recommendation, agreed by the owner.
Milestones 1 (format and engine) and 2 (the Mac) are built and committed: see their "what's
built" sections below. Milestone 3 (iPhone) is built and committed, not yet tried: see
"Milestone 3: what's built".

**Mockups**, for reference (rough, not pixel designs):
- `docs/mockups/slider-organization.html`: the first options for cutting down sliders
  (Essentials + More, pages in a mask, a Portrait tool, one section open, Find and Changed).
- `docs/mockups/portrait-and-masks.html`: the Portrait tool, the masks' slider set, and earlier
  ideas for Crop and Remove that were replaced.
- `docs/mockups/tool-modes.html`: Crop and Remove as tool modes, the pick, on the Mac and the
  iPhone.

## Decided (owner, Dec 17)

### The tool row

- **Six panels:** Light, Color, Portrait, Masks, Stock, Detail. Portrait shows only when the
  photo has people. Crop and Remove aren't tabs any more (see "Crop and Remove as tool modes").
- Rejected: Capture One's model, where the masks sit over every slider and the base photo is the
  global layer. It supports every slider in masks, but working with masks doesn't feel
  streamlined.

### Portrait

One tool for the people in the photo. The People mask should never be needed for a person's own
adjustments. It has room to grow: per-person adjustments (maybe remembered by face as a
default), and sliders such as wrinkle reduction and blemish removal. Sliders apply to everyone
for now, as Face Enhance does today.

| Section | Sliders | What it covers |
|---|---|---|
| **Person** | Exposure, Contrast, Highlights, Shadows | The person's light (today People's Exposure and Contrast) |
| **Skin** | Shine, Uniformity, Temperature, Tint, Saturation | All of each person's skin (today's Skin mask: face, neck, arms, hands). Shine is today's Skin Highlights. |
| **Face** | Smooth Skin, Blemishes | Each face's skin only (Face Enhance). Smooth Skin evens redness without touching the light; Blemishes heals small red spots (Dec 18) |
| **Eyes** | Brow Shadow, Under Eyes, Eye Whites, Iris | |
| **Mouth** | Lips, Teeth | |
| **Hair** | Definition, Color | |

- **Skin's colour is Temperature and Tint**, in place of Warmth and Hue. Temperature does
  Warmth's job through the stock, and Tint covers red or sallow skin, which Hue did.
- **Eyes splits into Eye Whites and Iris.** Today one slider does both: the iris gets
  Saturation 0.6 and some sharpening, and the whites are whitened (Saturation −0.8, +0.4 EV),
  at full (`EditRenderer.faceEnhance`).
- **Hair splits into Definition and Color.** Today one slider: Texture 0.6, Sharpening 0.1 and
  Clarity 0.15 (Definition), and Saturation 0.15 (Color), at full (`DetailTuning`).
- **Skin as a mask in Masks:** maybe later, not now.

### Masks: one slider set for every mask

Every mask has the same sections in the same order. The colour tools come last.

| Section | Sliders |
|---|---|
| **Light** | Exposure, Contrast, Highlights, Shadows, Dehaze |
| **Color** | Temperature, Tint, Saturation |
| **Detail** | Texture, Clarity, Sharpening, Lens Blur |
| **Color Tools** | Ranges and Wheels tabs, at the bottom. Wheels gain Offset. The old Mixer is dropped (Dec 16). |

- **Shadows** is new in masks.
- **Warmth gives way to Temperature and Tint**, as Windows has today: on the light before the
  stock.
- **Hue is dropped.** Ranges do that job inside a mask.
- **Older edits' Warmth and Hue are dropped**, in masks and on Skin. An edit with them opens
  without them and saves without them when it next changes, as the whole frame's mixer was
  dropped (Dec 15). This includes Auto's Skin Warmth on older edits.
- **People is a normal mask** (like Buildings or Vehicles) with the full set, added only when
  wanted. Auto sets nothing on it. Auto never set the Person layer before either.
  Its person's light and its skin are in Portrait.

### Crop and Remove as tool modes

- **A tool is started, worked in, and finished with Done or Cancel.** While a tool is on, its
  controls take the place of the editor's tabs and panel. Leaving puts back the tab you were on,
  as you left it.
- **Mac:** Crop and Remove are buttons in the window toolbar. They replace today's Crop button,
  which only shows the frame. While one is on, a bordered panel covers the sidebar's tabs and
  panel, with Cancel and Done. The scopes and Auto stay above it.
- **iPhone:** Tools (SF Symbol `wrench.and.screwdriver`) is the last item in the icon row, after
  a divider, and opens a sheet with Crop and Remove. A tool runs as draw mode: the top bar, panel
  and icon row hide, the picture gets the screen, and the tool's controls are in the glass bar.
  Crop is new to draw mode.
- **Drawing stays shared with masks.**
  - **Mac:** Remove keeps today's capsule bar over the picture (`RemoveBar`, the same pattern as
    a mask's `SelectObjectBar`).
  - **iPhone:** Remove keeps today's draw bar (`RemoveDrawControls`).
  - The tool's panel holds what isn't drawing.
- **Removals are listed like masks:** chips on the iPhone (across the top of the draw bar), and
  rows on the Mac (in the tool's panel, with ＋).
  - Selecting a removal shows its area as an outline on the picture, not a tint, so the fill
    shows through. It also shows its options: eye, Fill Again, Delete.
  - ＋, or nothing selected, means marking a new one.
  - There's no Mark Again. To change a removal's area, delete it and mark it again.
- **Esc cancels the tool.** In Remove, an Esc with something marked clears that first, as today,
  and the next Esc cancels.
- **Ending a tool by moving on:** pressing a tab (or ⌘1–⌘6) while a tool is on ends it with
  Done, and so does starting the other tool.

## What the decisions need

- **Format:** new keys in the edit. Edits that use any of them save as a new version:
  - Person's Highlights and Shadows
  - Skin's Temperature and Tint
  - Eye Whites and Iris, Hair Definition and Color
  - Shadows in masks
  - Temperature and Tint on every region
  - Ranges and Offset in masks

  Older edits open with:
  - their masks' and Skin's Warmth and Hue dropped
  - Eyes' value in both Eye Whites and Iris
  - Hair's value in both Definition and Color
  - People's Exposure and Contrast as Portrait's Person
- **Engine:** Shadows on the light before the stock, in masks and in Person (a toe, as Highlights
  has a shoulder).
- **Auto:**
  - Skin's Warmth +0.08 becomes a Temperature move, to be retuned.
  - Eyes 0.30 and Hair 0.30 set both halves of each pair until they're tuned apart.

## Build order (recommended by Claude, agreed by the owner, Dec 17)

The Mac comes first, as for presets and the Refinery, then the iPhone. Each milestone is tried by
the owner before the next.

1. **Format and engine.** The new keys and loading older edits (above); the Mac and iPhone
   builds both read and render them, before any UI changes:
   - Shadows in masks and Person.
   - Temperature and Tint on every region.
   - The Eyes and Hair halves, rendered separately.
   - Ranges and Offset inside a mask (the colour editor's kernel, limited to the mask).

   Tests: older edits open as described, and each new key renders.
2. **Mac: masks, tool modes and Portrait**, in one milestone, in this order:
   1. **Masks:** the shared slider set on every scene and drawn mask, with Ranges and Wheels at the
      bottom. This is Stock Refinery milestone 6's mask colour tools.
   2. **Crop and Remove as tool modes:** the toolbar buttons, the tool panel over the sidebar,
      Cancel and Done, and the removals listed like masks with an outline. This comes before
      Portrait, because it frees room in the tool row: Portrait added first would make eight
      tabs.
   3. **Portrait:** the tool and its six sections, with People becoming a normal mask in the same
      step. They have to land together, so a person's light and skin are never in neither place.
      Auto's face and skin settings go to Portrait.
3. **iPhone.** The same, in one milestone:
   - the icon row with Tools
   - Crop and Remove in draw mode
   - removals as chips
   - Portrait's sections as chips
   - masks' sections as chips, with Ranges and Wheels.
4. **Auto tuning.** Skin's Temperature in place of its Warmth; Eye Whites and Iris, and Hair's two
   halves, tuned apart on the owner's photos.

### Milestone 1: what's built (Dec 17, 2026; commit cd2686a)

- **Edit version 32** (`EditSettings`). An edit is saved as 32 only when it uses something new:
  - a mask's Shadows, or its ranges or Offset;
  - Highlights on a region that had no Highlights before (all but Skin, Windows, Background and
    the drawn masks);
  - Eye Whites and Iris, or Hair's Definition and Color, at different values.

  Each pair's first half keeps its old key (`faceEyes`, `faceHair`), which older apps read as both;
  the second half is saved as `faceIris` or `faceHairColor`.
- **Older edits:**
  - A mask's Warmth and Hue are no longer read, Skin's included (as layers, and as version-16
    `skinWarmth` and `skinHue`). They're left out when the edit is next saved.
  - `faceEyes` and `faceHair` are read into both halves.
  - People isn't moved to Portrait yet. Portrait's Person is still the People mask's person layer,
    and Portrait's Skin its skin layer. Person's Highlights and Shadows are stored there.
- **Engine:**
  - **Shadows:** a mask's Shadows is a toe in the masks' tone kernel (`FilmLight.filmMaskedTone`),
    measured half from the pixel and half from its region, as Highlights is. It's blended in stops.
    Black is kept: the toe fades out from 5 stops below its knee, over 2.5 more. The starting values
    are untuned: knee at 35 luma, 1.5 stops wide, 0.4 per stop (`FilmTuning.maskShadows`).
  - **Highlights on every region:** each region has a Highlights shoulder. Those without their own
    use the drawn masks' shoulder. Person has its own, at the drawn masks' values for now
    (`FilmTuning.personHighlights`).
  - **Temperature and Tint** were already read, and rendered on the light before the stock, for
    any region (`EditRenderer.lightBalance`), so they don't make an edit version 32.
  - **A mask's ranges and Offset** (`MaskAdjustments.colorStudio`, `ColorStudio.forMask`: no
    Density, curves or warp) use the colour editor's kernel. They're blended by the mask, after the
    mask's mixer and wheels.
  - **Eye Whites and Iris, Hair's Definition and Color** render apart (`EditRenderer.faceEnhance`).
- **Masks' old Mixer** is still read and rendered. It goes with milestone 2's mask colour tools.
- **Auto:**
  - Skin's Warmth +0.08 is now Temperature +0.019, the same shift in mireds
    (`AutoRegionTuning.temperature(forWarmth:)`).
  - The sky's Warmth, from its colour, became Temperature the same way.
  - Eyes and Hair set both halves.
  - Auto's edits still save as before: version 31 already read and rendered Temperature and Tint
    on any region, so they don't need 32.
- **The editors** (Mac and iPhone): no new controls.
  - The masks' colour sliders come from the kit, so Warmth and Hue are replaced by Temperature and
    Tint on every region, Skin included.
  - Shadows and Person's Highlights aren't shown.
  - Face Enhance's Eyes and Hair sliders set both halves.
- **Tests:** `PortraitFormatTests` (10). They cover older edits opening, the pairs, the version
  rules, the Shadows toe, and each new key rendering on a drawn mask.
  - The whole kit suite: 922 tests. 5 of them also fail on HEAD without these changes:
    `testPartsCoverEveryToolValue`, 3 in `LensBlurTests`, and `testThePreviewHoldsItsMasks`.
  - The Film light kernels are precompiled again (`tools/build-kernels.sh`), and
    `KernelLibraryTests` passes.
- Both apps build (Debug, Mac and iOS).

### Milestone 2.1: what's built (Dec 17, 2026; commit 8df9f6b)

- **One slider set** (`MaskRegion.sharedSliders`) on every scene and drawn mask, in three
  sections:
  - Light: Exposure, Contrast, Highlights, Shadows, Dehaze;
  - Color: Temperature, Tint, Saturation;
  - Detail: Texture, Clarity, Sharpening, Lens Blur.

  The editors draw these from the kit, so the iPhone shows them too. People's person and skin are
  unchanged until step 3: the person's Lens Blur is still a Lens section under Face.
- **Masks' old Mixer dropped**, not converted (`MaskAdjustments`): an edit with one opens without
  it, and saves without it when it next changes.
- **Mac Color Tools** (under a mask's sliders, People's on its skin):
  - Ranges: the Color tool's Editor page, editing the mask's ranges
    (`MacEditorModel.maskStudioLayer`). The dropper, the range wheel's photo colours and Show Range
    all work inside the mask. Its colours are read from the picture before the mask's ranges and
    the photo's.
  - Wheels: the Balance page's four wheels (Offset, Shadows, Midtones, Highlights) and Balance.
  - Whether Color Tools is open, and which page, is kept in the model (`maskColorPage`) across masks.
    Selecting another mask clears the selected range, Show Range and the dropper.
- **iPhone:** the mask Mixer page is gone. Color Tools shows the wheels, now with Offset. Ranges
  come to the iPhone in milestone 3.
- **Tests:** `testOneSliderSetForEveryMask`; an old mask mixer drops on open; Lens Blur last in
  Detail. The affected suites pass except the 5 tests that also fail on HEAD. Both apps build.

### Milestone 2.2: what's built (Dec 17, 2026; commit 810e3f0)

- **Mac only.** The iPhone keeps Crop and Remove as tabs until milestone 3; `EditorTool` still
  lists them for it.
- **Toolbar:** Crop and Remove buttons beside Before and Split, in place of the old Crop toggle.
  Each is gold while its tool is on (`EditorToolbarButton`). Remove is off on a view-only variant.
- **While a tool is on** (`MacEditorModel.frameTool`):
  - A gold-bordered panel (`FrameToolPanel`) covers the tabs and the tab's panel. It has the
    tool's name and Reset at the top, and Cancel and Done at the bottom. The scopes and Auto stay
    above it.
  - The tabs show at a quarter opacity behind it and can't be clicked.
  - Undo, Before and Split keep working. Before or Split hides Crop's frame until it's off, and
    starting Crop turns them off.
  - The toolbar's ‹ ›, Export and Done are off, and so are ← → and E.
- **Cancel** puts the tool's part of the edit (geometry, or the removals) back as it was when
  the tool started, as one undo step. A new removal's fill still under way is dropped.
- **Ending by moving on:** ⌘1–⌘5 or a tab ends the tool with Done, then shows that tab. Starting
  the other tool ends this one with Done. Pressing the same button or key again is Done.
- **Keys:**
  - C starts Crop and R starts Remove.
  - ↵ removes what's marked if anything is; otherwise it's Done.
  - Esc clears what's marked first; otherwise it cancels.
  - Scopes Area moved from R to ⇧R.
- **Removals list** (in Remove's panel, like the Masks list):
  - Rows with each removal's share of the photo (`Removal.coverage`). A row's right-click menu has
    Show/Hide, Fill Again and Delete.
  - Selecting a row (`selectedRemoval`) pauses marking: what's marked is dropped and the bar
    hides. Its area is outlined on the picture (`MaskOverlay(outlining:)`): a white line just
    outside the edge on a dark halo, with nothing tinted. Its eye, Fill Again and Delete show
    under the list.
  - ＋ clears the selection and starts marking a new one. There's no Mark Again.
- **Crop's panel:** the aspects and Rotation; the old Show Crop Frame / Done button is gone.
- **Tests:** `testASelectedRemovalsCoverageAndOutline`. Both apps build.

### Milestone 2.3: what's built (Dec 17, 2026; commit e7fc591)

- **Storage:**
  - Portrait's Person and Skin are the person and skin layers that held People
    (`MaskRegion.person`, `.skin`). Older edits' People opens as Portrait with no conversion,
    and saves at the version it had.
  - People in Masks is a new region, `MaskRegion.people`. It is the person mask with every
    mask's sliders, and can be inverted, duplicated and combined like any other mask.
  - `.people` isn't in `allCases`, because it measures nothing of its own. Its fixed id comes
    after the measured regions', so theirs are unchanged.
  - An edit with a People mask (as a mask or a part of one) saves as version 32.
- **Titles:** the person layer is now "Person"; "People" is the mask.
- **The Masks list** (`listedMaskItems`) leaves out Portrait's two layers. On the Mac, Masks' +
  offers People (`.people`) where a person mask was found (not on faces alone), and no longer
  the person and skin pair.
- **Paste and sync:** a People mask goes with Regions, onto photos with people; Portrait's
  Person and Skin with Faces, as before.
- **Mac Portrait tab** (`EditorTool.portrait`, between Color and Masks), six sections:
  - Person: Exposure, Contrast, Highlights, Shadows. People's Lens Blur from older edits shows
    here only while it's set.
  - Skin: Shine (its Highlights), Uniformity, Temperature, Tint, Saturation.
  - Face: Smooth Skin, Blemishes (Dec 18).
  - Eyes: Brow Shadow, Under Eyes, Eye Whites, Iris.
  - Mouth: Lips, Teeth.
  - Hair: Definition, Color.

  Moving a Person or Skin slider adds both layers. Reset clears Person, Skin and Face Enhance
  and keeps the layers.
- **When the Portrait tab shows:** when the photo has people or faces, or when the edit uses
  Portrait. It also stays while it's the tab shown. Opening it finds the masks, as Masks does.
- **The people check** (`PhotoReading.hasPeople`) runs as the photo opens:
  - With saved masks in hand, it reads them.
  - Otherwise it measures people and faces first, ahead of the other masks, which reuse them.
    It gives way to the editor's renders.
- **Mac Masks:** Face and the person's Lens section are gone from the Masks panel.
- **Auto** is unchanged: it already set the person and skin layers and Face Enhance, which are
  now Portrait's. It sets nothing on a People mask.
- **iPhone, until milestone 3:**
  - It has no Portrait tab (`EditorTool.onPhone`) and still lists the person and skin as one
    item, now titled Person.
  - Its Masks + still adds the person and skin pair (`addableRegions(portrait: false)`), not
    the People mask.
- **The colour mixer's code is gone** (`ColorMixer`, `MixerColor`). Neither the frame (since version
  30) nor masks (since 2.1) have one. The colour tools kernel is the wheels only, rebuilt
  (`378b8c79d6ae4649.colorTools`).
- **Mac Masks and Remove share their list** (`PanelListHeader`, `PanelList`, `PanelListRow`).
- **Tests:** `testPortraitIsThePersonAndSkinLayers`, `testOlderPeopleIsPortrait`,
  `testPeopleIsANormalMask`, `testAPeopleMaskPastesWithRegions`; MaskTests titles updated. The affected suites pass except the
  tests that also fail on HEAD (`testPartsCoverEveryToolValue`, 3 in LensBlurTests). Both apps
  build.

**After the owner's first try of milestone 2 (Dec 17):**
- Portrait shows the face count ("3 faces") with an eye that shows the person, skin and face
  parts over the photo (`MaskOverlay.portrait`).
- The panel title is a headline in title case, so it differs from the first section heading.
- Slider rows are more compact (34 points high, 6 between).
- Code-review fixes: a removal's selection clears when the removal goes; Esc during Remove's
  smart select ends the select, not the Remove session; the people check runs on the prime
  queue and stops when the photo changes, and never measures after being cancelled.

### Milestone 3: what's built (Dec 17, 2026)

- **The icon row:** the six tabs (`EditorTool.panels`, shared with the Mac; Portrait only when the
  photo has people, or while it's shown), a divider, then Tools (`wrench.and.screwdriver`). Tools
  has a dot when the edit crops or removes.
- **Tools** opens a short sheet with Crop and Remove (`EditorTool.modes`). Remove is off on a photo
  that can't be edited.
- **Tool modes are draw mode** (`EditorModel.frameTool`): the top bar, scopes, panel and icon row
  hide, and the tool's controls are in the glass bar (`DrawBar`). The tab under it stays as it
  was. Cancel puts back the tool's part of the edit (`finishTool(keep: false)`).
  - **Crop** (`CropBar`): the aspects, Straighten, Vertical and Horizontal; then Cancel, Rotate,
    Flip, Reset and Done. The frame is over the whole picture, as before.
  - **Remove** (`RemoveBar`): the removals as chips across the top, with ＋ New first. Under them,
    New shows today's marking bar (`RemoveDrawControls`: Object or Brush, Add or Subtract, the
    hint, Undo, Remove, Done). A selected removal is outlined on the picture
    (`MaskOverlay(outlining:)`) and shows its eye, Fill Again, Delete and Done. Remove has no
    Cancel; Undo takes back marking steps, then the removals made since Remove started.
  - The old Crop and Remove panels are gone.
- **Portrait tab** (`PortraitControls`): the face count with an eye (`MaskOverlay.portrait`), then
  the six sections as tabs, one shown at a time, a dot on those changed. "Finding people…" and "No
  people found in this photo." as on the Mac. Reset Portrait at the bottom.
  - The sections and their sliders are one list, `PortraitSection` (Apps/Shared), which the Mac's
    panel now reads too.
  - The people check on open (`PhotoReading.hasPeople`, on the prime queue) runs as on the Mac,
    in Low Power Mode too.
- **Masks:**
  - The chips list `listedMaskItems`: Portrait's person and skin aren't in it.
  - ＋ offers the People mask, not the person and skin pair. The kit's
    `addableRegions(portrait:)` is gone; `addableRegions` never offers the person layer.
  - Face and the person's Lens section are gone from Masks.
  - Under the Selection strip, the mask's sections as tabs (Light, Color, Detail, Color Tools), a
    dot on those changed. Color Tools has Ranges and Wheels tabs.
  - A mask's Ranges are the colour editor's, inside the mask (`EditorModel.studio`, as the Mac's):
    the dropper, Show Range and the hue strip read the picture without the mask's own ranges.
- **Dots:** Masks' dot counts only listed masks; Portrait has its own (`usesPortrait`).
- **Builds:** the iPhone app (Debug, generic iOS) and the Mac app (Release) build. PortraitFormatTests
  and MaskTests pass (35 run, 3 skipped). Nothing was tried on a phone.

Later, not scheduled:
- per-person adjustments, remembered by face (planned Dec 18: docs/PER-PERSON-PLAN.md)
- Wrinkles in Face (Blemishes is built, Dec 18)
- Skin as a mask in Masks
- **Better skin smoothing** (owner, Dec 17; built Dec 18, below). In the owner's experience, Smooth Skin's largest
  effect today is to blur the face's shadows, its shading and depth, into other parts of the
  face, rather than to even the skin. There's probably a smarter algorithm for the result
  wanted. Today's (`EditRenderer`, `smoothSkin`): a frequency separation in stops. Fine detail
  and the face's low-frequency shape are kept, and the band between has its light and dark
  (up to `coarse`) and its colour (up to `wide`) reduced where they depart from the skin
  around them.

## Smooth Skin and Blemishes (Dec 18)

Built from the prototype in tools/skin-smoothing (its README has the samples and the
measurements). The owner chose to split it into two sliders: old edits switch to the new Smooth
Skin at their saved amount, Blemishes off, and Auto sets Smooth Skin only.

- **Smooth Skin** (`faceSkin`, same key; `EditRenderer.smoothSkin`): skin's colour in stops is
  modelled as melanin and haemoglobin (`Blemishes.haemoglobin`, `melanin`). Only haemoglobin is
  evened, against the skin's own average round it (6 % of the face's width), with pores kept.
  Raised redness is taken away almost entirely, and paler than average only a little. Its
  direction has no light in it, so the face's shading, shape and relief don't move. The old
  algorithm, which blurred the shading, is gone.
- **Blemishes** (`faceBlemishes`, version 33, saved as 33 only when used; `Blemishes.swift`):
  - Each face is searched once on a grid (at most 400 px wide) from the base-exposure decode
    and kept with the faces, as Eye Shadows' grids are.
  - A blemish is a patch of any shape that is clearly redder than the skin round it, not browner
    (moles, freckles, stubble), and not much darker (hair, holes). It must be 0.5–5 % of the
    face's width and not long and thin (a crease). Its peak must stand out by 5× the face's own
    spread of redness and by 4× the local noise.
  - It must lie well inside the skin, in lit skin away from the light's edges, and off the nose
    tip and wings.
  - Brightness is judged relative to the face's bright skin, so an underexposed photo finds the
    same spots.
  - Healed in stops: filled from the clean skin round it, with pore texture put back.
- Not done: a guard for clipped red channels, detection on a denoised picture for high ISO, and
  colour edges under mixed light. Nothing was tried on a phone or the Mac app by hand. CI builds
  and runs the tests.
