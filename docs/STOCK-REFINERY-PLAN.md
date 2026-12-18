# Stock Refinery

A tool for making new stocks: a base stock refined with the colour editor's tools (ranges,
wheels, curves, warp, Density, Offset), saved as a stock of its own that shows in the stock
grid with its Intensity. The per-photo Color tool keeps the tools for correcting one photo.
Mac first. Grew out of the colour editor prototype of Dec 14, 2026 (below).

## Status

The colour editor prototype is committed on `claude/wizardly-rubin-9zc13t` (Dec 15, 2026, on
top of `claude/zoom-render-speed`). It lives in the Color tool today. The plan's questions were
answered on Dec 14, 2026 (Decisions), and the two left under question 1 on Dec 15. Milestone 1
(Format) is built in LightsmithKit (below, "Milestone 1: what's built"); the Refinery's UI isn't.
Milestone 2 (the engine on RAFs) is under way: measured, with two kernel changes, and the
scales set to defaults (no Capture One comparison).
Milestone 3 (the Color tool) is built (below); the old whole-frame mixer is dropped.
Milestone 4 (Refinery v1, Mac) is built (below).
Milestone 5 (iPhone) is built (below).
On Dec 16, 2026 the owner reported that the Refinery has been used on the Mac, milestone 5 tried
on the phone, and the phone's render times checked, all fine (no figures recorded here).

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
- **Built-in stocks never change either** (owner, Dec 15, 2026). A refined stock names its
  base by id, so a retuned built-in stock ships under a new id, as a new file; none is removed.
  `StockTests.testBuiltInStocksNeverChange` pins each bundled file's SHA-256.
- **An edit file moved to another library on its own**, without its stock version: not needed
  (owner, Dec 15, 2026).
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
- **Set without Capture One (owner, Dec 15, 2026: "pick sensible defaults"; adjustable
  later):**
  - range Hue ±30° (`ColorRange.rangeHueDegrees`; the prototype's ±60°, halved);
  - Hue vs Hue ±60°;
  - range Lightness ±1 stop;
  - Density as in the prototype;
  - Uniformity pulls toward the picked colour, and its Lightness pull only within reach of
    the picked lightness (Milestone 2, below).
  - Before this, these were to be tuned on X-T1 RAFs against Capture One in milestone 2.

### Skin Uniformity (owner, Dec 15, 2026)

- **The per-photo Color tool doesn't offer the Skin range's Uniformity.** Skin is evened by the
  Skin mask's Uniformity (`EditRenderer.evenSkin`). That one keeps to the skin the mask finds,
  pulls each person toward their own average, changes colour but not lightness, and keeps
  detail finer than 0.4 % of the frame.
  - A range's Uniformity takes every colour in its slice and pulls it toward one target,
    lightness and fine detail included.
  - Built (Mac): the Skin range shows a note pointing to the Skin mask instead of the sliders.
    An edit that already uses them still shows them.
- **Range Uniformity stays** for other colours (foliage, sky) and in refined stocks, which
  can't know where the people are.

### The old mixer and masks (owner, Dec 14, 2026: question 7)

- **The whole frame's old mixer is dropped, not converted** (owner, Dec 15, 2026: "just
  abandon them"; replaces the Dec 14 decision to convert it to ranges). An edit with one opens
  without it, and saves without it when it next changes. Auto doesn't read the mixer.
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
  colour in the photo, then dialled in (Select: a hue strip, the photo showing only the range)
  and changed with sliders (Adjust), as on the Mac; the wheel's drag handles stay Mac-only.
  (Changed Dec 15, 2026 from dragging on the photo, Lightroom mobile's targeted adjustment;
  see milestone 5.)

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
- The kernel reads its parameters from a small table image. It's a sampling kernel, so
  `tools/build-kernels.sh` links it with `-framework CoreImage`; a kernel that links without it
  is linked as before.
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
- After the rebase onto `claude/zoom-render-speed` (Dec 15): `PhotoEngineTests`'
  `testThePreviewHoldsItsMasks` fails when run with the rest of its suite (passes alone), and
  `EditRendererTests.testPartsCoverEveryToolValue` fails; both fail the same way on that branch
  before the colour editor commit.

## Milestone 1: what's built (Dec 15, 2026)

- **Format** (`Editor/RefinedStock.swift`):
  - `StockVersion`: the refined stock's id, its base stock, the base's Intensity and the
    editor's settings, never changed. Its id is the first 128 bits of a SHA-256 of the version
    as stored (sorted keys), its id left blank. The test version is under 5 KB.
  - `RefinedStock`: the name, pointing at its latest version, with a `Stamp` and a deleted
    marker, merged as presets are (newest wins; a newer app's is never written back).
  - An edit on one stores `stock = "refined:<version id>"`, saved as version 30, the same
    version as the colour editor. An app from before it doesn't have that stock, so it opens
    the edit read-only.
  - `RefinedStocks.shared`: the versions and names the library has read, for the renderer
    and pickers.
- **Rendering**:
  - A refined stock renders its base stock at (base Intensity × the photo's Intensity), then
    the stock's colour settings faded by the photo's Intensity, then the photo's own.
  - It's one kernel pass with a 65 × 24 table: the stock's rows 0–11, the photo's 12–23. The
    blurred copy is put through the stock's half (faded the same) and read by the photo's;
    with no photo half, it isn't.
  - A version not on the device yet renders on Standard (`refinedStockMissing`); the edit
    still opens. A version this app can't render (newer format, or a base stock it lacks)
    opens the edit read-only.
- **Reading safely**:
  - Every field of a range reads with a default when missing or unreadable, held to its
    range; a range without a hue is left out.
  - Unreadable curves, curve points and warp nodes are left out.
  - A `studio` that can't be read at all opens the edit without it.
- **Library**:
  - Versions and names are shared records (`stockversion-<id>.json`, `stock-<uuid>.json`
    beside the presets), kept in the catalog and registered at open.
  - Reconcile takes them before photos' records. A version that arrives marks the previews
    of the variants on it due again.
  - While a version's write to the store is failing, photos' records wait in the outbox.
  - API: `createRefinedStock`, `saveRefinedStock` (a new version only when the settings
    changed), `renameRefinedStock`, `deleteRefinedStock` (the versions stay).
  - The update prompt: `onOlderVersions(of:)` gives the variants and presets on a stock's
    older versions (its count); `updateToLatestVersion(of:)` moves them all to the latest
    (their Auto baselines too, Intensity and every other setting kept) as one `BatchEdit`,
    which `undo` takes back, presets included. A variant or preset changed since is left.
- **Measured** (`RefinedStockTests`):
  - The stacked kernel matches the Swift reference within 0.006 on the flat test colours at
    Intensity 1, 0.6 and 0.
  - One pass against two (stock, then photo, each with its own blur) on the 768 px test
    landscape, sRGB-encoded: mean difference 0.00028, worst 0.053, 0.47 % of pixels over 1/255.
- **Built-in stocks pinned**: `StockTests.testBuiltInStocksNeverChange` fails when a bundled
  `.stock` file changes, is removed, or is added without its SHA-256 pinned. The pin covers the
  file only; the app's code that renders a stock (its header's middle grey, black offset,
  effects) isn't pinned.
- **Not built in milestone 1**: picker cards for refined stocks (the Mac's in milestone 4; the
  iPhone's in milestone 5).

## Milestone 5: the iPhone (Dec 15, 2026)

- **Refined stocks in the stock grid** (`EditorModel.refinedStocks`, from the library): cards
  with thumbnails after the built-in stocks, chosen when the photo is on any of a stock's
  versions. A tap puts the photo on the latest; the caption says when it's on an earlier one.
  Stocks are made, renamed and deleted on the Mac only.
- **The Color tool's pages** are Basic, Ranges and Wheels.
  - Basic has Density, after Saturation.
  - A refined stock's line ("<name> also adjusts colour (…)") shows above the pages, as on the
    Mac.
- **Ranges: a Selection strip, then sliders, as a mask** (owner, Dec 15, 2026, after trying the
  first version: "dial in the range that you're selecting and then apply your tweaks using
  sliders"; then, instead of Select and Adjust chips, "what masks do with an eye and an edit"):
  - A chip per range, **Pick** (a dropper) and **Add** (the preset colours). A tap with the
    dropper selects the enabled range that takes that colour most (weight over 0.5,
    `ColorStudio.range(taking:)`) or makes one round it (`ColorRange.picked(linear:)`, shared
    with the Mac's dropper). Adding or picking a range opens its Selection strip.
  - **The Selection strip** (the mask's header, shared: `StripHeader`): closed, "<name> · ±15°,
    fades 25°", the eye and Edit; open, Selection, the eye and Done. Opening it turns the eye on,
    closing it off; the eye alone shows the range without opening it. Leaving the page or the
    tool closes it and turns the eye off.
  - **Open:** a hue strip centred on the range, showing out to past its falloff and at least
    ±90° (the whole circle at most), held still while a mark is dragged and centred again after.
    Under it, grey bars show the photo's colours by hue (`LinearPixels.hueHistogram`, counted by
    chroma). Over it, the range's core (solid lines) and falloff (dashed), and a tick for each
    other range. The middle mark moves the range round the hues, the marks above set Width, those
    below Falloff; each drag is relative to where it pressed. Width and Falloff sliders are below.
    When a pair of marks sit closer than a finger, the way the finger first moves picks the side,
    so dragging outward always widens. A picked range starts ±15° with 25° falloff (an added
    range's width, `ColorRange.defaultWidth`), on both apps; it was ±10° and 22°. Under them, as
    on the Mac (owner, Dec 15, 2026: "match the desktop version"): Saturation From and To,
    Lightness From and To, and Softness, each "Any" at the end that doesn't limit; the closed
    strip's summary adds the limits set ("saturation 30+", `ColorRange.bandNotes`).
  - **The eye:** the photo shows only what the range takes (`ColorStudio.showing`, the Mac's range
    view), with no sharp zoomed area over it (kept, not dropped: it comes back with the eye off);
    not while the dropper is armed or Before shows. A range turned off still shows alone, on
    both apps.
  - **Under the strip, always:** Hue, Saturation, Lightness and Uniformity (not Skin's, as on the
    Mac) with the Mac's line on what Uniformity does, then Turn Off and Delete. A long press on a
    range chip: Duplicate, Turn Off and Delete, as the Mac's chip menu.
  - **The Mac's dropper now matches the phone's:** a click on a colour a range already takes
    selects that range rather than making another round it.
  - Still Mac-only, as planned: the range wheel and its handles, and the Centre slider (the
    strip's middle mark does it on the phone).
  - The photo pans, zooms and holds for Before as usual; only the dropper's tap goes to the
    colour editor.
  - The colours are read from a small render of the photo without its colour editor or the
    effects after it (`colourProbe`, `EditSettings.colourEditorInput`, `LinearPixels` at 360 px),
    made when the page shows, on returning to the Color tool, when masks arrive and after each
    change.
  - The first version (Dec 15, commit e908df1) had no steps: one finger on the photo picked the
    colour and dragging sideways changed one property (Lightroom mobile's targeted adjustment).
    It was replaced.
  - The refined stocks are read before the photo's first stock thumbnails, so they're made once.
- **Wheels:** Offset (the photo's `ColorStudio.master`), Shadows, Midtones and Highlights in a
  row. A tap on a wheel's name shows its Hue, Saturation and Luminance sliders; then Balance.
  Masks' wheels get the same sliders, without Offset.
- **Code review fixes (Dec 15, 2026):** the probe is refreshed on returning to the Color tool and
  when masks arrive, and a failed read leaves none and tries once more after half a second. The
  probe has no halation, grain or vignette (`testColourEditorInput`), as the colour editor never
  sees them, on the phone and for the Mac's dropper. (The drag fixes went with the drag.)
- **Checked:** the iPhone and Mac apps build; the kit tests touched pass.
- **Not done:** tried on the phone; render times on the phone (with the milestone 2 render-time
  test, still waiting).

## Milestone 4: Refinery v1 on the Mac (Dec 15, 2026)

- **Wheels in a stock** (`StockVersion.grading`, format 2): a refined stock holds the Shadows,
  Midtones and Highlights wheels and Balance beside its colour editor.
  - A version without them is still written as format 1, with no `grading` key, so its id
    doesn't change. One with them is format 2, which an app from milestones 1–3 opens read-only.
  - They render before the photo's Vibrance, Saturation and wheels, faded by the photo's
    Intensity (`ColorGrading.faded`). The order is: the base stock, the stock's tone curves, the
    stock's wheels, the photo's Vibrance, Saturation and wheels, then one pass with the stock's
    colour editor and the photo's. So the photo's Vibrance, Saturation and wheels come before
    the stock's ranges, curves and warp, not after them (`testAStocksOwnGoesBeforeThePhotos`).
- **Tone curves in a stock** (`ToneCurves`, `StockVersion.tones`, format 2; owner, Dec 15,
  2026: "Luma and color channel curves", keeping the horizontal layout):
  - Luma, Red, Green and Blue, on sRGB-encoded values, first after the base stock and faded by
    the photo's Intensity. The channels go first; then Luma scales each colour by the change in
    its Rec.709 luma, so hue and saturation stay. Luma never goes below black
    (`testLumaNeverGoesBelowBlack`).
  - Stored as the colour curves are, as offsets: flat through the middle is no change, and a
    point at the box's edge moves its value by half the range (`ToneCurves.reach`).
  - A kernel of its own (`toneCurves`, dedaeee601296270), so no other kernel changed.
  - Tested: the kernel against its Swift reference within 0.01 on five colours; Luma keeps a
    colour's channel ratios exactly; the version's format and id (`testToneCurves`).
- **Where it opens** (`MacEditorModel`, "Refinery"):
  - **New Stock**, a card in the stock grid. It starts from the photo's built-in stock at its
    Intensity (a LUT starts from Standard), or as a copy of a refined stock ("<name> Copy").
  - **Edit in Refinery**, from a refined card's right-click menu or a button under the Color
    tool's note. It opens the stock's latest version.
  - **Save Colour as Stock…**, under the Color tool's Editor and Balance pages. It starts a new
    stock on the photo's built-in stock with the photo's ranges, Density, Offset and wheels; the
    photo's own copy of them is cleared while the draft is on it, so the look isn't applied twice.
    It isn't offered on a refined stock or a LUT.
- **The draft** is a `StockVersion` registered on this Mac only, never written until saved.
  - While the Refinery is open, the photo's edit points at the draft, so the picture, zoom and
    scopes show it as they would any stock, and the photo shows at full Intensity.
  - Autosave waits. Undo steps through the draft's changes, no further back than its first,
    and not while Save is writing. A change still waiting when the draft went on is written
    then; if that fails, it's written again when the draft comes off.
  - Cancel, or paging to another photo, puts the photo's edit back as it was. Paging on, the
    draft goes on the next photo, so it can be checked on several.
  - A paste onto the open photo goes onto its edit as saved, then the draft goes back on.
- **The panel** replaces Auto and the tool tabs until Save or Cancel:
  - A name field, then the base stock (a menu of built-in stocks) and its Intensity.
  - Four pages: Editor (ranges), Balance (the four wheels and Density), Curves and Warp. Curves
    and Warp are the prototype's pages, recovered from 5e8c0d4. Each page has its own Reset.
  - Curves has two rows of chips: Tone (Luma, Red, Green, Blue), then the six colour curves. All
    are drawn in the same wide box, flat through the middle. While a point is dragged, a tone
    curve reads "In 50 · out 58".
  - A range's Uniformity, Skin's included, is offered in the Refinery.
  - The page's colour wheel shows the photo's colours as the stock's editor gets them: the base
    stock with the draft's wheels, without the photo's colour tools.
  - Show Range runs the draft's ranges on that picture.
  - That picture includes the draft's tone curves, except while a tone curve is shown: then the
    line under the pointer, and a point added from the photo, sit at the value the curve reads.
- **Save:**
  - A new stock: `createRefinedStock(id:)` with the draft's id, so the saved version is the
    draft's (`testSavingADraftKeepsItsVersion`).
  - A changed stock: `saveRefinedStock`, plus a rename if the name changed.
  - The photo stays on the saved version (the one written, even if the draft changed during the
    save) as one undo step from its edit before the Refinery,
    at its own Intensity if it was already on that stock.
  - For a changed stock, the update prompt follows: "Update 12 photos and 2 presets to the new
    <name>?" with Update or Leave Them (`onOlderVersions`, `updateToLatestVersion`). Undo Update
    shows under the stock grid until it's used or the next update.
- **The stock grid** shows the library's refined stocks (`refinedStocks()`), with thumbnails,
  after the built-in stocks. A photo on an older version shows the card chosen, and its caption
  says so. The right-click menu has Edit in Refinery, Rename… and Delete…; Delete leaves photos
  and presets on the stock as they are.
- **Fixed Dec 16, 2026 (were not built):**
  - A refined stock another device makes, changes or deletes reaches the stock grid with the
    sync that brings it (`LibrarySession.refinedStocksRevision`), not only when the Stock tool
    is next shown or a photo opens. The iPhone's stock grid does the same.
  - Duplicate as Variant (⌘D) with the Refinery open takes the draft off, saves and copies the
    edit as it was, then puts the draft on the copy (as on the next photo). Save Colour as
    Stock's photo becomes the copy, so the copy's own colour is cleared under the draft.
- **Checked:**
  - A code review (Dec 15) found six faults in this milestone, all fixed: the tone-curve
    dropper, Save during undo, undo at the history's 200-step limit, Luma below black, the
    stock's place before the photo's Saturation, and a failed write before the draft.
  - Kit tests: `RefinedStockTests` (20, including the wheels' format and render, the tone
    curves, and the draft's id), `ColorStudioTests`, `ColorToolsTests`, `StockTests`, `EditTransferTests`,
    `EditorTests`, `EditSettingsTests`, `LibraryPresetTests`, `PasteTests`,
    `KernelLibraryTests`, `LightsmithLibraryTests` and `ColorStudioProbeTests` pass.
  - The Mac and iOS apps build.
  - The panel itself hasn't been used on screen.

## Milestone 3: the Color tool (Dec 15, 2026)

- **Whole frame's mixer gone** (`EditSettings`; version 30's note):
  - `mixer` is no longer read or saved. The renderer passes no mixer to `ColorTools`, which
    still draws the wheels, and masks' Mixer and Wheels.
  - The Mac Color tool's "Mixer (this edit's…)" section is gone.
  - The iPhone's Color tool lost its Mixer page: Basic and Wheels remain. Ranges come to the
    phone in milestone 5, so until then the phone has no per-colour control for the whole
    frame.
  - Copy and paste no longer lists "Color Mixer".
- **Curves and Warp out of the photo's edit:**
  - A photo's `studio` never holds curves or the warp mesh: `EditSettings.colorStudio` keeps
    only `ColorStudio.forPhoto` (ranges, Density and Offset) whenever it's set, so an edit
    from the prototype opens without them.
  - A refined stock's `StockVersion.studio` keeps all of them.
  - The Mac Color tool's pages are Basic, Editor, Balance. The prototype's Curves and Warp
    pages (and the dropper's curve point) are deleted; the Refinery can take them back from
    commit 5e8c0d4 (`ColorStudioPanel.swift`).
- **What the stock also adjusts:**
  - On a refined stock, the Mac Color tool says, under its page chips, what the stock also
    adjusts: "<name> also adjusts colour (3 ranges, curves, …). This page's settings go on
    top." (`ColorStudio.parts`).
  - Edit in Refinery: built in milestone 4 (below the note).
  - Picker cards: the Mac's came in milestone 4; the iPhone's come in milestone 5.
- **Measured:** nothing: with the mixer dropped there's no conversion to measure.

## Milestone 2: the engine on RAFs (Dec 15, 2026, in progress)

`ColorStudioProbeTests` (prints; LIGHTSMITH_STUDIO_SHEET writes crops and an index.html). The
photos are the 35 RAFs at the top of `samples/`, picked by name from LIGHTSMITH_RAF_DIR, which
also found copies of 5 in its subfolders: 40 renders. Each is rendered at half size, unedited
(Standard, film start), and then with each test edit.

- **Banding** is measured on neighbouring pixel pairs that are smooth before the edit (Oklab
  distance under 0.003). A pair counts as a step when the edit takes it over 0.006 and over
  three times what it was. The count is per mille of smooth pairs. The sheet shows the 192 px
  around each render's worst 64 px block.
- **Two kernel changes came out of it.** The colorStudio library is now `a6a9583df8cfca62`;
  no other kernel was relinked, and the rest are byte-identical to `main`.
  - *Lightness in near-greys.* A range's Lightness and Lightness Uniformity used to fade out
    over chroma 0–0.03, as the range's weight does; they now fade over 0–0.06, as the curves'
    lightness already did.
    - Why: in near-greys a pixel's hue is mostly noise, so lightness that followed it blotched
      grey bokeh (DSCF5795).
    - Every colour at Light +1 stop: median 26.5 ‰ → 13.6 ‰, worst 79.5 ‰ → 40.4 ‰. What's
      left in the crops is the brightening itself, not blotches.
  - *Lightness Uniformity's reach.* It used to pull every colour in the range to the picked
    lightness. It now pulls fully within 0.1 (Oklab L) of it and not at all beyond 0.25.
    - Why: Skin at Lightness Uniformity 100 lifted a dark brown table (L about 0.3) to skin
      lightness in blotches (DSCF4289).
    - Skin Lightness Uniformity 100: worst 62.8 ‰ (DSCF4289) → 1.3 ‰, 67.8 ‰ (DSCF6311) →
      11.9 ‰.
    - At 100 a face's lightness is still flattened hard, teeth with it (DSCF6311).
- **After both changes**, banding per mille, median / worst of 40 renders:

  | Edit | Median ‰ | Worst ‰ |
  |---|---|---|
  | Blue Sat +50, Light −50 | 0.23 | 1.55 |
  | Blue Hue +60° (measured before Hue became ±30°) | 0.19 | 1.41 |
  | Skin Hue +20°, Uniformity 100 | 1.80 | 13.27 |
  | Skin Uniformity 100: hue only | 0.02 | 0.63 |
  | Skin Uniformity 100: saturation only | 0.38 | 2.53 |
  | Skin Uniformity 100: lightness only | 1.12 | 11.85 |
  | Every colour Sat +100 | 2.19 | 8.78 |
  | Every colour Light +1 stop | 13.59 | 40.43 |
  | Density +100 | 0.00 | 0.02 |
  | Sat vs Sat ×2 at low chroma | 0.07 | 5.01 |
  | Warp: blues to teal | 0.00 | 0.08 |

  - The test JPEG's banded Blue sky (Measured, above) wasn't found on the RAFs. On DSCF4307,
    the worst Blue render before the changes (4.4 ‰), the crop shows the pale blue boards
    darkening smoothly.
- **Gamut and headroom**, across the 40 renders:
  - *Pushed outside sRGB*: pixels inside it before the edit, outside after (a channel under 0,
    or over 1 while another is under 1), per mille of the frame.
    - Every colour Sat +100: median 13.9, worst 382.
    - Sat vs Sat ×2: median 9.4, worst 381.
    - Every colour Light +1 stop: median 55.5, worst 585.
    - The single-range edits: median 0. Their worst: 110 (Blue Sat +50, Light −50) and 108
      (Density +100).
  - *Headroom*: of the pixels over white before (a channel over 1), the share still over it
    after. The median is 95–100 % for every edit.
    - Where an edit darkens a colour, the share falls as low as 0 % (Blue Light −50 on a
      bright sky; Skin Lightness Uniformity), because those pixels are pulled down.
  - *Ranges stack where they overlap.* With every preset colour at Light +1 stop, the
    brightest pixel goes ×2.41 (median; worst ×3.56), against ×2 for one stop. Neighbouring
    presets' falloffs overlap and their Lightness adds.
- **Render cost** on DSCF1168 (4896 × 3264, Auto on Gold 200 with masks; `RenderCostProbeTests`'
  photo). Median of 3, ms:

  | Edit | Whole frame, exact | Whole frame, interactive | Zoomed area (1250 × 1443), exact | Zoomed area, interactive |
  |---|---|---|---|---|
  | None | 564 | 347 | 129 | 74 |
  | One range | 601 | 401 | 112 | 81 |
  | Heaviest (8 ranges, every curve, warp, Density, Offset) | 651 | 442 | 119 | 87 |
  | Refined stock + heaviest photo edit | 645 | 453 | 105 | 81 |
  | None, again | 567 | 345 | 129 | 76 |

  - Exact renders of the zoomed area came out faster with the editor than without, on two
    runs; not explained.
  - The iPhone isn't measured yet.
- **Not done:**
  - The comparison with Capture One, dropped for now. The scales got defaults instead
    (Scales, above).
  - The iPhone's render times.

## How stocks work today

- Built-in stocks come from `StockLibrary`; an edit naming one the app doesn't have is treated
  as coming from a newer app and opens view-only (`EditSettings.isFromNewerApp`).
- Imported `.cube` looks (`CustomLooks`) are copied into the device's Application Support
  (`Looks/`, named by content hash). An edit stores only the look's id and name
  (`CustomLookRef`); on a device without the table, it isn't found.
- Intensity (`stockAmount`) mixes the stock with Standard.
- The colour editor runs after the stock, on finished (display-referred) values.

## Open questions

1. ~~Linked or copied~~ and 2. ~~where a refined stock lives~~: decided (Stock versions, above),
   with the two left within them on Dec 15.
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
3. **Color tool.** Curves and Warp out; Basic, Editor and Balance stay; the old mixer dropped
   (built Dec 15, above).
4. **Refinery v1 (Mac).** Its own tool; a base stock and every page; saved as a stock in the
   stock grid with Intensity; Save Colour as Stock (built Dec 15, above).
5. **iPhone.** Refined stocks in the stock grid; the Color tool's wheels (Offset, sliders)
   and ranges (a dropper, then Select and Adjust); render times on the phone (built Dec 15, above;
   render times not measured).
6. **Later:** the Refinery's reference strip; the new colour tools in masks; the follow-ups
   below.

## Milestone 6 (owner, Dec 16, 2026)

- **Film tone controls come first** (the follow-up below), ahead of the colour tools in masks
  and the reference strip.
- **Masks' old Mixer is dropped, not converted**, when masks get the new colour tools (as the
  whole frame's was on Dec 15; replaces question 7's "converted then"). An edit with one opens
  without it.
- **Masks keep the Shadows, Midtones and Highlights wheels and gain Offset**, with the sliders:
  the same wheels page as the whole frame's Color tool.
- **Moved to docs/PORTRAIT-PLAN.md (owner, Dec 17).** The colour tools in masks are built
  there (its milestone 2), as Ranges and Wheels tabs at the bottom of every mask, after one
  slider set shared by every mask. The People mask's person and skin move to a new Portrait
  tool.

### Film tone: what's built (Dec 16, 2026)

- **Decided (owner, Dec 16):** split by job; a Tone page of its own in the Refinery; Fade and
  White point keep colour (luma only).
- **Format** (`FilmTone`, `StockVersion.film`): Contrast −1…1, Pivot −2…2 stops from mid-grey,
  Toe and Shoulder −1…1, Fade and White point 0…1. A pivot is kept while Contrast is 0. A version with film tone is format 3 (an app
  from before opens edits on it read-only); one without is written as format 1 or 2, so its id
  doesn't change. Values out of range are brought in.
- **Render:**
  - Contrast turns the base stock's log codes about the pivot, before the table, in one affine
    step with the photo's Contrast (`FilmStock.codeStep`); on Standard's codes too when the
    base's Intensity mixes them. Faded by the photo's Intensity.
  - Toe, Shoulder, Fade and White point are folded into the tone curves' Luma column ahead of
    the Luma curve (`ToneCurves.table(film:)`): no new pass. Toe and Shoulder move a tone by up
    to 0.08 (sRGB-encoded, at 0.2 and 0.8); Fade lifts black to 0.15; White point brings white
    to 0.85. The curve never turns back on itself. Above white, the shift at white.
- **Mac:** the Refinery's Tone page (Contrast, Pivot; a sketch of the ends, Toe, Shoulder, Fade,
  White Point), between Balance and Curves, with its Reset and dot.
- **Checked:** `FilmToneTests` (5), `RefinedStockTests`, `StockTests`, `EditorTests`,
  `FilmLightTests`, `ColorStudioTests` and `EditSettingsTests` pass; the Mac and iOS apps build.
- **Not done:** used on screen; the reach of each slider is a first guess, not tuned on photos.

### A stock's own effects: what's built (Dec 16, 2026)

- **Decided (owner, Dec 16):** starting values, as a built-in stock's (picking the stock sets
  the photo's Grain, Grain Size and Halation; each photo can change them); grain, its size and
  halation only (vignette stays 0); the Refinery's pages become icon tabs like the tools', with
  the base stock moved to a page together with the effects.
- **Format:** `StockVersion.effects` (`FilmEffects`, shared with built-in stocks' headers, each
  0…1 and brought into range as read); nil is the base's. A version with them is format 3.
  `StockVersion.startingEffects` (its own, else the base's) is what `StockChoice.applied` starts a
  photo on (`EditSettings.startEffects`); the Refinery puts its draft on the photo through
  `StockChoice.applied` too.
- **Mac:** the Refinery's pages are a row of icon tabs under its header (`IconTab`, shared with
  the tools' row; ⌘1–⌘6 while it's open), each page's Reset by its name. The Stock page has the
  base stock, its Intensity, and Starting Effects (Halation, Grain, Grain Size; the base's until
  changed, Reset goes back to them). While the Refinery is open the photo shows the draft's
  effects, as picking it would (a photo already on the version opened keeps its own until the
  draft's starting effects change); a colour or tone change never resets them. Save keeps them on
  the photo, Cancel puts the photo's own back.
- **Checked:** `StockEffectsTests` (2) and the stock tests pass; the Mac and iOS apps build.
- **Not done:** used on screen.

## Follow-ups (owner, Dec 15, 2026)

Picked from a list of what LUT tools (Capture One, Resolve, 3D LUT Creator, Lattice) offer
beyond the Refinery. Film tone and a stock's own effects are built (Dec 16, above); the rest
aren't scheduled.

- **Film tone: shadow and highlight rendering.** Controls for how a stock draws its tones, which
  curves make fiddly: contrast about a pivot, the toe (shadow roll-off), the shoulder
  (highlight roll-off), fade (lifted blacks) and the white point.
- **Comparing versions.** Switch back and forth between the draft and the stock's previous
  version, or the draft and its base stock.
- **Before and after for one tool** (Capture One's per-tool before/after). An idea to look at:
  a hotkey that turns the most recently used tool off and on.
- **A colour-checker chart to judge against.** A reference chart shown through the stock, to
  see how it treats known colours and greys. (Calibrating to a photographed chart stays a
  separate feature, as decided under "Where it runs".)
- **A stock's own film effects.** A refined stock sets its own grain, halation and other
  effects, where now it takes its base's (`FilmStock.Header.effects`, through `StockChoice`).

Also on the list, not picked:
- `.cube` export, and an imported LUT as a base.
- Saturation and Vibrance held in the stock.
- An RGB channel mixer, with a monochrome mode.
- Test charts (grey ramp, hue and saturation sweeps), and overlays for clipping, out-of-gamut
  and banding.
- Matching a reference photo.
- Strength sliders per page.
- Descriptions, favourites or folders in the stock grid, and a version history.

## Known gaps in the prototype

- No range rename or reorder; slices are symmetric; a hue curve's point can't be dragged across
  0°; no pinned warp nodes.
- Not checked on screen by its author; no VoiceOver or keyboard control; undo steps per drag
  not checked.
- No tests that version-29 edits open unchanged and no check of the kernel on an iPhone. Real
  photos and the Mac's render times: milestone 2, above.
