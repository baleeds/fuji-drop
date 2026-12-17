# Portrait tool, one slider set for masks, Crop and Remove as tool modes

Dec 17, 2026. This started from Stock Refinery milestone 6, the new colour tools in masks
(docs/STOCK-REFINERY-PLAN.md). The owner was worried about how many sliders a panel such as
Masks › People has: 15, plus Color Tools. The mask colour tools are built here (milestone 2).

Everything under "Decided" is the owner's choice. "Build order" is Claude's recommendation, agreed by the owner.
Nothing is built yet.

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
| **Face** | Smooth Skin | Each face's skin only (Face Enhance), as today |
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

Later, not scheduled:
- per-person adjustments, remembered by face
- Wrinkles and Blemishes in Face
- Skin as a mask in Masks
- **Better skin smoothing** (owner, Dec 17). In the owner's experience, Smooth Skin's largest
  effect today is to blur the face's shadows, its shading and depth, into other parts of the
  face, rather than to even the skin. There's probably a smarter algorithm for the result
  wanted. Today's (`EditRenderer`, `smoothSkin`): a frequency separation in stops. Fine detail
  and the face's low-frequency shape are kept, and the band between has its light and dark
  (up to `coarse`) and its colour (up to `wide`) reduced where they depart from the skin
  around them.
