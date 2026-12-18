# Masks

Written Dec 6, 2026. A revamp of masks: masks become **first-class items saved with the
photo**, measured once from a fixed **reference decode**, refined with editable steps,
and rendered **the same in the editor and in export**. Models supply **starting values that
persist** with an edit; they are not re-run behind its back.

Read `docs/AUTO-PLAN.md` (Auto writes mask values) and `docs/LIBRARY-FORMAT-PLAN.md`
(variants, sync, export) first.

## Status

P0 done Dec 6: baseline timings on the Mac and the phone ("Baseline (P0)", under Rendering
performance). M1 done Dec 6: the reference decode, masks keyed on it, 8-bit masks, sizes
measured ("M1 results", under Storage and sync). M2 built Dec 6: auto masks saved with the
keeper, synced, loaded by the editors and export; Regenerate ("M2 results", under Storage and
sync). M3 built Dec 6: mask layers in the edit, per-mask versions and Regenerate, the Masks tool
as layers on both apps ("M3 results", under Data model). M4a built Dec 6: scene masks baked over
the reference decode and saved; every render lays baked masks ("M4a results", under Rendering;
timings under "After M4a"). M4b planned Dec 7: three kinds of mask, things (learned matting)
and bright areas (Edge blend) matted once per photo at half size, regions as baked; cheap live steps ("M4b: refinements", under
Rendering). M4b1 built Dec 7: Sky and Windows matted at half size, Choke and Feather ("M4b1
results", under Rendering). M4b2 built Dec 7: the Subject matted by MEMatte on the GPU, Person
from Subject ("M4b2 results", under Rendering). M4bM built Dec 7: one gate for every model call
("M4bM results", under Rendering). M5 started Dec 8: three tools, a mask as a list of selections, auto ones the photo's and the rest the mask's, Mac first; smart
select spike ("M5: masks added by hand" and "Smart select spike", under Rendering). Steps 1 (masks of
selections), 2 (gradients, Mac), 3 (brush, Mac) and 4 (smart select, Mac) built Dec 8 ("M5 step 1
results", "M5 step 2 results", "M5 step 3 results", "M5 step 4 results", "M5 step 4 rework").

## Why

How it works today:

- Masks are **measured again at every render that has none in hand**. The editor measures them
  when a photo opens (`PhotoReading.masks`). Library export measures them again for every
  photo whose recipe uses them (`RecipeRender.prepare`). Nothing is kept on disk.
- Masks depend on the edit. They're measured from a decode at the edit's `baseExposure`, and
  `EditRenderer` throws away masks measured at another one (`EditRenderer.swift`, around
  line 814). `MeasurementKey` keys measurements on exposure, white balance and noise.
- The regions are fixed. `MaskRegion` (sky … skin) and `MaskTarget` group them, and
  `EditSettings` holds one `MaskAdjustments` per region. There is no way to draw, combine or
  refine a mask.
- Nothing promises that export shows the editor's mask. Export measures again, at the
  recipe's base exposure, and a new model or iOS release can change the result.

The goals (owner):

1. Masks are first-class items. Drawn masks come later, on the Mac at least.
2. Richer refinement: edge-aware, by luminance, by colour, and so on.
3. **Masks persist.** An auto mask, once made, stays the same for that photo until the user
   regenerates it. It is a starting point. Masks don't depend on exposure: they're measured
   from a basic metered picture.
4. Export renders exactly the mask the editor showed.
5. The photo's attributes are saved in its metadata, including lighting conditions and the
   auto masks found.
6. In general, models calculate starting values that persist with the edit.

## Decisions

| Topic | Decision |
| --- | --- |
| What masks are measured from | One **reference decode** per photo (below). It is fixed for the photo and independent of the edit's sliders. Masks, attributes and refinements all read it. |
| Reference exposure | **The photo's base exposure, no correction** (owner, Dec 6; R1): the stock constant plus the DR stops (`Source.filmBaseExposure`), which masks are measured at today. It depends only on the photo, so it's fixed per photo. A metered correction was tried and dropped: on the darkest samples it found nothing more and lost a face (results under "The reference decode"). |
| Ownership | **Auto masks belong to the photo (keeper)**: one set shared by every variant. **Drawn masks and all refinements belong to the edit (variant).** A variant refers to auto masks by id. |
| Persistence | An auto mask is stored once, with the model version that made it. A new model or iOS version **never** replaces it. Only **Regenerate** (per mask or all) does, and it writes a new mask version. **Regenerate applies to every variant** (owner, Dec 6; R6): each variant's layers on that mask move to the new version and their baked masks are resolved again. The old version is kept only while an undo step uses it. |
| What refinements read | The **reference decode**, not the current render, when they're resolved (owner confirmed, Dec 6; R3). A luminance range keeps selecting the same pixels when Exposure moves. This is what keeps export identical to the editor. A range's controls show the reference picture's scale. |
| Exactness | A mask is **source pixels + a list of refinement steps** (what the user edits) **+ the baked result** (what renders). Each step is a deterministic function of (mask, reference decode). When a mask's steps change, the editor resolves them once and saves the result as a **baked mask**. Everything that renders (the editor's preview, zoomed view, variant previews, export, other devices) loads the baked mask: the same pixels, never recomputed. |
| Baked masks | Saved per variant at the reference size, content-addressed like auto masks. A layer with no refinements and no drawing needs none: its auto mask is already the baked mask. **Brush strokes bake** into the layer's pixels (nobody edits a stroke parametrically); gradients and the other steps stay as parameters, and the baked mask is rebuilt from them. |
| Resolution | Stored and baked at the reference size (1500 px long edge, as `EditAnalysis.decodeLongEdge` now). Larger outputs upsample the baked mask the same way in the zoomed editor and in export: **guided by the picture being rendered** when the original is there, bilinear when it isn't (a preview-only device renders at preview size anyway). Matted masks (things and bright areas: Subject, Person, Sky, Windows) are stored at **half the long edge** and enlarged plainly (M4b). |
| Storage | **8-bit grayscale, cropped to its bounding box plus a soft margin, compressed as PNG** (owner, Dec 6: lossless by definition; HEIF measured about 25 % smaller), with the box in reference-decode coordinates. Scene maps stay at their 96×64 grid. Face parts are stored as their 512 px crops and transform, before flattening. |
| Derived masks | **Not stored.** Background = inverse of Subject, as now (`EditRenderer.swift:499`). Any mask that's a combination of others (invert, intersect, subtract) is stored as the combination. |
| Sync | Mask files are **content-addressed** (named by their hash), written once and never changed. Records refer to the hash, so two devices measuring the same photo can't produce conflicting files, only duplicate ones. |
| Attributes | Per photo, measured once from the reference decode: lighting, scene classes, faces, the auto masks found and their coverage. This is `MeasurementSnapshot` made persistent and re-keyed to the reference decode. |
| Starting values | Auto and the model-driven defaults write **plain settings** into the edit, as Auto already does (`docs/AUTO-PLAN.md`). An edit never changes because a model changed. Re-running Auto is the user's choice. |

## The reference decode

- Built from the RAW with **as-shot white balance**, the **default noise reduction**, no user
  sliders, and the photo's base exposure (R1). Size: 1500 px long edge. This is the decode
  `PhotoReading` makes today when the edit's base exposure is the photo's.
- It has its own version, `ReferenceDecode.version`. Bump it only when the decode itself
  changes. A bump doesn't touch masks already stored: they keep the version they were made
  from and render exactly as saved (baked). Old versions' code isn't kept (owner, Dec 6; R1):
  when the user next edits a refinement on such a mask, it resolves against the current
  decode, so that mask may shift slightly then. Regenerate is offered, never forced.
- Not stored. It's rebuilt from the RAW when needed (about a second's decode, unmeasured),
  so storage only pays for masks and attributes. A photo with no original on this device
  shows its stored masks, but refinements that read the reference decode can't be
  re-resolved without it (R5).

### Spike: does a dark decode give worse masks? (Dec 6)

`ReferenceExposureProbeTests`: the whole frame's log-average luminance (geometric mean of
linear Rec.709 Y, 256 px decode at the reading's settings) of the 41 samples at their base
exposure, in stops from 0.18: median −1.30, middle half −2.03 to −0.36, range −7.13 (DSCF2099)
to +1.16 (DSCF0267). With the camera's exposure compensation (EXIF) undone: median −0.88,
middle half −1.47 to −0.15; 18 of the 41 record compensation (−1 to +0.67).

`ReferenceMasksProbeTests` (contact sheet `build/reference-masks/index.html`): the 7 samples
more than 1 stop below that median, measured by every model at the base exposure, brightened by
the excess beyond the band, and brightened to the median (each capped at +3 EV).

| Photo | Log-average | Lift | Result |
| --- | --- | --- | --- |
| DSCF2063 | −2.62 | +0.32, +1.32 | No faces at any; coverage unchanged |
| DSCF3339 | −2.56 | +0.26, +1.26 | 1 face at each; skin 4 % → 6 % at +1.26; rest unchanged |
| DSCF3641 | −2.37 | +0.07, +1.07 | 1 face at each; coverage within 1 point |
| DSCF4840 | −3.22 | +0.92, +1.92 | 2 faces, 2, then **1** (the toddler's lost at +1.92); coverage within 2 points |
| DSCF3478 | −3.98 | +1.68, +2.68 | 2 faces at each; person 37 % → 35 % |
| DSCF2120 | −5.47 | +3 | 2 faces at each; coverage within 1 point |
| DSCF2099 | −7.13 | +3 | No faces; the view through the tunnel blown, and called the subject (11 %, none at base); light class dusk 0.53 → indoor 0.42 |

The scene model's coverage was the same at every lift on every photo.

## Data model

Sketch. Names aren't final.

```swift
/// Per photo (keeper), synced as a record next to the item.
struct PhotoMeasurements: Codable {
    var reference: ReferenceDecode.Key   // decode version, base exposure, size
    var attributes: PhotoAttributes      // lighting, scene classes, faces, coverage, …
    var autoMasks: [AutoMask]            // the current version of each; an old one while undo uses it
}

struct AutoMask: Codable, Identifiable {
    var id: UUID
    var kind: AutoMaskKind               // subject, person, skin, sky, …, facePart(face, part)
    var version: Int                     // 1, then +1 per Regenerate
    var made: MaskProvenance             // model fingerprint, system, date
    var pixels: MaskPixels               // content hash, box in reference coords, size
}

/// Per variant, in EditSettings.
struct MaskLayer: Codable, Identifiable {
    var id: UUID
    var name: String?
    var source: MaskSource               // .auto(id, version) | .drawn(DrawnMask) | .combined(op, [ids]); a selected thing is a photo mask, so .auto (M5)
    var refinements: Refinements
    var inverted: Bool
    var adjustments: EditSettings.MaskAdjustments   // as now
}

/// Fixed order, one slot each (M4b): additive steps, then subtractive ones. Over the photo's
/// matted mask for things and bright areas (Subject, Person, Sky, Windows), its baked mask for
/// regions.
struct Refinements: Codable {
    var choke: Double?                                // grow or shrink, px at the reference size
    var feather: Double?                              // radius
    var luminance: (range: ClosedRange<Double>, softness: Double)?
    var colour: (hue: Double, width: Double, softness: Double)?
    // brush strokes: M5
}
```

`EditSettings.masks: [MaskLayer]` replaces the per-`MaskRegion` `MaskAdjustments`. It's an
edit-version bump: 16 → 17 or later, whatever's current when this lands.

### M3 results (Dec 6)

- **Layers.** `EditSettings.layers: [MaskLayer]` (`Editor/MaskLayer.swift`, now `Mask.swift`): id, the auto mask
  (`AutoMaskRef`: kind, version), an optional name, inverted, and the `MaskAdjustments` as
  before. They render in list order. Edit version 17; only edits with layers save as 17. The
  per-region fields are gone; `settings[region]` reads and writes the first layer that behaves
  as that region and doesn't invert its mask (Auto and older code use it), so Auto's Sky never
  lands on an inverted Sky. Setting a region back to no change keeps its layer, with nothing
  to render. People's person and skin keep only their old sliders.
- **Differs from the sketch above:** no `refinements` yet (M4), and only auto masks as a source
  (no drawn or combined, M5). A layer's `version` is optional: nil means the photo's current
  version. Only an editor pins a number, on the edits it keeps for undo across a Regenerate.
  So Auto, old edits and new layers always follow the latest mask, and R6 holds without
  rewriting every variant. People is two layers, the person then its skin, shown as one item
  with Face Enhance. Face Enhance stays whole-edit fields.
- **Migration:** an edit from 16 or earlier gets one layer per region in use, in the old
  render order, on the current masks. Background becomes Subject, inverted. People gets both
  layers when either is in use, or when Face Enhance is (its sliders are People's). Region
  layers have a fixed id per region, so an old edit decodes to equal settings every time and
  its previews don't change from decoding alone. A layer whose kind this app doesn't know (a
  newer app's) is skipped, and the edit opens as a newer app's, read-only, even saved as 17
  (`hasUnreadableLayers`).
- **The one resolver:** `EditRenderer.MaskResolver.mask(layer)` gives a layer's mask: the
  auto mask, inverted if set. It is used by the render, Show Mask (`MaskOverlay`) and export.
  An inverted mask other than the Subject has no measured tones, so its Contrast pivots at
  the default mid-tone (0.45). Its coverage is 1 − the mask's.
- **Editor and export pixel-equal:** both now hold their masks the same way. Export
  (`EditRenderer.render(_:decoded:…)`) holds them at 8 bits over its own decode (`HeldMaps`),
  as the editor does. Before this, the same edit from the same decode differed in up to 0.3 %
  of bytes per mask, by up to 5 levels (export blended float masks). On DSCF0765 at 1000×1500,
  a layered edit renders 0 differing bytes in the editor and export from the same decode:
  inverted Subject, two Sky layers, an inverted Sky with Texture, People, Face Enhance
  (`MaskLayerTests.testEditorAndExportRenderLayersAlike`). Rendered alone, Sky Warmth differed
  in 23 bytes by up to 2 and Face Enhance in 3 bytes by 1. Separate from masks: the editor
  renders from its held decode (`AutoAdjust.Scene.held`) and export decodes again. Those differ
  in 177,873 of 6,000,000 bytes, by up to 8, with or without masks (measured on the same
  layered edit). A full-size export now holds each mask it uses at 1 byte per pixel (about
  26 MB per mask on a 26 MP frame).
- **Export memory, Mac (`ExportMemoryProbeTests`, DSCF0765 at full size, 3264×4896, 16 MP):**
  one Sky layer holds 2 maps, 30 MB (each 15.2 MB, 8-bit). A heavy edit (8 layers: People with
  Face Enhance, Subject, Background, three Sky layers, greenery with Highlights) holds 8 maps,
  137 MB: seven 8-bit at 15.2 MB and one half float at 30.5 MB. `createCGImage` renders only
  when its pixels are read, so the probe reads them. Core Image keeps the memory of its first
  full-size render as a pool (not given back after `clearCaches`; the same render again reuses
  it), so each path runs in its own process, the light edit first, then the heavy. Peak
  footprint over the start of each edit, two runs each: light, direct (masks blended straight,
  as before M3) 3,710 and 3,705 MB, held 4,079 and 4,054 MB; heavy after it, direct 835 and
  833 MB, held 1,214 and 1,207 MB. Rendering the plain decode to pixels alone took 608 MB (to
  a CGImage) and 545 MB (to an 8-bit bitmap) over the start.
- **Export memory, iPhone 16 (Dec 6, owner):** a library export of DSCF0659 (7 layers in use)
  as full-size JPEG, once each way (`EditRenderer.holdsExportMasks`, the editor's ⋯ menu
  "Export Holds Masks", removed after; `MemoryMeter` in `render.log`, kept). Held: footprint 253 → peak 1,054 MB
  (+802 MB), least left before the system would end the app 2,322 MB, 5.6 s. Direct: 285 →
  1,159 MB (+874 MB), least left 2,217 MB, 6.2 s.
- **Per-mask versions:** `PhotoMeasurements.versions` (by group: "people" for the person, skin
  and faces; "subject"; "scene.<group>"; absent means 1) and `earlier`: each group's version
  before its last Regenerate, with its values and mask files. One is kept per group, until that
  group is regenerated again. Records from M2 read with every group at 1.
  `masks(for: versions)` takes a group's earlier version when an edit names it, and otherwise
  the current one.
- **Regenerate per mask:** `LightsmithLibrary.regenerateMasks(of:groups:source:editing:)`
  measures only what the groups need (the scene model, the subject, faces). It fails without
  changing anything if the scene model fails on a scene group. Each regenerated group moves a
  version on; the rest are untouched. Other variants that pin a version of those groups go
  back to the current one. The editor pins its undo history (Mac: undo and redo; iPhone: Undo
  Changes and Undo Auto) to the versions before, then unpins the edit, as one undo step. Undo
  reloads the masks at the pinned versions, also when the undo comes while the masks are
  still loading; if they can't be read, the editor says so and keeps the masks in hand. The ⋯
  menu entry (iPhone) and Edit menu entry (Mac) are now Regenerate All Masks. Replaced files
  stay in the store.
- **Previews and masks:** a masked variant's preview is made again whenever the keeper's
  masks change, the first save included (the preview is shared under the masks' record). A
  background preview rendered while the masks changed isn't stored or shared; it stays due.
- **Masks tool (owner, Dec 6):** iPhone: a chip per item, then + listing the masks found. The
  selected item's ⋯ offers Rename, Invert and Duplicate (neither for People), Regenerate Mask
  and Delete. Mac: a Layers list with the name, coverage and an Invert button (none for People);
  + adds; a right-click offers Rename, Invert and Duplicate (not People), Regenerate Mask and
  Delete. (Dec 9, owner: Regenerate moved to each found part's menu in the Selection strip,
  "Regenerate Sky", since it re-measures that part's group for the whole photo; the ⋯ keeps it
  for People only, which has no parts.) Both:
  - **Order (owner, Dec 7):** items and + in one fixed order, not render order: People, Subject,
    Background, Sky, Windows, Mountains, Water, Greenery, Ground, then the rest; a duplicate
    after its original. Render order is as the layers were made and isn't shown; the Mac's drag
    to reorder is gone. (Dec 6 to 7 the items were in render order, which put People last.)
  - **Order again (owner, Dec 9):** items in render order, which is the order they were added;
    layers made through `settings[region]` (Auto, `addLayer`) go in at their place in the order
    above, among the layers after the last drawn one (a drawn mask added first stays first), so
    Auto's masks list in it. + (People too) adds after the rest. Edits saved before
    keep their layers' order; + offers its regions in the order above as before.
  - Reset clears the selected item's adjustments and keeps the layer. Show Mask tints the
    selected item through the resolver. New layers from + render on top (after the rest).
- **Tests:** `MaskLayerTests`: migration and re-decoding, saving as 17 only with layers, a
  newer app's layer skipped, regions adding and removing layers, titles, items grouping and
  moving People, an inverted layer acting outside its mask (equal to the old Background), two
  layers on one mask, and editor against export on DSCF0765. `PhotoMeasurementsTests`:
  regenerating one group keeps the one before, an edit naming it renders it, a third
  Regenerate drops version 1; Regenerate moves other variants to the new mask but not the one
  being edited. Full kit suite: 535 tests, 24 skipped, 4 failing. All 4 fail the same way on
  13a4f6b, before M3: `AutoSheetTests.testAutoOnTheSamples` (Auto exposure error 0.6113
  against the owner's 0.6108), `RegionTests.testRecipeAgainstTheOwner` (error 49.7 against a
  limit of 45.7, on 1 edit), `FilmPathProbeTests.testStartingExposureMatchesCameraJPEG` and
  `FullResolutionCacheTests.testSharesOneRenderAndKeepsIt` (a 3264 px image where it wants
  over 4000). Not yet run on a device.

## Rendering

Two paths: **resolving** (editing a mask) and **rendering** (everything else).

```
resolve(layer) =                       // only when a layer's source or steps change
    source pixels (auto mask; or the layer's baked strokes; or the combination)
    → for things and bright areas, the matted mask at half size (M4b)
    → choke, feather, luminance, colour, reading the reference decode, at the reference size
    → invert if set
    → save as the layer's baked mask (hash in the layer)

render(layer, at outputSize) =         // preview, zoom, variant previews, export
    baked mask → upsample to outputSize (guided by the picture being rendered)
```

- While a refinement slider is dragged, the editor resolves live on the held reference decode
  (in memory, no disk) and bakes once when the drag ends, as edits are saved now.
- `EditRenderer.finish` takes baked masks instead of `EditMasks`. `HeldMaps` keeps holding
  the flattened maps for the preview, keyed by the baked mask's hash.
- Export (`RecipeRender`) loads the baked masks and upsamples them at the export size. It
  **never measures or resolves**, unless the photo has no measurements yet (an old edit, or
  one never opened since this landed). Then it measures and bakes once and saves the result,
  as the editor would.
- The mask overlay (`MaskTarget` colours) shows the baked mask, so what you see is what's
  exported.

### M4a results (Dec 6)

M4 is split: M4a baked masks and Performance 1 and 2 (this), M4b refinements, M4c combinations.

- **What's baked** (`Editor/BakedMasks.swift`): person, skin, subject and the face parts are
  measured at the reference size already, so they are their own baked masks. Each found scene
  group (`SceneMask.has`) is baked when the masks are measured (`PhotoReading.assembleMasks`,
  `EditMasks.baking`): its grid colour-fitted to the reference decode (`GuidedMask`), the windows'
  and sky's refining, at 1500 px, 8-bit (`EditMasks.baked`).
- **Differs from the plan above:** no per-variant baked masks yet (no refinements until M4b): the
  photo's own masks are the baked masks. The person is **not** baked into the scene masks: the
  render takes it out (one baked mask times another), so Regenerate of People leaves the scene's
  baked files as they are. Masks no longer follow the edit's white balance or noise reduction.
- **Saved:** files "baked.scene.<group>" in `PhotoMeasurements.masks`, beside the grids, in the
  scene group's version (Regenerate and `earlier` carry them). `PhotoMeasurements.baked` and
  `Ref.baked` say a record has them. DSCF0765: 5 baked in 0.02 s on the Mac, 137 KB as PNG.
- **Records from before M4a** (M2 and M3, made today): opening in the editor (`useSavedMasks`,
  `editorMasks`), export and background previews (`masks(of:original:)`; not while an editor
  holds preview renders) bake them over the reference decode when they're loaded; all but the
  opening save the record again with the baked files added: the same masks, generation and
  versions, only over the record read. Of two records of the same measurement (generation, made,
  device) every device keeps the baked one (`Ref.preferred`); otherwise the rule is as before.
  After a Regenerate, `baked` says whether every found scene group has its file. An earlier version kept for undo isn't baked: it's fitted at each render, as
  before M4a.
- **Rendering:** `MaskResolver` lays a baked mask as it is when the picture is the reference size
  (the iPhone's 1500 px preview: no upsample, no guide), else upsamples it once along the
  picture's edges, held with the decode (`EditRenderer.heldMask`; Face Enhance's parts too). A
  drag frame that approximates the held decode (Exposure, white balance) now reads the masks held
  with it (`PhotoEngine`, `HeldMaps(readingFrom:)`): nothing is fitted or upsampled per frame. A
  mask not yet held is made for that frame only, never held, since it follows the approximated
  guide. Baked masks are cropped to the reference decode's extent.
- **Edge softness at full size** (`BakedEdgeProbeTests`, DSCF0765, 3264×4896; crops in
  `build/baked-edges/index.html`): each scene region fitted at full size (before M4a) against baked
  at 1500 and upsampled.

  | Region | Mean difference, levels | Over 8 levels | Over 32 | Largest | Soft edge (0.1–0.9), fitted → baked |
  | --- | --- | --- | --- | --- | --- |
  | Sky | 0.12 | 0.34 % | 0.04 % | 103 | 0.46 % → 0.54 % |
  | Greenery | 0.06 | 0.25 % | 0.01 % | 72 | 0.61 % → 0.65 % |
  | Water | 0.07 | 0.24 % | 0.01 % | 119 | 0.84 % → 0.88 % |
  | Buildings | 0.10 | 0.20 % | 0.01 % | 72 | 4.13 % → 4.14 % |
  | Ground | 0.01 | 0.01 % | 0.00 % | 31 | 0.96 % → 0.96 % |

  Where they differ most (the sky over a head and the treeline): the full-size fit follows single
  hair strands against the sky; the baked mask loses them and its treeline edge is softer. An edit
  with every region's Exposure (Sky −0.8, the rest +0.4) and Saturation +0.3, rendered at full size
  both ways: 0.167 % of bytes differ by more than 2 levels, by up to 32. Not yet accepted.
- **Tests:** `BakedMasksTests`: the bake is the fit at the reference size (within 1 level);
  masks laid as they are at that size; a render from baked masks fits none and upsamples each
  once above it, unbaked ones are fitted; drag frames at 2400 and 1500 px fit and upsample
  nothing, and hold nothing new; an older record is baked on opening (not saved) and by a
  background preview (saved), the same generation, preferred over the unbaked but never over
  another device's first measurement; regenerating every scene group bakes a record;
  DSCF0765's masks are baked for every found group and render the same from the saved files.
  Full kit suite: 548 tests, 24 skipped, the same 4 failing as before M3 (23 assertions). Both
  apps build. Not yet run on a device.
- **Sizes** (`MaskSizeProbeTests`, all 41 samples, as in M1): a baked scene mask is a median of
  46 KB as PNG (largest 212 KB; 132 masks). Per photo, every mask with the baked ones: a median of
  359 KB as PNG (M1, without them: 198 KB), largest 990 KB.

### M4b: refinements (plan, owner, Dec 7)

From the research in `docs/MASK-REFINEMENT-RESEARCH.md` (branch `claude/edge-blend`) and
Measurements 1–3 below. Agreed in chat on Dec 7.

**Three kinds of mask, one edge method each** (owner, Dec 7). The kind decides the edge; the
region, or how the mask was made, decides the kind.

| Kind | From the photo's auto masks | Added by hand | Edge |
| --- | --- | --- | --- |
| **Thing** | Subject, Person | A selected thing: tap, box or scribble on it; it joins the photo's masks (M5) | **Learned matting** |
| **Bright area** | Sky, Windows | Not for now | **Edge blend** |
| **Region** | Greenery, Buildings, Water, Ground, Animals, Skin | Brush and gradients (M5) | None |

- **Things and bright areas** are matted, stored at **half size** and enlarged plainly (bicubic
  or Lanczos, not along the picture's edges).
- **Regions** are as M4a: baked at 1500 px, no edge step, enlarged along the picture's edges.
  The auto ones are vague sections of the photo, not distinct things, so a fine edge doesn't
  help them; a drawn one has the edge the owner drew.

**Things and bright areas are matted once per photo, never per edit** (a selected thing is one of
the photo's masks, M5).

- Matting reads only the photo's auto masks and a **half-size decode** at the reference settings
  (half the long edge: 2448 px on the X-T1), so nothing in an edit can change it. It runs once
  per photo, the first time a layer on one needs it, and is saved next to the auto mask as a
  second file ("matted"). Every variant shares it, other devices fetch it like the auto masks,
  and Regenerate makes it again once per photo, not once per variant. No full-size decode.
- The method follows the kind; its details are internal, not settings:
  - Bright areas, Sky and Windows (edits blend in stops): **Edge blend**, as tuned in the
    research (colour, brighter inside; Sky: reach 0.006, depth 3, grows, shrink-only with snow; Windows: depth
    0.5, shrink only). It comes out of M4a's bake: the baked file is the model's map fitted to
    the reference decode (and `WindowMask`'s rule), the matted file is Edge blend's. The bake
    version goes up; M4a's records are baked again from their saved grids.
  - Subject: **learned matting** (MEMatte, ViT-S, real-world checkpoint; Measurement 3), over the
    whole half-size picture, with a trimap from the Subject mask: unsure within 3 % of the long
    edge inside the mask's edge and **1.5 % outside** it, sure beyond (owner agreed to a limit; 1.5 % proposed from this test, Dec 7). Reach
    tested 0.5–3 % on 4 photos: 3 % let the matte take a wooden floor as the person; 0.5 and 1 %
    left a hole in DSCF0003's hair; 1.5 % neither. Mac (M2 Max), whole picture at 2448:
    0.9–1.4 s at every reach in a clean run (slower runs earlier were the test script's memory).
    The model is **bundled with the app** (owner, Dec 7; about 117 MB as downloaded, about half
    at 16 bits). Licence not settled: the README says the code is MIT, the repo has no LICENSE
    file and the weights' terms aren't stated; set aside for now (owner).
  - Person: **the Subject's matte where the two overlap**, the Person mask as it is elsewhere
    (other people).
- **No Edges switch.** A thing's or bright area's layer always uses the matted mask, a region's
  never. **Old edits move to it too** (owner, Dec 7: the simplest; edits may change): a Sky or
  Windows layer from M4a, whose bake has Edge blend at 1500 px, renders from the half-size
  matted mask after M4b, so its edge gets sharper. Subject and Person layers move when their
  matted mask exists.
- **If learned matting is slow on the phone,** it becomes one per-photo step, **Refine edges**,
  that the owner starts or Auto runs. Until it has run, Subject (and Person) use their masks as
  they are; Sky and Windows are matted regardless (Edge blend is cheap).

**The steps after the mask are cheap and live.** Fixed order, one slot each (not a free list):
additive steps first, subtractive ones last, so a range trims what growing pulled in (grow
into the treeline, then "blue only" takes the trees back out).

```
once per photo:  half-size decode → matte the things → save at half size
per layer:       mask (matted for things and bright areas, baked for regions)
                   → Choke (grow or shrink) → Feather (radius)                  widen and soften
                   → Luminance range (low, high, softness) → Colour range (hue, width, softness)   multiply
                   → minus Person (at render, as M4a) → invert
render:          matted masks enlarged plainly; regions enlarged along the picture's edges
```

- The two ranges multiply the mask, so their order between them doesn't matter. They act over
  the whole region, not only its edge: "blue only" on a sky also takes out ropes and wires deep
  inside it. Each has its own softness, since Feather comes before them.
- They read the reference decode (R3) at 1500 px: the range is worked out there and multiplied
  into the mask at render, at the mask's own size (owner, Dec 7), so a matted mask keeps its
  half-size edge (a range is soft anyway). Applied live on every drag frame. When a slider is let go, the result is saved as the
  variant's baked mask, content-addressed by (photo's mask file, steps, reference version), so
  variants with the same steps share one file and an existing file skips the work. A layer with
  no steps uses the photo's file directly. Export and other devices never resolve.
- Regenerate (R6) makes the matted file once, then lays every variant's cheap steps over it again.

**To measure:**

1. Phone: MEMatte ViT-S converted to Core ML at a fixed half-size input; the half-size decode;
   Edge blend at half size; all of it for one photo, against the 30 s cap. This decides whether
   Refine edges is automatic or a step.
2. Person from Subject on group photos: the overlap rule where the subject is one of several
   people.
3. Whether Sky still needs `SkyRange.mode`'s light gate with brighter inside on (golden-hour,
   indoor and night photos with sky).

**Measurement 1, Dec 7** (`RefinementTimings`: each found region's mask as the renderer lays it,
refined over the 1500 px reference decode and read back at 8 bits; Sky by Edge blend with its
settings, the rest by gated matting `gmg:0.03:32:1e-3`. Mac: `RefinementTimingsTests`; phone:
the editor's ⋯ menu, Time Refinements, owner, render.log. One run each, ms):

| DSCF0765 (7 regions) | Mac14,5, first use | Mac, median of 5 | iPhone 16, first use | iPhone, median of 5 |
| --- | --- | --- | --- | --- |
| Sky, Edge blend | 94 | 6 | **4087** | 11 |
| Person, matting | 89 | 26 | **5599** | 50 |
| Subject, matting | 29 | 28 | 59 | 47 |
| Greenery, Buildings, Water, Ground, matting | 26–27 each | 27–28 | 52–57 each | 52–57 |
| All 7 in a row | 316 | | 9965 | |

The first region of each method pays for compiling its Metal kernels at run time
(`MetalKernels.colorKernels`, one compile per kernel): about 4–5.5 s each on the phone, under
0.1 s on the Mac. After that, a region costs about 50–60 ms on the phone, about twice the Mac.
Mac, other photos, all in a row: DSCF2828 229 ms (6 regions), DSCF1700 213 ms (3).

**Precompiled kernels (Dec 7):** every Core Image kernel is now compiled when the app is built,
one Metal library per kernel (`tools/build-kernels.sh`, `MetalKernels`). The same run on the
phone, DSCF0765, iPhone 16, after the photo opened in the editor:

| Run | Masks ready (reading, cold) | 7 regions in a row, first use | Per region after |
| --- | --- | --- | --- |
| Compiled at run time (above) | 3469 ms | 9965 ms | 47–57 ms; Sky 11 |
| Precompiled, first run after install | **9642 ms** | 439 ms (Sky 56, Person 134) | 49–58 ms; Sky 12 |
| Precompiled, after the app was quit and opened again | 3558 ms | **362 ms** (Sky 22, Person 76) | |

The first run after an install pays once for building every kernel's GPU program (about 6 s);
iOS keeps them across launches after that. Compiled from source at run time, the existing kernels
were already in that cache, which is why only the two new methods cost seconds above.

**Measurement 2, Dec 7** (`TileProbeTests`, Mac, 8 photos: 9228767335, DSCF0003, 9535, 2828,
0765, 2065, 1945, 4840). Per region, the mask as the renderer lays it at 1500 px, refined there
("base") and enlarged as renders do (`EditRenderer.upsample`), against the same mask enlarged to
full size and refined there (the reference); full-size tiles of the reference replace the
enlarged base where over a share of their pixels differ by more than 8 levels.

- **Non-finite pixels in the full-size decode.** The portrait 9228767335's full-size decode
  (`decodeLinear` at scale 1) holds 6 non-finite pixels; its 1500 px decode, and the other 7
  photos' full-size decodes, none. Shrunk to Edge blend's working size they become 1092, and the
  blurs in `EdgeBlend.sides` spread them into rectangles where the inside's colour is missing;
  the gate there pulled the Person mask to 0 (hair and skin dropped, hard-edged blocks). The
  probe zeroes them before refining; the renderer doesn't yet.
- **Storage, PNG, 8-bit** (medians over the photos with the region, max in brackets):

  | Region | Raw at 1500 | Base at 1500 | Whole full-size refined | Tiles 256 px, over 1 % | Over 8 levels: before → after tiles |
  | --- | --- | --- | --- | --- | --- |
  | Person (7) | 47–256 KB | 97–374 KB | 0.8–2.9 MB | 76 tiles, 1204 KB (137, 2501) | 2.35 % → 0.013 % |
  | Subject (7) | 41–94 KB | 94–219 KB | 0.8–1.9 MB | 67 tiles, 835 KB (112, 1719) | 1.83 % → 0.015 % |
  | Greenery (8) | 18–111 KB | 29–241 KB | 0.25–2.1 MB | 29 tiles, 597 KB (123, 1854) | 1.81 % → 0.016 % |
  | Sky, Edge blend (5) | 17–111 KB | 35–142 KB | 0.36–1.1 MB | 19 tiles, 346 KB (37, 700) | 0.51 % → 0.005 % |

  Tiles cost about 75–90 % of the whole full-size mask as PNG: the sure inside and outside
  already compress to almost nothing. 512 px tiles cost a little more; keeping tiles only over
  5 % saves 10–40 % and leaves 0.15–0.29 % over 8 levels.
- **Mac time:** full-size decode 0.10–0.30 s; full-size refine 0.06–0.20 s per matted region,
  0.02–0.03 s for Edge blend.
- **What the full-size reference looks like** (the 3 most-differing 512 px tiles per region,
  `build/tile-probe/index.html`): ungated matting at full size keeps single strands of the
  portrait's hair that the enlarged base blurs. With the gate, the reference also carves the
  picture's texture into the mask: wood grain beside a hand (DSCF0765 Person), rings and speckle
  in grass (DSCF2065 Greenery), snowflakes and tattoo outlines (DSCF9535, 9228767335 Person). The
  enlarged base is smooth in the same places. Much of the difference the tiles hold is that
  texture.
- **Middle sizes** (`TileProbeTests.testMiddleSizes`, same 8 photos): the mask refined at a long
  edge of 2000, 2448 or 3000 px over a decode at that size, stored there, and enlarged to full
  size as renders do. Medians over the regions (24 matted, 6 Edge blend):

  | Stored at | Matting, PNG | Over 8 levels vs gated full size | vs ungated full size | Edge blend, PNG |
  | --- | --- | --- | --- | --- |
  | 1500 | 108 KB (max 374) | 1.81 % | 5.06 % | 78 KB |
  | 2000 | 176 KB (max 568) | 1.62 % | 4.97 % | 126 KB |
  | 2448 | 256 KB (max 817) | 1.35 % | 4.88 % | 197 KB |
  | 3000 | 372 KB (max 1172) | 1.18 % | 4.81 % | 298 KB |
  | Full size | 987 KB (max 2869) | 0 | (gated vs ungated 0.7–13 %) | 803 KB |

  PNG size grows about with the area. Neither full-size reference is the truth: the ungated one
  keeps hair strands but spills widely into the background, and it differs from every gated mask
  by about as much as the sizes differ from each other. By eye (`build/middle-probe/index.html`),
  2448 and 3000 are sharper than 1500 along hair, a boy's crown and tattooed skin, and smooth
  where the gated full size carves texture; 3000 starts to show the tattoo's outline. Mac decode
  at these sizes 0.08–0.12 s (0.26–0.71 s on the 6240 px portrait); refine 0.03–0.11 s per
  region at every size.

**Measurement 3, Dec 7: learned matting** (spike on the Mac in Python, not in the app; the same 8
photos and tiles; trimap from the region's mask as laid at 1500 and enlarged: unsure within 3 % of
the long edge of its edge, or where it's soft):

- **Candidates looked at:** ViTMatte (trimap-guided, MIT), MEMatte (ViTMatte with token routing
  for high resolution, MIT per its README, a ViT-S checkpoint trained on real-world photos),
  BiRefNet (no trimap, MIT weights), MODNet (portraits, Apache 2.0) and Apple's
  `GenerateIterativeSegmentationRequest` (iOS 27, seeded by points, no mask input). Run:
  ViTMatte-S, MEMatte-S real-world, BiRefNet matting 1024 and HR 2048.
- **Hair and edges on people:** ViTMatte and MEMatte resolve single strands (the portrait's blue
  hair, DSCF0003's flyaway hair) where ours gives a soft mass, and keep a tattooed arm whole where
  ours carves the tattoo's lines. MEMatte is cleaner than ViTMatte. BiRefNet 1024 is soft; HR took
  46 s a photo.
- **On 1024 px crops at full size,** tiles almost all unsure (a dark shirt on a wooden floor,
  DSCF0765's legs) came out white or grey. A 1 % band made it worse elsewhere (it fixes the
  coarse mask's mistakes as sure).
- **On the whole picture at 2048 or 2448 px, enlarged:** most of those tiles come out clean; hair
  strands remain, a little softer than the full-size crops. The dark shirt on the floor still
  comes out all person.
- **Greenery, Buildings, Sky:** poor with both (Greenery's tree line on DSCF0765 erased).
- **Mac time (M2 Max, GPU), MEMatte-S whole picture:** 0.5–0.7 s at 2048 or 2448 after the first
  run (first runs up to 2.7 s); at full size, 188 s.

**How the design got here (owner, Dec 7).** First plan: Edges on or off per layer, gated
matting for every linearly blended region, 1500 px bases with full-size detail tiles. Then, from
the measurements: tiles dropped (they cost 75–90 % of a whole full-size mask); learned matting on
Subject only, Person from Subject; no edge refinement for the scene areas; Sky and Windows matted
at full size and stored at half (70–241 KB against 281–931 KB at full size, 0.008–0.74 % of
pixels over 8 levels after a bicubic enlargement; a guided-filter enlargement did worse,
0.3–1.6 %); then gated matting dropped and one half-size decode for all matting. Edge blend on
a half-size decode, enlarged plainly, against Edge blend at full size: 0.06–0.85 % of pixels
over 8 levels (6 masks); hair strands and branches stay, a little softer
(`build/middle-probe`, "2448-plain").

**Split:**

- **M4b1:** the matted file per photo with Edge blend for Sky and Windows (out of the bake),
  the half-size decode, plain enlargement; Choke and Feather; baked variant masks.
- **M4b2:** learned matting for Subject (Core ML, phone timing, Refine edges if slow), Person
  from Subject.
- **M4bM:** model memory, after M4b2 (owner, Dec 7). Every Core ML model call goes through one
  gate:
  - Heavy models (large working memory while they run, as matting has) take turns; small ones
    (the face models) may run beside them. Core Image's caches are cleared before a
    heavy call.
  - Each model says whether it's kept loaded or loaded for each call and let go (as matting is).
  - Kept models (SceneLight, the scene masks, the face models) are let go on a memory warning
    and load again when next needed.
  - Each call's peak and least left (`MemoryMeter`) go to `render.log`, and a line per model to
    the timing report.

  Not planned: memory budgets per model, or predicting a call's memory before it runs. Not yet
  measured: what SceneLight (84 MB on disk) and the scene masks (30 MB) hold while kept; the
  report's lines will show whether keeping them is worth it. Size on disk isn't the cost:
  matting's weights are 80 MB, and it adds 0.5–1.7 GB while it runs (M4b2 results).
- **M4b3:** Luminance and Colour ranges, with a histogram of the reference picture under the
  mask and an eyedropper.

### M4b1 results (Dec 7)

- **Bake version 2** (`EditMasks.bakeVersion`; records carry `bakeVersion`, nil for M4a's): the
  Sky's baked mask is the colour fit alone (`SkyRange`'s refine is gone; its light rule,
  `SkyRange.mode`, stays for Edge blend's settings); Windows' is the fit and `WindowMask`, as before.
  A record from an earlier bake reads (when decoded) without its baked Sky, the one baked file
  that bake changed, in its current and earlier versions; the Sky is baked again from its saved
  grid, the bright areas matted, and the record saved over (same generation; `Ref.preferred` takes
  the later bake). A record with neither Sky nor Windows isn't baked or saved again.
- **Matted files** ("matted.scene.sky", "matted.scene.window", `EditMasks.matted`): the baked
  mask laid along the edges of the reference decode at the matting scale (half the long edge,
  never under the reference decode's: `ReferenceDecode.mattingScale`), refined there by Edge blend
  with `EdgeBlend.settings`, 8-bit at that size. Made with the bake, when the bake runs (measuring,
  or a record that needs baking), for each found Sky or Windows Edge blend refines in the photo's
  light; not on a layer's first use. A Sky with `SkyRange.mode` off has no matted file and renders
  from its baked mask. The half-size decode (`ReferenceDecode.mattingDecode`) zeroes non-finite
  pixels (`EdgeBlend.finite`) and is let go after the bake.
- **Rendering:** a layer on Sky or Windows renders from the matted file when there is one,
  enlarged (or shrunk) plainly by Lanczos to the picture (`heldEnlarged`), the people taken out
  after; otherwise as M4a.
- **Choke and Feather** (`MaskLayer.steps`, `MaskSteps`; edit version 18, only for edits that
  use them): an Edge section under each item's sliders on both apps (People: the person's layer).
  Choke −1…1 grows or shrinks the stored mask, at its own size, by up to 1.5 % of its long edge
  (`CIMorphologyMaximum` / `Minimum`); Feather 0…1 blurs the mask as laid over the picture, sigma
  up to 1 % of the picture's long edge. Then the people are taken out of a scene region, then the
  layer's invert. The Background's Choke grows the Background (shrinks the Subject it's kept as).
  Show Mask shows the steps. A layer with steps is one held map per region, made in one go and kept under
  its steps (a new value replaces it).
- **Not built:** per-variant baked masks (the steps are made at each render, from the photo's
  files; no reference decode needed).
- **Mac (M2 Max), DSCF0765** (`RefinementTimingsTests`, bake section): half-size decode 1632 ×
  2448 87 ms first, 72 ms warm; fitting 5 scene groups and matting the Sky 42 ms first, 36 ms warm.
- **Sizes and bake time on the Mac** (`BakedMasksTests.testARealPhotosMasksAreBakedAndRenderAsSaved`):

  | Photo | Scene groups baked | Matted | Bake | Baked PNG | Matted PNG |
  | --- | --- | --- | --- | --- | --- |
  | DSCF1737 | 3 | Sky | 0.12 s | 114 KB | 133 KB |
  | DSCF0765 | 5 | Sky | 0.12 s | 115 KB | 79 KB |
  | DSCF3478 | 2 | Windows | 0.14 s | 112 KB | 84 KB |

  On DSCF3478 one run of five rendered the measured masks and the masks read back from their files
  15 channel values apart by 1 level (of 6 million); the masks' planes were equal.
- **Phone (iPhone 16, Dec 7, owner; render.log), 9228767335** (6240 px portrait, the largest
  sample): half-size decode 2080 × 3120 649 ms first, 390 ms warm; fitting 6 scene groups and
  matting the Sky 86 ms first, 63 ms warm. Masks ready (reading, cold) 1670 ms. Owner: the
  refinements look good.

### M4b2 results (Dec 7)

- **The model** (`tools/subject-matte`, `SubjectMatte.mlpackage`, 80 MB at 16 bits): MEMatte ViT-S
  real-world, rewritten without detectron2 for a static graph (`matte_model.py`), equal to MEMatte's
  own inference on DSCF0765, DSCF0003 and 9228767335 (largest difference 0.00 levels).
  - Routing: each routed block (2, 5, 8, 11) takes a fixed number of tokens, the highest margins
    (1024, 10240, 10240, 1024), and masks out as keys those the router didn't keep. At 2448 px
    (16016 tokens) the router kept up to 410, 8358, 7568 and 0 on 7 sample photos (Subject, trimap
    3 % in, 1.5 % out). MEMatte's own cap at 6144 moved 2.11 % of DSCF0765's unsure pixels over 8
    levels; at 4096, 0.47–6.27 %; at 2048, 1.92–14.28 %.
  - Decoder: MEMatte's 512 px tiles with 64 px of context, unrolled. Over the whole picture at
    once it matched within 8 levels on all but 0.01 % of unsure pixels, but peaked at about 2 GB
    on the Mac's GPU; tiled, the whole model's peak fell from +1.87 GB to +0.81 GB (Python, Core
    ML). Attention in query chunks of 1024 or 256 didn't change the peak.
  - Core ML (fp16, GPU) against PyTorch on DSCF0765: mean 0.09 levels, 0.002 % of unsure pixels
    over 8 levels.
  - Two functions sharing the weights: landscape 2464 × 1632 and portrait 1632 × 2464; a picture
    is fitted inside (shrunk, never enlarged) and padded as sure outside.
  - Neural Engine: on the Mac 1.3 s a matte warm, 10–13.5 s to load, +1.6–2.3 GB, its matte within
    8 levels of the GPU's on all but 0.05 % of pixels. On the iPhone 16 the prediction failed
    ("Unable to compute the prediction using ML Program") after about 2 minutes, twice. GPU only.
- **Matting** (`SubjectMatting`): the Subject's mask laid along the edges of the half-size decode,
  a trimap from it (unsure within 3 % of the long edge inside the 0.5 edge and 1.5 % outside, or
  where the mask is between 0.05 and 0.95), the model over the whole picture, the sure parts kept
  sure, 8-bit at the half size ("matted.subject", `EditMasks.mattedSubject`). Made in the bake,
  after the scene and bright areas. The Subject and Background render from it, enlarged plainly.
  The model is loaded for each matte and let go after; the iPhone app loads it once at launch
  in the background (`SubjectMatting.warmUp`).
- **Bake version 3**: a record from bake 2 keeps its files and only has the Subject matted.
- **Mac (M2 Max), DSCF0765** (Time Refinements code): 0.83 s a matte with the model loaded each
  time, +87 MB; the bake (Sky and Subject) 0.84–0.88 s. With the model kept loaded: 0.47 s with
  the whole-picture decoder, 0.6 s tiled. Before tiling, +2.36 GB.
- **iPhone 16 (owner, render.log)**:

  | Build | Photo | Matte, first / then | Peak memory | Least left | Bake | Masks ready, cold |
  | --- | --- | --- | --- | --- | --- | --- |
  | Model kept loaded | DSCF0765 | 2.33 / 2.31 s | +487 MB | 573 MB | 2.1 s | 5.6 s |
  | Model kept loaded, run 2 | DSCF0765 | 2.23 / 2.29 s | +1699 MB | 170 MB | 2.2 s | 5.8 s |
  | Loaded each time | DSCF0765 | 2.48 / 2.52 s | +240 MB | 1044 MB | 2.4 s | 8.3 s |
  | Loaded each time, run 2 | DSCF0765 | 4.37 / 2.70 s | +408 MB | 1081 MB | 2.5–2.7 s | 7.5 s |
  | Loaded each time | DSCF0722 | 2.47 / 2.57 s | +250 MB | 1013 MB | 2.4 s | 4.2 s |
  | Loaded each time | 9228767335 (half 2080 × 3120, fitted to 2448) | 2.59 / 2.66 s | +469 MB | 845 MB | 2.4 s | 3.9 s |

  Before matting (M4b1), masks ready cold took 1.7 s. With the model kept loaded, the first open
  of a photo after the install ended the app (owner); no crash or Jetsam report was written. With
  it loaded each time and warmed at launch, no crash (owner): new photos opened right after
  launch, 9228767335 opened new, and a new photo opened after zooming and dragging sliders; the
  least available memory logged over them 747 MB.
- **Person from Subject** (bake version 4; "matted.person", `EditMasks.mattedPerson`, at the
  matted size): the person mask laid at half size, and where it and the Subject overlap (both over
  0.5), grown by the trimap's 1.5 % reach, the Subject's matte, itself kept within that reach of
  the person (over 0.5). The Person layer and the people taken out of scene regions render from
  it, enlarged plainly. Regenerating People or the Subject drops it, to be made again at the next
  bake from the current masks. On the Mac, 8 sample photos (`build/subject-matte`):
  - DSCF4431: the Subject is one man of several people; he takes the matte, the others keep the
    person mask.
  - DSCF0765, DSCF2828: the Subject holds dogs too. Without the limit to the person's reach, the
    grown overlap took parts of the dogs into Person; with it, only a dog held against a child
    (DSCF0765) is partly in.
  - DSCF0765: Vision's person mask leaves out a man's torso behind others that the Subject's
    matte has; the matted Person leaves it out too (beyond the reach).
  - DSCF4840: the matted Person keeps a bar in front of a child out, which the person mask had in.
- **Phone memory (iPhone 16, owner's runs):** the app's limit is about 3376 MB (the peak plus the
  least left, in every matting run). In the editor at rest with a photo open, 2.9–3.1 GB available
  just after opening (masks saved), 2.2–2.5 GB after zooming and dragging.
- **Tests:** `MemoryMeterTests` failed twice in full runs (the allocator handed back pages already
  counted after the matting tests: +147 MB of 200); it now maps fresh pages.

### M4bM results (Dec 7)

- **Built:** `ModelGate` and `GatedModel` (Segmentation/ModelGate.swift). Every bundled model is a
  `GatedModel`: it owns its load, and says whether it's kept and whether it's heavy. Loads and
  predictions go only through the gate.
  - Heavy calls take turns, with Core Image's caches cleared first. Only matting, and its warm-up
    (each function in turn), is heavy; it loads for each call and is let go after.
  - The scene models and the face models are light and kept, and run beside heavy calls. Each
    loads on first use and is let go on memory pressure (warning or critical; a dispatch source
    started with the first kept model), and loads again when next needed.
  - A model missing from the app isn't tried again; any other failed load is tried again at the
    next call.
  - Each call's memory goes to `render.log` ("model <name>: footprint … → peak …, least left …").
    A release goes there too ("models let go (memory pressure): …").
  - The refinement timings end with a line per model and function: calls, time, and the most one
    call added. A kept model's load has its own line ("<name> load").
- **Mac (DSCF0765, the refinement timings, Dec 7), the most one call added to the footprint:**
  - loads: SceneLight 36 MB, SceneMasksModel landscape 6 and portrait 29, FaceLandmarks 66,
    HairSegmenter 35, FaceAccessories 3;
  - predictions: SceneMasksModel 134 MB, FaceLandmarks 100, the other face models 1–5,
    SubjectMatte 602.
  - A call's reading counts everything the app does while it runs, including other models'
    calls beside it.
- **iPhone 16 (owner's run, Dec 7: opening DSCF4773 and DSCF1737, the refinement timings on
  DSCF4773), from `render.log`:**
  - First launch after the install, every model compiling at once: SceneLight load 13.6 s,
    SubjectMatte landscape 15.8 s, SceneMasksModel square 15.6 s, landscape 1.2 s.
  - SubjectMatte portrait: 2.2–2.5 s a call; it added up to 1356 MB, and the least left in any
    call was 722 MB (footprint at its peak 2654 MB).
  - Memory pressure came once, during the timings' cold reading (792 MB left), and every kept
    model was let go. Reloading them afterwards took 0.0–0.1 s each (SceneLight, SceneMasksModel
    landscape).
  - What a kept model holds can't be read from these lines: its loads overlap other work (a
    FaceLandmarks load read +638 MB while a matte ran beside it; SceneLight's reload +362 MB).
  - Opening DSCF4773 ran SubjectMatte twice, 2.7 s apart: once before "masks saved with the
    photo, used on open" and once in the masks made after it. Cause: the open bakes a record
    saved before the current bake without saving it, and the Masks tool's bake reads the same
    record and bakes it again. Fixed Dec 7: the open saves its bake (unless the edit is read-only),
    so the Masks tool reads the record baked (`testOpeningMattesOnce`).
  - The log had 47 model lines from opening two photos and one timings run (with faces, about 10
    per photo).

### M5: masks added by hand (owner, Dec 8)

- Three tools: **brush**, **linear and radial gradients**, **smart select** (Vision's
  `GenerateIterativeSegmentationRequest`). Smart select's selection is also to be used by a
  spot-repair tool later.
- Order: a smart select spike first (below), then the tools. **Mac first**, then the phone.
- **Names.** A **mask** is what an edit's adjustments apply through: an ordered list of
  **selections**, each added, subtracted or intersected, with the adjustments and a name. A
  **selection** is one thing or area: auto (the models': Subject, Sky, Greenery, …), selected
  (smart select's taps or box), gradient (linear or radial), or brush. The same words in the
  code. This replaces M3's layer (one auto mask, its adjustments) and brings combinations (M4c)
  into M5. Lightroom's words: its mask is ours, its "component" our selection.
- **Who owns a selection.** **Auto selections belong to the photo**, as auto masks do now (M2):
  measured, matted and stored once, usable by every mask of every variant. **Selections the user
  makes belong to the mask they're made in**: smart selections, gradients and brushes. No
  sharing between masks or variants: duplicating a mask or a variant copies them, and since
  files are content-addressed the copy stores nothing new. (This replaces two earlier ideas the
  same day: selected masks kept with the photo, and drawn ones shared by a variant's masks.)
- **No brush on an auto selection.** To grow or trim one, a mask adds or subtracts a brush
  selection. A smart selection is refined with included and excluded taps before it's saved.
- **A selection's use in a mask** has its own Choke and Feather, so two masks can use the
  Subject differently. One with steps has its own baked file, as M4b's layers do now.
- **A mask's selections are combined at render**, not baked into one file: each keeps its size
  and way of being enlarged (matted at half size, regions at 1500 along the picture's edges,
  gradients drawn at the render's size, brushes at 1500). This follows "Derived masks" under
  Decisions; export stays pixel-equal, since the combination reads only saved pixels and
  parameters. The combined mask is held like today's maps, so a slider drag doesn't redo it; a
  new decode (zoom, pan, export) enlarges each selection once. Not prototyped first (owner).
- **Storage.** Smart selection and brush: a mask file in the variant's edit (a smart selection
  also its matted file; the taps kept for information only, since they can't remake it on a
  device without iOS 27 or after the model changes). Gradient: its parameters in the edit.
  Files go when no variant or undo step refers to them.
- **Ranges** (luminance, colour) become selections computed from the reference decode,
  intersected in a mask, in place of M4b3's per-layer ranges.
- **The UI shows only what's needed.** One selection per mask by default (tapping Sky makes a
  Sky mask, as now). Opening a mask lists its selections with **Add** and **Subtract**.
  Intersect isn't named: ranges show inside a mask as "Only where brightness / colour …".
- **Follow-up, optional:** when a variant is made, it starts with the photo's already-refined
  Subject, Person, Sky and Windows selections. (Duplicate as variant already copies the whole
  recipe, masks included.)

### M5 step 1 results (Dec 8)

- **Built:** `MaskSelection` (Editor/Mask.swift): an auto mask, its mode (add, subtract,
  intersect), inverted, its own Choke and Feather. `Mask.selections` (never empty); the first
  is the mask's own, stored as layers were (`mask`, `inverted`, `steps`), the rest under
  `selections`. Edit version 20 (`maskSelectionsVersion`; 19 went to the Background mask's Highlights on main), only for edits with a mask of several
  selections; the rest save as before.
- **Rendering:** `MaskResolver.mask(_ layer:)` combines the selections in order: add the larger
  of the two, subtract `minus`, intersect multiplied. The combination is held (`HeldMaps`) on the
  selections' own held maps, uninverted (the Background as the Subject), inversions and modes in
  its tag, so a slider drag doesn't make it again.
- **Mac:** above a mask's sliders (moved there the same day, with Edge), Selections: its own, then each added or subtracted one, each
  invertible and removable; + adds or subtracts another auto mask found in the photo. Clicking a
  selection puts its edge under the Edge sliders. Not on People.
- **Names:** `MaskLayer` renamed `Mask` (Editor/Mask.swift; tests `MaskTests`), and the Mac list's
  header "Layers" now "Masks". The edit still keeps its masks in `EditSettings.layers` (the
  stored key, and the methods' names: `addLayer`, `layerIndex`, …).
- **Phone:** unchanged; it renders masks of several selections, and its Edge sliders edit the
  first.
- Combined masks report no coverage (the Masks list shows none; the summary says "N selections").
- Tests: `MaskSelectionsTests` (saving, versions, combining, holding); the kit's 594 tests pass.
  Both apps build. Not yet tried in the running app.
- **On a photo** (DSCF0765, Show Mask through `MaskOverlay`, a probe since removed): Sky + Water
  tinted the sky and the water. Subject − People left the dog's body, plus patches where the
  Person mask doesn't reach (part of a shirt, a stretch of railing); the dog's head, where it
  overlaps the girl's arms, went with the people.

### M5 step 2 results (Dec 8): gradients

- **Built:** `MaskGradient` (Editor/MaskGradient.swift): linear (`GradientLine`: full at its
  start and before, gone at its end and past) or radial (`GradientEllipse`: centre, half-axes as
  shares of the long edge, angle, Feather 0…1 of the way in from its edge; full inside). Points
  are normalized in the decoded picture, top-left origin, so a gradient stays put through crop,
  straighten and turns. Both eased by smoothstep. Two kinds, `MaskRegion.linearGradient` and
  `.radialGradient` ("linear", "radial"), outside `allCases` (the measured regions), with the
  sky's sliders and an Exposure range of −2…2.
- **Storage:** a selection is of a `MaskSelection.Source`, `.auto(AutoMaskRef)` or
  `.gradient(MaskGradient)` (simplified the same day from a gradient kept beside a stand-in auto
  mask), stored under `mask` or `gradient` (the first selection's on the mask, as before); an edit
  with a gradient saves as 20. Gradients aren't versioned and Regenerate leaves them alone
  (`MaskItem.groups`: its auto masks' groups).
- **Rendering:** drawn at the decode's size, inline, not held: a few per-pixel filters, cheaper
  than a bitmap made again on every frame of a handle drag. A mask combining a gradient isn't
  held either; one of found masks only is. No Choke or Feather steps on a gradient.
- **Mac:** the Masks + has a Draw section (Linear Gradient, Radial Gradient); a Selections +
  adds or subtracts either. The picked gradient shows handles over the picture (not while
  cropping, comparing or showing the original): linear, a line where it's full and one where
  it's gone, a handle on each and one between that moves both; radial, its ellipse and (dashed)
  where its feather starts, a centre handle that moves it, one on the long axis that sizes and
  turns it, one on the short axis. One undo step per drag. In place of Edge, a radial gradient
  shows Feather; a linear one nothing. `EditRenderer.shownPoint` is `decodedPoint` undone.
- **Nothing measured needed** (fixed the same day): `needsMasks` counts only found masks
  (`usesMeasuredMasks`, `Mask.isMeasured`) and faces, so an edit whose masks are only gradients doesn't measure the
  photo to render, export or make a preview. Without the photo's masks (not needed, or not come
  yet), the render resolves masks against `EditMasks.unmeasured`: gradients draw, found masks are
  left out until they come. Both editors treat a mask of gradients only as available before the
  masks are found (its sliders, Show Mask; `MaskItem.isAvailable(in:)`).
- **Review fixes (Dec 8):** a gradient with detail (Texture, Clarity, Sharpening) needs the
  masks measured with face parts, as its detail stops at skin (`needsMasks` takes in
  `needsFaceParts`), so its export matches the preview. A later selection not found in the photo
  is empty, still inverted and joined (Sky ∩ missing Water: nothing; Sky + inverted missing Water:
  everything). Auto and the region subscript (`layerIndex(_ region:)`) skip a combined or gradient
  mask and make their own. A combined mask's Contrast pivots on the default tones, not its first
  selection's. The Masks list shows no share, not "—", for a gradient. The phone shows a
  gradient's Feather (radial) in place of Edge, and no Regenerate for a mask of gradients only.
- **Not yet:** making gradients on the phone (it renders and adjusts them). Not tried in the
  running app.
- Tests: `MaskGradientTests` (shapes, turning, saving, combining, not held, `shownPoint`, rendering
  without measured masks, `allCases` the measured regions). On
  DSCF0765 (a probe, since removed): a linear one from the top to 45 % at −1.5 EV darkened the sky
  and heads and faded out by the middle; an inverted radial darkened round the centre.

### M5 step 3 results (Dec 8): brush

- **Built:** `MaskBrush` (Editor/MaskBrush.swift): a selection's source `.brush`, stored under
  `brush` as the file of its pixels (`MaskFile`: hash, frame, crop box), nil before anything's
  painted. Pixels cover the decoded picture (before crop, straighten, turns, as gradients' points
  do) at 1500 px on the long edge, 8-bit. Kind `MaskRegion.brush` ("brush"), outside `allCases`,
  with the gradients' sliders; `MaskRegion.drawn` (both gradients and the brush) is what the + menus
  offer. An edit with a brush saves as 20.
- **Painting** (`BrushCanvas`): dabs a tenth of the radius apart; each full inside its hard part
  and eased (smoothstep) to its radius. Within a stroke each pixel takes the most any dab gives
  (going back over a spot doesn't build it up); the stroke is then laid on what was there as a
  screen (painting) or taken away by its share (erasing). Only the dabs' areas are worked on. Size
  is the radius as a share of the long edge.
- **Files:** each stroke's end makes a new file of the whole brush (`MaskFile.make`: cropped to
  what's painted, PNG, named by content), saved as a measurement file of the keeper
  (`LightsmithLibrary.saveDrawn`): kept on the device and queued to the store. Undo goes back to
  the file before. Nothing removes them yet (as with other measurement files, until the keeper
  goes).
- **Sync:** the outbox already held a keeper's item back while one of its measurement files
  failed to upload; now its variants' writes wait too (`testBrushFilesGoAheadOfTheVariant`).
- **Rendering:** the renders read a brush's pixels from `DrawnMasks.shared`, keyed by the file:
  PNGs kept, the last 6 decoded pictures kept. `LightsmithLibrary.masks(for:…)` (export, the
  library's previews) first puts in the variant's (`loadDrawn`: this device's copies, else
  fetched); both editors do whenever their edit names pixels not here (opened, undone, another
  device's). The library's preview
  renders wait while a brush's pixels aren't here (`hasDrawn`). The resolver scales them plainly
  (Lanczos, clamped) over the decode, held per selection once saved (a stroke being painted
  isn't: a new one comes with every move). Without its pixels a brush is no mask
  as a mask's own selection and empty as a later one. A brush needs nothing measured.
- **Mac:** Brush under the + menus' Draw. The picked brush selection shows a circle the brush's
  size (its feather dashed inside) over the picture; a drag paints, ⌥ does the opposite. In place
  of Edge: Paint or Erase, Size (0.3–25 % of the long edge, default 4 %), Feather (default 0.6),
  both remembered on the Mac. Adding a brush turns Show Mask on. While a stroke is painted the
  edit holds a stand-in file (`DrawnMasks.isLive`); the Mac's autosave waits while anything is
  dragged (a slider, a handle, a stroke). One undo step per stroke; the next stroke on the same
  file paints on the last one's canvas rather than decoding the file again.
- **Phone:** renders brushes and loads their pixels; shows no Edge for one. Can't paint.
- **Review fixes (Dec 8):** a stroke ends on undo, redo, leaving the photo, or the brush going
  away (another tool, Before); a gradient drag ends when its handles go; changing photo clears a
  drag left over. Brush files are queued in order and every write of the edit waits for them.
  Export (both apps) fails when a brush's pixels aren't to be had
  (`LightsmithLibrary.BrushesMissing`); a file the store hadn't isn't asked for again for 10 minutes.
  While painting, a mask combining the stroke isn't held, and a render asking for an earlier
  state of it gets the latest; an unpainted brush is the same empty image each render, so a mask
  combining it is held.
- Tests: `MaskBrushTests` (strokes, building up, erasing, files, saving, rendering the right way
  up, combining, holding, missing pixels, nothing measured) and
  `PhotoMeasurementsTests.testBrushFilesGoAheadOfTheVariant`; the kit's 613 tests pass. Both apps
  build. Not tried in the running app.

### Brush and overlays rework (Dec 18)

Owner, Dec 18: painting felt laggy, Feather looked weak, and a linear gradient didn't look linear.
Overlays are to be a layer of their own, not drawn by the picture's render. During a stroke
only the overlay updates: the tint covers the picture there anyway. Smoothstep stays.

- **Overlay apart:** `PhotoEngine.renderOverlay` makes the overlay alone (mask tint, removal
  area or outline, blur map), transparent elsewhere, straightened and cropped as the picture.
  It's made from the held decode and the masks, keyed on the overlay, the decode and the
  geometry only, so a slider moved under Show Mask reuses it. Both editors draw it as a layer
  over the picture and its sharp area. The picture render no longer carries a tint: the sharp
  zoomed area, the scopes and the pixel probe work under Show Mask too.
- **Strokes:** each move goes only to the overlay (`livePainting`). The edit takes the stroke
  when it ends, as one change: no picture renders and no edit changes mid-stroke. A stroke
  taken back (the phone's second finger) leaves the edit as it was. The overlay shows the
  stroke's mask while painting even with Show Mask off.
- **Blend in stops (edit version 35):** a mask with a part made by hand (gradient, brush, smart
  selection) blends its tone in stops, as Sky does (`blendsInStops`, `Mask.hasDrawnParts`).
  Blended in light, for a −2 EV linear gradient eased by smoothstep, about 9 % of the darkening
  showed a quarter of the way along, 34 % half way and 72 % three quarters. Edits from 34 and
  earlier keep blending in light (`drawnLightBlend`).
- **Phone ring:** the brush rests, dimmed, where it last painted (mid-screen before the first
  stroke, or once panned out of view), so its size shows before painting.
- **Measured** (`BrushStrokeProbeTests`, LIGHTSMITH_BRUSH_PROBE=1, DSCF0003 with its edit and a
  Brush mask at −1 EV, Mac M2 Max, 24 moves): painting each move 0.5–0.6 ms median. The whole
  edit with the tint, as each move rendered before: 11 ms median (46 max) at 1500 px, 23 ms
  (45 max) at 3072. The overlay alone: 2.1 ms (4.4 max) at 1500, 6.8 ms (14 max) at 3072. Laid
  over the plain picture, it matches the old tinted render to a mean of 0.0013 (worst 0.11).
  Not measured: the editors' own work per change that strokes no longer do (the edit's
  observers, the panel's update); nor on the phone.

### M5 step 4 results (Dec 8): smart select

- **Built:** `MaskSelected` (Editor/MaskSelected.swift): a selection's source `.selected`, stored
  under `selected`: its box (if it started from one), its taps (normalized, top-left origin,
  included or not; the first included), Vision's selection as a file (`file`, 1500 px, 8-bit) and,
  once done, its matte (`matted`, at the matting size). Kind `MaskRegion.selected` ("selected",
  "Smart Selection"), outside `allCases`, with the brush's sliders; `isDrawn` (made by hand)
  takes it in, so it needs nothing measured and an edit with one saves as 20 (no new version).
- **Selecting** (`SmartSelector`, macOS 27 and iOS 27): `GenerateIterativeSegmentationRequest`
  on the photo's reference decode (`PhotoReading.picture`), accurate. A tap more on the same
  selection is added to the request already made; another box or an undone tap makes a new one
  from the box and taps. `prepare()` downloads the model when its status isn't ready (it read not
  ready with the model there, as in the spike). The mask is read as raw values, stretched over the
  picture.
- **Matting** (`MaskSelected.matted`): the selection laid over the reference decode at the
  matting size (`ReferenceDecode.mattingDecode`) and matted by `SubjectMatting`, as the Subject is.
  On DSCF0003 (a tap at the middle: the person, 44.4 %): 2.6 s on the Mac; the matte 44.5 %, the
  mug and hands (partly below full in Vision's) filled, loose hair kept soft
  (`build/smart-select/DSCF0003-selected.jpg`, `-matted.jpg`).
- **Files:** both kept and synced as a brush's are (`DrawnMasks`, `LightsmithLibrary.saveDrawn`).
  Renders and the library load only the one that renders (`EditSettings.drawnFiles`, renamed from
  `brushFiles`: the matte once there, else the selection). `BrushesMissing`'s message names
  selections too.
- **Rendering:** its pixels enlarged plainly over the decode, with its own Choke (on the pixels
  at their size) and Feather (laid), held per selection and steps.
- **Mac:** Smart Selection under the + menus' Draw, on macOS 27 only. The picked one takes clicks
  over the picture: the first selects what's there, more add to it, ⌥-click leaves out; a drag
  selects what's in its box, starting over (its corners through the crop and turns, the box they
  span). Taps show as dots (white in, red out), the box dashed, a spinner while Vision or matting
  runs. Each tap is one undo step; taps while Vision runs are ignored. Matted 1.2 s after the last
  tap (`mattingDelay`), or when picked again unmatted; the matte joins the tap's undo step
  (`replaceEdit`), and is dropped if the selection changed meanwhile (matted again then). Leaving
  the photo before then leaves it unmatted until it's picked again. In place of Edge's notes: Choke,
  Feather and what a click does. Adding one turns Show Mask on.
- **Phone:** renders smart selections and loads their files; shows Choke and Feather for one. Can't
  make one.
- Tests: `MaskSelectedTests` (saving, taps starting the pixels over, rendering the matte the right
  way up with Choke, held, missing pixels, nothing measured; Vision on a made-up picture: a tap, a
  tap more, a box; matting on a photo when `LIGHTSMITH_RAF_DIR` is set). The kit's 620 tests pass.
  Both apps build. Not tried in the running app.

### M5 step 4 rework (Dec 9): selecting an object

The owner found step 4's smart select confusing: the box from a drag stayed on the picture with
no way to clear it, and asked whether painting over or circling a subject (as on the iPhone)
should work too.

- **Scribble spike** (on DSCF0003, the reference decode at 1500×1000): Vision's third seed,
  `GenerateIterativeSegmentationRequest(seedScribbleBuffer:)`, a one-channel 8-bit buffer with the
  stroke white on black. A stroke painted over the mug selected the mug (4.7 %); a loop drawn
  around the person, outline only, selected the person (44.0 %, as a tap on her). A buffer at
  half size or 512×512 selected the same as one at full size; 94–266 ms (the first in a run the
  slowest). A second stroke over the sunglasses in the same buffer didn't add them (4.5 %): one
  request follows one object. An excluded point on the mug after the loop took the mug out
  (39.6 %, 28 ms).
- **Built:** a smart selection is a list of parts (`MaskSelected.Part`), each an object from a
  box, a stroke (`Stroke`: points and width, normalized; the width a share of the long edge) or
  its first click, refined by its other clicks. `SmartSelector` runs a request for each part
  (a part unchanged isn't asked again; one with clicks added reuses its request), and the
  selection is their maximum. A scribble is drawn at half the picture's size. An included click
  refines the last part; an included stroke adds a part; a click or stroke that leaves out goes
  to every part (a stroke as 8 points spread along it). One saved with the earlier `box` and
  `taps` loads as one part. The kind's title is now "Object". Still version 20 (19 before the rebase onto main).
- **Mac:** + → "Select Object…" (its own section, macOS 27). Adding one, or "Select Again" on one,
  starts selecting: a bar at the bottom of the picture (the hint, Add/Remove, Start Over, Cancel,
  Done). A click selects or refines; a drag paints a stroke (14 pt, shown while painted, then
  gone), over the object or around it; with Remove, or ⌥ held, both leave out. "Loading the
  selection model…" until the first select returns. Return is Done, Esc Cancel. Done mattes then
  (the bar reads "Refining the edge…"); nothing mattes while selecting (the 1.2 s timer is gone).
  Cancel puts the edit back as it was when selecting began and drops the undo steps since.
  Selecting ends as Done when the selection leaves the picture (another mask, tool or photo).
  One shown unmatted, not being selected, is matted. No dots or box stay on the picture.
- Tests: `MaskSelectedTests` adds strokes (spread, parts, leaving out, saving, the older form);
  Vision on the made-up picture adds a stroke over the disk and a loop round it. The mask tests
  (107) pass. Both apps build. Not tried in the running app.

### M5 step 4: small selections lost to matting (Dec 9)

- **Seen:** on DSCF3466 the owner's selection of the green sign at the left vanished when its
  edge was refined. Reproduced (`MatteLossProbeTests`, taps on the sign): Vision selected 0.50 %
  of the picture; matted, 0.02 %. The Subject's band (3 % of the long edge inside the edge, 1.5 %
  outside; about 74 px inside at the model's 2464 px) is wider than half the sign's height there
  (about 115 px), so the trimap had no sure inside, and the model gave back almost nothing.
- **Changed:** `SubjectMatting.matte` takes the band (the Subject's by default). A smart
  selection's is the Subject's, or for a small one 15 % of the side of a square of its area
  (`MaskSelected.band`), the outside half the inside as before. If the matte keeps under half of
  the selection, the selection itself is used as the matte (`keptAtLeast`).
- **After:** the sign matted 0.49 %: solid, the letters filled, the faint glow above it gone
  (`build/smart-select/probe/`). A tap at (0.33, 0.33) selecting 0.09 % kept it all. Selections
  as large as DSCF0003's person keep the Subject's band (the photo test unchanged).

### M5 step 4: the band for every matte, selecting in the editor (Dec 9)

- **Band (owner: yes, with limits):** `SubjectMatting.matte` sizes its band to the mask for every
  caller, the auto Subject's (and so People's) included: the full band (3 % / 1.5 %) as the most;
  for a mask under about 6 % of the picture, 15 % of the side of a square of its area
  (`bandOfSize`), never under 0.4 % of the long edge inside (`leastInside`); outside half the
  inside, as before. `MaskSelected.band` is gone. Subject mattes already baked are kept (masks
  persist); new and regenerated ones get it. The bake version stays 4.
- **On DSCF3466,** seven people selected and matted kept 89–109 % of their selection (0.21–2.47 %
  of the picture); the sign still 0.49 % of 0.50 %. The fallback to the selection
  (`keptAtLeast`) stays with smart selections only.
- **Mac:** selecting ends in the model, not with the overlay. When the Masks tool's picked
  selection changes (another tool, mask or selection, or the edit), an object being selected that
  isn't picked any more is done (matted), and a smart selection picked unmatted is matted, once:
  one whose matting failed isn't tried again on that photo. Comparing, Before or cropping hide the
  overlay without ending it. Cancel goes back to an undo checkpoint taken when selecting began
  (the edit, its undo and redo as they were), not a count of steps.
- The kit's 623 tests pass. Both apps build.

### M5 step 4: the band fitted by what stays sure (Dec 9)

- **Changed:** the band is fitted to the mask itself, not guessed from its area
  (`SubjectMatting.fitted`): the full band, halved (outside with inside) while it leaves less than
  a quarter of the mask sure inside (`keptSure`), down to 0.4 % of the long edge. A mask with
  nothing sure inside even then isn't matted: it's kept as it is (the model not run). Thin shapes
  and selections of several objects are measured as they are. `band(covering:)`, the selections'
  own fallback (`keptAtLeast`) and its log are gone.
- **On DSCF3466** (selected → matted): the sign 0.50 → 0.49 %; people at (0.22, 0.55) 0.31 →
  0.31 %, (0.28, 0.58) 0.36 → 0.29 %, (0.44, 0.62) 2.47 → 2.53 %; the person far off at (0.72,
  0.47), 0.21 %, had nothing sure at the least band and was kept as selected (0.10 s, no model).
  DSCF0003's person 44.44 → 44.50 %, as before. The kit's 622 tests pass (the matting probe
  folded into `MaskSelectedTests.testMattesOnAPhoto`, which takes LIGHTSMITH_TAPS).

### Masks panel: Selection strip (plan, owner, Dec 9)

The owner found the Mac's Masks panel confusing. From the mocks in
`docs/mockups/masks-options.html` they first chose option 3 (an Adjust / Selection switch under
the list of masks), then **option 3b**: no switch; in its place, under the list of masks, a
**Selection strip**. Closed, it is one line summing up the picked mask's selection ("Sky −
Person", a dot when a part's edge is changed) with an eye (show the mask on the picture) and
Edit. Open, it holds the parts with their edges and Add / Subtract; the mask's sliders stay
under it either way. The word is **Selection** (owner). **Mac first**, then the phone (the strip
under its row of mask chips, in place of the status line). Under "Selection" a mask has one
selection, made of parts; the code keeps `MaskSelection` for a part.

What today's panel gets wrong, as the mocks list it: two + menus offering nearly the same list
(a mask, a part); Invert on both the mask's row and its first part; Show Mask apart from what it
shows; the Edge sliders following whichever part row is highlighted; where and how much in one
scroll.

Plan (Mac; the owner said yes to 3b, Dec 9; `EditorPanel.MaskControls`, `MaskSelections`,
`MacEditorModel`):

1. **Model.** `showMask` stays (the eye); a new `selectionOpen` says whether the strip is open.
   Opening the strip shows the mask; closing it hides the mask again. Leaving the Masks tool or
   opening another photo closes the strip and hides the mask.
2. **Open or closed for a new mask.** A found mask starts closed; Select Object, a brush or a
   gradient start open (they start by making it). Otherwise the strip stays as it was when
   switching masks. `beginSelecting` (Select Object, Select Again) opens it.
3. **The list of masks.** One + (found, Select Object…, draw), the rows with coverage and the
   adjusted dot; the Invert button leaves the row (Invert stays in its context menu and on the
   part in the strip). The status box and its Show Mask button go; "Finding masks…" and its
   spinner show in the list's header line, and the mask's summary (e.g. "scene masks failed")
   under the list when it has one to say.
4. **The strip, closed.** One line: ▸, the parts as a sum ("Sky − Person"), a dot when a part's
   edge isn't at the defaults, the eye, Edit. Clicking it opens it.
5. **The strip, open.** A header line (▾ Selection, the eye, Done). Each part one line (+ / −
   mark, icon, title, the edge dot, Invert, ✕ except the first). The picked part
   (`selectedSelection`, the first by default) opens under its line with its own controls: Choke
   and Feather (found, object: with Select Again), the brush's Paint/Erase, Size and Feather, a
   radial gradient's Feather, a linear one's hint. Then **Add** and **Subtract** (menus: found,
   Select Object…, draw). People shows its person's edge only, no Add or Subtract, as now.
6. **Under the strip,** always: the mask's sliders (`MaskSliders`) and People's Face.
7. **Drawing over the picture** follows the strip: brush painting, selecting an object and a
   gradient's handles only while it's open (owner, Dec 9: handles over a closed strip looked
   like a bug).
8. **After Done** on a new object the strip closes (adjusting is next); after Select Again it
   stays open.

Checked by hand in the app (no UI tests on the Mac): each kind of mask added and adjusted, parts
added and subtracted, Select Object, brush and gradients, Cancel and undo, switching masks and
tools. Then the phone.

Built on the Mac (Dec 9), with, from the owner the same day: [ and ] step the brush's size (by a
quarter), ⇧[ and ⇧] its Feather (by 0.1), only while a brush is ready to paint (not for selecting
an object); the masks list in the order they were added (see Order again, M3).

#### The phone (plan, owner, Dec 9)

Today the phone has the mask chips, + for masks found in the photo, a status line with Show Mask
and ⋯, the sliders, the first part's edge only, and Face; no combining or drawing. The list's
order change is already there (`maskItems`, shared).

**Draw mode (owner):** brushing, selecting an object and **gradients** (owner: consistent) are
done in a draw mode: the editor's panel, tool row and top bar hide, the photo gets the screen
with the mask shown on it, and a bar at the bottom holds only the drawing controls. One finger
draws (paints, selects, drags a gradient's handles); two fingers zoom and pan. Proposed by Claude,
not yet confirmed: a new brush, object or gradient (+ or Add) goes straight into draw mode; an
existing one's part in the open strip has a Draw button (an object: Select Again); Done comes back
with the strip open on that part (a new object's mask: closed, as on the Mac); Cancel puts the
edit back as it was before drawing began (a new part or mask gone, an existing one's changes
undone). The bar: a brush's Paint/Erase, Size, Feather, the eye, Undo, Done; an object's
Add/Remove, Start Over, Cancel, Done (the Mac's bar); a gradient's Linear/Radial handles over the
picture, a radial one's Feather, Done.

Steps, each tried on the owner's phone before the next:
1. **The Selection strip** with found masks: the status line becomes the strip (summary, edge
   dot, eye, Edit); open, each part on a line with Invert and ✕, the tapped part's Choke and
   Feather (a radial gradient's Feather) under it, Add and Subtract (found masks). The ⋯ stays.
2. **Draw mode with gradients.**
3. **Brush** in draw mode (`BrushCanvas`, shared); its files kept with the photo as on the Mac.
   Built (Dec 9, not yet tried on the phone): one finger paints from touch-down (a dab without
   moving), a second finger zooming or panning takes the stroke back; the draw bar has Paint or
   Erase, Size and Feather (the Mac's ranges and first values, `MaskBrush.sizes`), remembered on
   the phone; the brush's ring under the finger, and mid-screen while Size or Feather slides. A
   brush part's Draw in the strip; Brush in + and Add/Subtract's Draw. An edit is written after
   its brush's file, never mid-drag (the Mac's rule; leaving mid-stroke ends it first). Cancel
   takes a stroke under way back. Both editors' strokes go through the kit's `BrushStrokes`.
   Undo and Redo Stroke (owner, Dec 9): beside Paint/Erase in the phone's draw bar and the
   Mac's brush controls; the part's strokes one at a time, while its brush is as the last left
   it; on the phone, those since drawing began; on the Mac, until another part's painted (⌘Z
   still undoes any step).
4. **Select Object** in draw mode (`SmartSelector` is iOS 27 too); matting timed on the phone
   against the 30 s ceiling, the selection kept unmatted if it can't be.
   Built (Dec 9, not yet tried on the phone): + and Add offer Select Object (its own section,
   iOS 27) and go straight into draw mode; an object's part in the strip has Select Again. A
   tap selects what's there (a finger moving under 10 pt is a tap); a stroke (22 pt wide, shown
   while painted) over something or around it selects that; with Remove, either leaves out. The
   draw bar: Add/Remove, Start Over, a hint ("Loading the selection model…" until the first
   select returns), Cancel, Done (not while Vision works). Done mattes (the Mac's
   `MaskSelected.matted`) with "Refining the edge…" over the picture; one that can't be matted is
   kept as selected. Each select and matte is timed in render.log ("object selected in", "object
   matted in", marked when over 30 s). The phone has no undo, so Start Over and Cancel are the
   way back.

### Smart select spike (Dec 8)

`SmartSelectProbeTests` on DSCF0003, 0267, 0575, 0659, 0765, 1737, 2063 and 2828; contact sheet
`build/smart-select/index.html`, figures in `build/smart-select/report.txt`. Mac (M2 Max,
macOS 27.2), each photo's reference decode at 1500 px. Per photo: a tap at each point of a 3×3
grid (accurate), the middle tap at each quality level, one request given a second tap
(included) then a third (excluded), and a box around the Subject mask.

- **Model:** revision 1 only. `assetStatus` was `notReady`; `downloadAssets()` took 56 s the
  first time. In later runs `assetStatus` still read `notReady` at the start and
  `downloadAssets()` returned in 4 ms. Runs on the GPU (the only compute device listed).
- **Time:** the first call in a run 5.4–5.9 s; every later tap 75–96 ms, at any quality level.
  On a request already performed, an added included or excluded point 13–18 ms.
- **Output:** a mask the size of the input picture (1500×1000), one-channel 16-bit float, with
  soft values: hair strands on DSCF0003 come through partly (raw mask
  `DSCF0003-mask-middle.jpg`); a faint glow around the boy on DSCF0765; parts of the mug and the
  sunglasses on DSCF0003 below full. Confidence 0.04–1.00; after added points it reads 0.00.
- **What a tap selects** (from the sheet): one person in a group (DSCF0765, DSCF0575), a mug
  (DSCF0003), the sky (DSCF1737). Taps on featureless ground or wall selected under 2 % with
  confidence mostly below 0.5.
- **Added points:** on DSCF0003, a tap on the face (the person, 42 %), plus one on the hair
  (40 %), then one excluding the mug (37 %): the mug left the selection.
- **Quality levels:** where the middle tap selected more than 1 %, balanced and fast matched
  accurate at IoU 0.91–0.99 (thresholded at a half).
- **Box around the Subject mask:** IoU with the Subject 0.92 (DSCF0003), 0.98 (0267), 0.83
  (0659), 0.51 (2063). On DSCF0575 and DSCF0765 the Subject is a group covering 66 % and 50 %
  and the box nearly the whole frame (1500×928, 1000×1410): the selection was the backdrop and
  the far side (IoU 0.00, confidence 0.45 and 0.04).
- Not measured: the phone, the download's size, whether the same taps give the same mask on
  another run or device.

## Rendering performance

Baked masks take the costly mask work out of the moments the editor repeats most.

**Today** (code as of Dec 6):

- Masks are fitted to each decode: people, skin and subject by edge-preserving upsample,
  scene regions by `GuidedMask`'s colour fit, then `SkyRange` / `WindowMask`, then minus the
  person (`EditRenderer.MaskLayers`). `HeldMaps` keeps the fitted maps only as long as that
  decode (`PhotoEngine.replaceHeld`, `ZoomedRender.decode`).
- A new decode comes with any change to total exposure, white balance or noise
  (`EditSettings.sameDecode`), so each of those **fits every mask again**.
- While one of those sliders is dragged, `PhotoEngine` approximates the decode and passes
  `maps = nil`: with masks in use, **every drag frame fits every mask from scratch**.
- Zoom: each new area or scale is a new decode with new `HeldMaps`. First zoomed render about
  250 ms, later ones 75–125 ms (DSCF0765 on the Mac, `HeldMaps` comment): mostly the fitting.
- Each region's adjustment is computed over the whole frame and blended by its mask
  (`blend(adjust(…), over:, mask:)`), even when the mask is one face. Detail in masks: 0.48 s
  against 0.16 s without, on a full 16 MP frame on the Mac (`docs/NOISE-PLAN.md`).

**After:**

1. **Preview: no fitting per frame.** The preview decodes at 1500 px, the reference size, so a
   baked mask *is* the preview's mask: no upsample, no guide. Dragging Exposure, white balance
   or noise reads one 8-bit map per region. The guide is kept as an intermediate only when local
   tone needs it (`filmFinish`), no longer for masks. Masks also stop following white balance
   (today's guide does, so edges shift a little).
2. **Zoom: one cheap upsample.** The colour fit, sky and window rules and the person
   subtraction are already baked, so the zoomed view runs one edge-preserving upsample of the
   baked mask against the zoomed decode. Optional: bake a 2× copy of small masks (faces, a small
   subject) so 100 % stays crisp with less upsampling; a few hundred KB each, in memory or
   stored (decide on measurement).
3. **Bounding boxes limit the work.** A mask whose box (plus reach) misses the zoomed area is
   skipped entirely. A region's adjusted picture is cropped to its mask's box before blending,
   so Core Image computes it only there: detail and Face Enhance on small subjects stop paying
   for the whole frame. Reach: `ZoomedRender.margin` (5 % of the long edge) covers the widest
   blur.
4. **Packing (later, on profiling).** `HeldMaps` notes four-channel maps read about a quarter
   faster but take four times the memory. Baked masks are 8-bit and the same size, so four
   *different* masks share one RGBA image: the speed without the memory. Further: one
   Core Image kernel applying every region's tone and colour from packed masks, instead of a
   blend per region.

Not faster: a mask's own adjustment sliders (the work around them is), and dragging a
refinement (a live resolve on the reference decode, only while editing that mask).

**Measured against** (record in P0, on the Mac and the phone): a drag frame of Exposure and of
white balance with masks in use; the first and later zoomed renders on a face-heavy area; a
full-frame render with detail in a small mask.

### Baseline (P0)

Measured with `RenderTimings` (`Editor/RenderTimings.swift`): on the Mac by
`RenderTimingsTests` (optimised build, `LIGHTSMITH_TEST_RAF=…/DSCF0765.RAF swift test -c release
-Xswiftc -enable-testing --filter RenderTimingsTests`), on the phone by the editor's ⋯ menu,
Time Renders (each line in render.log as "render timings: …"; the Dec 6 phone run also wrote
Documents/render-timings.txt, since removed). The edit is made by the probe, not taken
from the editor: Auto with its regions on the opened photo. Each figure is the median of 5 runs
after a warm-up (3 for the first zoomed render and panning; the whole frame, the mean of 2 after
one warm-up). Mask coverage, to pick the smallest, is measured at 1500 px. Preview renders
go through `PhotoEngine` at 1500 px with scopes off; zoomed ones through `renderDetail`. "No
masks" is the same edit with every region and Face Enhance off.

DSCF0765 (the beach, 9 faces; masks in use: background, buildings, greenery, ground, skin, sky,
subject, water; Face Enhance on). Mac: Mac14,5; phone: iPhone 16 (iPhone17,3), screen kept awake
and untouched during the run; both Dec 6.

| Measurement | Mac, ms | Phone, ms |
| --- | --- | --- |
| Reading, cold, until the masks are ready, pieces side by side (Mac: faces 2.49 s, people 0.40, scene 0.32, classes 0.22, subject 0.19, decode 0.10; phone: faces 3.34 s, scene 0.32, classes 0.23, people 0.20, decode 0.18, subject 0.14) | 2680 | 3600 |
| 1500 px decode held in memory (the reference decode's cost, less metering) | 68 | 97 |
| Preview, Contrast drag frame (held decode, masks held) | 28 | 39 |
| … no masks | 5 | 4 |
| Preview, Exposure drag frame (masks fitted each frame) | 46 | 81 |
| … no masks | 7 | 9 |
| Preview, white balance drag frame (masks fitted each frame) | 47 | 85 |
| … no masks | 7 | 9 |
| Preview, Exposure drag ends (new decode, masks fitted, exact) | 197 | 368 |
| … no masks | 121 | 136 |
| Zoomed over the faces (1250 × 1443 px), first render | 266 | 802 |
| … no masks | 91 | 114 |
| Zoomed, later render (Contrast changed) | 75 | 373 |
| … no masks | 11 | 11 |
| Zoomed, pan by a third (new decode) | 276 | 947 |
| … no masks | 89 | 150 |
| Whole frame 3264 × 4896, Texture and Clarity 0.3 in ground (0.4 % of the frame) | 1188 | 12854 |
| … without that detail | 1189 | 13522 |
| … no masks or Face Enhance | 39 | 170 |

The detail in the 0.4 % mask measured +49, −13 and −1 ms on three Mac runs, and −668 ms on the
phone: within the run-to-run spread of the whole-frame finish (phone runs, in order: warm-up
13579 with the detail; 12893, 12815 with it; 13158, 13887 without; 213, 127 with no masks).

### After M4a

The same harness and edit (`RenderTimingsTests` on the Mac, optimised build; Time Renders on the
phone, owner, render.log), DSCF0765, Mac14,5 and iPhone 16, Dec 6, one run each, against P0. The
drag rows' labels are now "masks in use".

| Measurement | Mac P0, ms | Mac M4a | Phone P0 | Phone M4a |
| --- | --- | --- | --- | --- |
| Preview, Contrast drag frame | 28 | 28 | 39 | 45 |
| Preview, Exposure drag frame | 46 | 27 | 81 | 37 |
| Preview, white balance drag frame | 47 | 27 | 85 | 37 |
| Preview, Exposure drag ends (new decode, exact) | 197 | 152 | 368 | 229 |
| … no masks | 121 | 121 | 136 | 148 |
| Zoomed over the faces, first render | 266 | 226 | 802 | 866 |
| … no masks | 91 | 90 | 114 | 108 |
| Zoomed, later render (Contrast changed) | 75 | 70 | 373 | 396 |
| Zoomed, pan by a third (new decode) | 276 | 251 | 947 | 858 |
| Whole frame 3264 × 4896, detail in ground | 1188 | 659 | 12854 | 5783 |
| … without that detail | 1189 | 663 | 13522 | 5718 |
| … no masks or Face Enhance | 39 | 34 | 170 | 174 |

Reading, cold, until the masks are ready (baking included): Mac 2628 ms (P0 2680), phone 3558
ms (P0 3600). Phone whole-frame runs, in order: warm-up 6337 with the detail; 6525, 5041 with it;
5325, 6111 without; 188, 159 with no masks. The zoomed later render holds every mask (396 ms
against 11 without masks), so on the phone what's left in the zoomed view isn't fitting: it's the
regions' adjusted pictures and blends, Face Enhance and the masks' detail over the area.

### Export (Dec 8)

- **Cause:** a full-size export (`EditRenderer.render` from the RAW) makes each map it lays (each
  mask, Face Enhance's parts, the base layer) in a render of its own before the picture; the
  decode wasn't held, and Core Image keeps no intermediates (`EditRenderer.context`), so each map
  decoded the RAW again (DSCF0765's Auto edit: 21 maps).
- **Fixed:** with masks, export holds the full-size decode in memory first (half floats, about
  128 MB on the X-T1), as the zoomed view holds its own. Same pixels.
- **Timings, decode held** (Time Renders' new export section: a full-size HEIC from the RAW, mean of 2 after a
  warm-up; DSCF0765, Auto with its regions, 9 faces, Face Enhance on):

  | Export | Mac14,5, ms | iPhone 16, ms (owner, Dec 8) |
  | --- | --- | --- |
  | Decode held (now) | 879 | 3960 |
  | Decode not held (before) | 1233 | 7191 |
  | No masks or Face Enhance | 235 | 406 |

- **Mac, where the 879 ms goes** (a probe, since removed): decode 114 ms; the 21 maps about
  270 ms (the matted masks enlarged plainly, 4–13 ms each; the rest along the picture's edges,
  15–45 ms each: Greenery, Water, Buildings, Ground, Skin, the base layer, Face Enhance's skin
  core and parts); the final render and HEIC about 500 ms. Face Enhance alone (no layers): maps
  158 ms, final render and HEIC 544 ms; its Hair (0.3 here) works over the whole frame, the rest
  within the faces' area. The layers alone, without Face Enhance: maps 209 ms, final 292 ms.
- The "whole frame" rows above don't go through export's path (no maps held, decode held): on
  the phone, the same run gave 6018 / 6457 ms there.
- Memory on the phone: the least available logged during the export section was about 2.0 GB
  (log lines between steps, not the peak).
- **Phone split (owner, Dec 8; Time Renders' export section in parts: decode held + maps +
  picture and HEIC, ms, mean of 2):**

  | Export | DSCF0765 (9 faces) | 9228767335 (one person, larger sensor) |
  | --- | --- | --- |
  | Whole edit | 3904 = 210 + 1167 + 2528 | 9568 = 545 + 1666 + 7358 |
  | Layers only | 1207 = 160 + 543 + 504 | 2511 = 556 + 1055 + 900 |
  | Face Enhance only | 1779 = 170 + 674 + 935 | 4053 = 576 + 918 + 2559 |
  | Face Enhance without Hair | 1257 = 179 + 559 + 518 | 1992 = 562 + 820 + 610 |
  | No masks or Face Enhance | 398 | 848 |

  The whole edit cost more than its layers and its Face Enhance apart (less the bare export):
  about 1.3 s more on DSCF0765, 3.9 s on 9228767335, nearly all in the picture's render. On the
  Mac, about 70 ms. Face Enhance's Hair (bands over the whole frame) and skin smoothing (blurs)
  read the picture several times, each read rendering every layer under it again.
- **Fixed:** at export, with Face Enhance's skin or Hair on, the picture is held in memory before
  Face Enhance (`EditRenderer.holdsPictureForFaces`, set by `render` from the RAW; not the
  editor's renders). Phone (owner, Dec 8), whole edit, mean of 2, with each run's peak:

  | Whole edit | DSCF0765 | 9228767335 |
  | --- | --- | --- |
  | Picture held (now) | 3190 ms; peak +576–594 MB, least left 1545 MB | 5316 ms; peak +757–782 MB, least left 844 MB |
  | Not held (before) | 3911 ms; peak +566–776 MB, least left 1472 MB | 9478 ms; peak +912–1089 MB, least left 713 MB |

  Holding it takes about 1 s on DSCF0765 (in "maps") and saves about 1.7 s in the render. The rest
  of that run: layers only 1214 ms, Face Enhance only 1673, without Hair 1147, no masks 382 on
  DSCF0765; 2341, 3655, 1909, 866 on 9228767335. Hair: about 0.5 s and 1.75 s. Mac: no change
  (1173 against 1082 ms, within the run's spread).

## Storage and sync

- New store records next to the item: `measurements` (the `PhotoMeasurements` JSON) and
  `mask/<hash>` files. `LibraryStore` gets `putMask` and `readMask` like `putVariantPreview`.
  Masks are written once and removed with the keeper, or when Regenerate has replaced that
  version and no undo step uses it (R6).
- Sizes: measured in M1 (below): a median of 198 KB per photo as PNG, 151 KB as HEIF.
- Baked masks: one file per refined or drawn layer per variant, same format and size range.
  A refinement change writes a new one (the old one goes when no variant or undo step uses
  it); dragging writes nothing until the drag ends.
- Gradients are parameters in `EditSettings` (bytes); brush strokes are baked into pixels.
- In memory, masks are 8-bit too (M1): person, skin, head skin and subject are `.L8`
  (`EditRenderer.maskImage`), as face parts already were; scene maps stay float at their grid.

### M2 results (Dec 6)

- **Record and files.** `PhotoMeasurements` (`Editor/PhotoMeasurements.swift`): generation
  (1, + 1 per Regenerate), when and on which device measured, the masks' snapshot without its
  planes (coverage, tones, faces, classes, scene error; its `MeasurementKey` kept as
  provenance), and each mask's `MaskFile` (hash, frame, crop box). Each mask is a grayscale PNG
  cropped to what's over 0 plus 8 px, named `<sha256>.png` from its frame, box and pixels; an
  all-0 mask has no file. The record is itself a file, `<sha256>.json`. `LibraryPhotoItem.measurements`
  holds only a `PhotoMeasurements.Ref` (generation, made, device, the record's file name):
  163 bytes in the item for DSCF0765, against 409 KB for the record (mostly face points) and
  810 KB for its 21 mask files.
- **Differs from the sketch above:** the record is a content-addressed file referred to from
  the item, not a separate store record; masks are keyed by kind ("person", "skin", "subject",
  "scene.<group>", "face.<part>"), with no per-mask id or version yet (M3); face parts are
  stored flattened at the picture's size, not as 512 px crops.
- **Store:** `LibraryStore.putMeasurementFile` / `readMeasurementFile` (written once, by name).
  Folder: `<name>.keepers/measured-<file>`, carried over when one frame filed under two days is
  merged. Drive: `Measurements/`, one file per name with `appProperties` key, file and kind,
  looked up by key and file anywhere in the library (two devices may each make the folder; not
  followed in the change feed; older apps ignore it). Memory store too. Outbox operation
  `putMeasurementFile`, sent in the background; the item's write waits until its measurement
  files are in the store. This device keeps copies in the catalog's `Measurements/`.
- **Sync rule:** `LibraryPhotoItem.filled(from:)` keeps, of every copy's reference, the latest
  generation, then the first measured, then the lowest device ID (`Ref.preferred`), on every
  merge path (`LibraryMerge.pickItem`). Measuring writes no new stamp, as camera details don't.
- **Never replaced by a model or system change:** saved masks load whatever the system, models
  or `ReferenceDecode.version` now (`EditMasks(restoring:)`, no key check). Only Regenerate
  replaces them.
- **Editor (iPhone library photos, Mac):** on open, `LightsmithLibrary.useSavedMasks` gives the
  reading the saved masks from this device's copies (`PhotoReading.use(savedMasks:)`), so
  neither the masks nor, when primed, Vision's people or the scene model run; opening never
  waits on the store. When the masks are first needed (`editorMasks`), copies missing here are
  fetched from the store; without saved masks the editor measures as before, saves them and
  uses the copy read back, as every other device and export will. The Mac's neighbour preload uses saved masks too. Photos opened from
  Apple Photos don't save masks. Auto still measures faces and subject itself (M6).
- **Export and previews from the original:** `LightsmithLibrary.masks(for:of:original:)` gives
  `RecipeRender` the saved masks; it measures (and saves) only for a keeper with none yet,
  previews on the preview queue and not while an editor is open. A variant's shared preview is
  versioned by its recipe and, when it uses masks, the saved masks' record, so changed masks
  make previews again on every device.
- **Regenerate Masks:** iPhone ⋯ menu and Mac Edit menu, library photos only. Measures again,
  saves generation + 1 for every variant; other devices take it on their next sync, and previews
  of variants using masks are made again. If it fails, the masks in use stay. Not undoable in
  M2. Replaced files stay in the store until the keeper is removed.
- **Tests:** `PhotoMeasurementsTests` (files come back byte for byte, an empty mask has no file,
  crops, the sync rule, a second device renders the same masks from the store and an export
  uses them without measuring, saved masks outlive a system/model/reference-version change,
  priming skips people and scene; DSCF0765's real masks come back exactly and render the same
  pixels read back twice; the item waits for its files; Regenerate makes previews again here
  and on the other device); `StoreContractTests.testMeasurementFilesAreWrittenOnceAndReadByName`
  on the memory, folder and Drive stores; `LightsmithLibraryTests.testMergingTwoDayFoldersKeepsMeasurementFiles`.
  Full kit suite: 524 tests, 0 failures (57 skipped: samples). Not yet run on a device.

### M1 results (Dec 6)

- **The reference decode** (`ReferenceDecode`): version 1, the photo's base exposure and tuned
  noise reduction, Neutral, as shot, 1500 px (`ReferenceDecode.settings(for:)`). `PhotoReading`
  measures the models' pieces (picture, faces, people, subject, scene, classes, masks) from it
  whatever its own settings: a reading for an edit that decodes otherwise (an old edit's base
  exposure, the edit's noise reduction) holds a second reading at the reference settings for
  those. `EditMasks` no longer carries the edit's base exposure; `EditMasks.measure` takes no
  exposure; `EditRenderer.render` keeps given masks whatever the edit (it measured again when
  the base exposure differed); the masks' snapshot is keyed on the reference decode's settings
  and `ReferenceDecode.version`. `ReferenceDecodeTests`: the models' picture is byte-identical for edits with another
  base exposure or noise reduction, and given masks are kept with another base exposure,
  Exposure, white balance or noise reduction.
- **8-bit masks** (`MaskDepthProbeTests`): the same Auto edit (regions and Face Enhance)
  rendered at 1500 px with 8-bit masks and, on main, with float ones. Values differing: DSCF0765
  0.48 %, DSCF3478 0.25 %, DSCF0934 0.02 %; none by more than 1 level of 255. Full kit suite: 510
  tests, 0 failures (53 skipped: samples).
- **Sizes** (`MaskSizeProbeTests`, all 41 samples): each mask 8-bit, cropped to what's over 0
  plus 8 px, PNG and HEIF (quality 1; HEIC won't take one channel, so from an RGB copy). HEIF
  read back differed from the crop by 0 levels on every mask.

  | Per photo | PNG | HEIF |
  | --- | --- | --- |
  | Median | 198 KB | 151 KB |
  | Largest (DSCF0575) | 853 KB | 659 KB |
  | Without people (11 masks: scene grids, subject) | 7–16 KB | 9–16 KB |

  | Per mask, median (largest) | Cropped raw | PNG | HEIF |
  | --- | --- | --- | --- |
  | Person (28) | 1153 KB | 65 (255) KB | 42 (195) KB |
  | Skin (28) | 631 KB | 82 (312) KB | 65 (290) KB |
  | Subject (31) | 688 KB | 37 (93) KB | 25 (65) KB |
  | Face part, each (181) | 57 KB | 1 (171) KB | 1 (123) KB |
  | Scene map at its grid (380) | 6 KB | under 1 (4) KB | 1 (5) KB |

  Face parts were measured flattened at the picture's size, not as the plan's 512 px crops.

## Attributes (metadata)

`PhotoAttributes`, measured once from the reference decode and saved in `PhotoMeasurements`:

- Lighting: the scene-light classes Auto uses (daylight, golden, blue hour, indoor lamp,
  candle, night, …) with their scores.
- Content: scene classes (`EditMasks.classes`), face count and sizes, subject coverage.
- The auto masks found, with their coverage and confidence (`SceneMask.coverage` and
  `confident`).
- Provenance: model fingerprints and system, as `MeasurementKey` has now.

Uses: Auto reads them instead of measuring; the library can filter on them later. None go into
exported files for now (owner, Dec 6; R4): decided again at M6.

## Migration

Existing edits were tuned against masks measured at their own base exposure. Measuring them
from the reference decode will move masked areas a little.

- **Accept the shift once** (owner, Dec 6; R2), with a note in the release: old edits get their
  masks from the reference decode like any photo. Its exposure is the photo's base exposure
  (R1), which today's masks are measured at, so the shift is only where an old edit's base
  exposure or noise reduction isn't the photo's.
- `MaskAdjustments` per `MaskRegion` become one `MaskLayer` per region in use, sourced from
  the matching auto mask, with no refinements. `.background` becomes Subject, inverted.

## Steps

| Step | What | Done when |
| --- | --- | --- |
| P0 | **Baseline timings** (Rendering performance, "Measured against") with `RenderLog` and the `PhotoReading` timings, Mac and phone. Also the reference decode's cost on the phone. | Numbers in this doc. |
| M1 | **Reference decode** and **8-bit masks.** Build the reference decode; measure masks from it; store them 8-bit; measure the real file sizes. | Masks don't change when Exposure, white balance or noise reduction move. The save-matches-preview tests pass with 8-bit masks. Sizes known. |
| M2 | **Persisted auto masks and attributes.** `PhotoMeasurements`, mask files, store records and sync. Editor and export load them instead of measuring. Regenerate (all). | Export of a masked edit doesn't measure. A second device shows the same masks. A model change doesn't change an existing edit. |
| M3 | **Mask layers in `EditSettings`.** Edit-version bump and migration from per-region adjustments (R2). The one resolver. Editor UI lists masks as items. Regenerate per mask. | Old edits open with every adjustment on the matching layer; masked areas may shift once (R2). Editor and export compare pixel-equal at the same size. |
| M4 | **Refinements and baked masks**: edges, luminance, colour, feather, choke; mask combinations; the resolver bakes, everything renders from baked masks. Split: M4a baked masks (done), M4b1 matted Sky and Windows and choke/feather, M4b2 learned matting for Subject and Person, M4bM model memory (one gate for every model call), M4b3 ranges ("M4b: refinements"), M4c combinations. | Export and a second device render from baked masks without the reference decode, pixel-equal to the editor at the same size. Refinements don't move with Exposure. Things and bright areas matted at half size, regions baked at 1500. **Performance 1 and 2:** no mask fitting in a drag frame or a preview render; the zoomed view does one upsample per mask. Drag frame and first zoomed render compared with P0. |
| P1 | **Bounding boxes** (Rendering performance, 3): skip masks outside the zoomed area; crop each region's adjusted picture to its box plus reach. | Same pixels as without (test). Detail-in-a-small-mask render compared with P0. |
| M5 | **Masks of selections** (Mac first; "M5: masks added by hand"). A mask combines selections: auto (the photo's), smart selections (Vision's `GenerateIterativeSegmentationRequest`, iOS 27, macOS 27: tap, box or scribble, more taps to include or exclude; matted when done), linear and radial gradients, and brushes; the last three belong to the mask. Steps: (1) masks of selections in `EditSettings`, old edits as one auto selection each; (2) gradients; (3) brush; (4) smart select; (5) the phone. Follow-up: a new variant starts with the refined Subject, Person, Sky and Windows. | Masks with any selections sync and export as made; old edits render unchanged. A device without iOS 27 renders and edits smart selections but can't make one. |
| M6 | **Attributes used**: Auto reads stored attributes; decide on XMP export (R4); library filters later. | Auto on a measured photo runs without measuring. |
| P2 | **2× baked copies** of small masks for zoom, if M4's numbers show the zoomed upsample still costs or 100 % edges look soft. | Measured against M4. |
| P3 | **Packed masks**, then one kernel for every region's tone and colour, if profiling after P1 shows the per-region blends matter. | Measured against P1; same pixels. |

## Open questions

Answered by the owner on Dec 6 (folded into the sections above):

- **R1** Exposure: the photo's base exposure, no correction (after the spike under "The
  reference decode"). On a `ReferenceDecode.version` bump with the
  old code gone: stored masks render as saved; editing a refinement resolves against the current
  decode; Regenerate offered, never forced.
- **R2** Migration: accept the one-time shift, with a note in the release.
- **R3** Refinements read the reference decode. Revisit only if ranges feel wrong in use.
- **R4** No attributes in exported files for now; decided again at M6.
- **R5** ~~A photo without its original on this device~~ Resolved by baked masks: it renders
  them as saved. Editing a mask's refinements there still needs the original (the reference
  decode), so mask editing is disabled until it's downloaded.
- **R6** Regenerate applies to every variant; the old version is kept only while an undo step
  uses it.
