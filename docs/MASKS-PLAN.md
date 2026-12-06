# Masks

Written Dec 6, 2026. A revamp of masks: masks become **first-class items saved with the
photo**, measured once from a fixed **reference decode**, refined with editable steps,
and rendered **the same in the editor and in export**. Models supply **starting values that
persist** with an edit; they are not re-run behind its back.

Read `docs/AUTO-PLAN.md` (Auto writes mask values) and `docs/KEEPERS-LIBRARY-PLAN.md`
(variants, sync, export) first.

## Status

Plan only. Nothing built.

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
| Reference exposure | **Metered**: normalised so the picture's midtone hits a target, not the camera's exposure. A shot 3 stops dark still gives the models a normal picture (`PhotoReading` already notes that dark, flat decodes give worse masks). Still deterministic per photo. |
| Ownership | **Auto masks belong to the photo (keeper)**: one set shared by every variant. **Drawn masks and all refinements belong to the edit (variant).** A variant refers to auto masks by id. |
| Persistence | An auto mask is stored once, with the model version that made it. A new model or iOS version **never** replaces it. Only **Regenerate** (per mask or all) does, and it writes a new mask version. Variants opt in to the new version, so other variants don't change under the user. |
| What refinements read | The **reference decode**, not the current render, when they're resolved. A luminance range keeps selecting the same pixels when Exposure moves. This is what keeps export identical to the editor. |
| Exactness | A mask is **source pixels + a list of refinement steps** (what the user edits) **+ the baked result** (what renders). Each step is a deterministic function of (mask, reference decode). When a mask's steps change, the editor resolves them once and saves the result as a **baked mask**. Everything that renders (the editor's preview, zoomed view, variant previews, export, other devices) loads the baked mask: the same pixels, never recomputed. |
| Baked masks | Saved per variant at the reference size, content-addressed like auto masks. A layer with no refinements and no drawing needs none: its auto mask is already the baked mask. **Brush strokes bake** into the layer's pixels (nobody edits a stroke parametrically); gradients and the other steps stay as parameters, and the baked mask is rebuilt from them. |
| Resolution | Stored and baked at the reference size (1500 px long edge, as `EditAnalysis.decodeLongEdge` now). Larger outputs upsample the baked mask the same way in the zoomed editor and in export: **guided by the picture being rendered** when the original is there, bilinear when it isn't (a preview-only device renders at preview size anyway). Check in M4 how much softer an edge refinement baked at 1500 px looks at full size than one run at full size. |
| Storage | **8-bit grayscale, cropped to its bounding box plus a soft margin, compressed (PNG, or HEIF if it proves smaller)**, with the box in reference-decode coordinates. Scene maps stay at their 96×64 grid. Face parts are stored as their 512 px crops and transform, before flattening. |
| Derived masks | **Not stored.** Background = inverse of Subject, as now (`EditRenderer.swift:499`). Any mask that's a combination of others (invert, intersect, subtract) is stored as the combination. |
| Sync | Mask files are **content-addressed** (named by their hash), written once and never changed. Records refer to the hash, so two devices measuring the same photo can't produce conflicting files, only duplicate ones. |
| Attributes | Per photo, measured once from the reference decode: lighting, scene classes, faces, the auto masks found and their coverage. This is `MeasurementSnapshot` made persistent and re-keyed to the reference decode. |
| Starting values | Auto and the model-driven defaults write **plain settings** into the edit, as Auto already does (`docs/AUTO-PLAN.md`). An edit never changes because a model changed. Re-running Auto is the user's choice. |

## The reference decode

- Built from the RAW with **as-shot white balance**, the **default noise reduction**, no user
  sliders, and an exposure that brings the picture's metered midtone to a target (choice of
  target and meter: R1). Size: 1500 px long edge.
- It has its own version, `ReferenceDecode.version`. Bump it only when the decode itself
  changes. A bump doesn't touch masks already stored: they keep the version they were made
  from, and the reference decode for an old version is rebuilt with that version's code where
  it still exists. Otherwise the user is offered Regenerate (R1).
- Not stored. It's rebuilt from the RAW when needed (about a second's decode, unmeasured),
  so storage only pays for masks and attributes. A photo with no original on this device
  shows its stored masks, but refinements that read the reference decode can't be
  re-resolved without it (R5).

## Data model

Sketch. Names aren't final.

```swift
/// Per photo (keeper), synced as a record next to the item.
struct PhotoMeasurements: Codable {
    var reference: ReferenceDecode.Key   // decode version, metered exposure, size
    var attributes: PhotoAttributes      // lighting, scene classes, faces, coverage, …
    var autoMasks: [AutoMask]            // every version kept while a variant uses it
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
    var source: MaskSource               // .auto(id, version) | .drawn(DrawnMask) | .combined(op, [ids])
    var refinements: [Refinement]        // applied in order
    var inverted: Bool
    var adjustments: EditSettings.MaskAdjustments   // as now
}

enum Refinement: Codable {
    case edges(radius: Double, strength: Double)     // guided filter against the reference
    case luminance(range: ClosedRange<Double>, feather: Double)
    case colour(hue: Double, width: Double, feather: Double)
    case feather(radius: Double)
    case choke(amount: Double)                        // grow or shrink
    case brush(BrushStrokes)                          // add / subtract, drawn
}
```

`EditSettings.masks: [MaskLayer]` replaces the per-`MaskRegion` `MaskAdjustments`. It's an
edit-version bump: 16 → 17 or later, whatever's current when this lands.

## Rendering

Two paths: **resolving** (editing a mask) and **rendering** (everything else).

```
resolve(layer) =                       // only when a layer's source or steps change
    source pixels (auto mask; or the layer's baked strokes; or the combination)
    → each refinement in order, reading the reference decode, at the reference size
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

## Storage and sync

- New store records next to the item: `measurements` (the `PhotoMeasurements` JSON) and
  `mask/<hash>` files. `LibraryStore` gets `putMask` and `readMask` like `putVariantPreview`.
  Masks are written once and removed only with the keeper, or when no variant uses that
  version.
- Size estimate (not measured): an 8-bit 1500 × 1000 map is 1.5 MB raw. Cropped and
  compressed, these maps are mostly flat, so I expect about 50–200 KB each, and a few hundred
  KB per photo with people, a subject and some face parts. Measure this in M1.
- Baked masks: one file per refined or drawn layer per variant, same format and size range.
  A refinement change writes a new one (the old one goes when no variant or undo step uses
  it); dragging writes nothing until the drag ends.
- Gradients are parameters in `EditSettings` (bytes); brush strokes are baked into pixels.
- In memory, keep masks as 8-bit too. Today person and subject are float maps (`.Lf`, 6 MB
  each at 1500 × 1000). Check in M1 that 8 bits makes no visible difference as blend weights,
  using the save-matches-preview tests.

## Attributes (metadata)

`PhotoAttributes`, measured once from the reference decode and saved in `PhotoMeasurements`:

- Lighting: the scene-light classes Auto uses (daylight, golden, blue hour, indoor lamp,
  candle, night, …) with their scores.
- Content: scene classes (`EditMasks.classes`), face count and sizes, subject coverage.
- The auto masks found, with their coverage and confidence (`SceneMask.coverage` and
  `confident`).
- Provenance: model fingerprints and system, as `MeasurementKey` has now.

Uses: Auto reads them instead of measuring; the library can filter on them later; export can
write a few to XMP (R4).

## Migration

Existing edits were tuned against masks measured at their own base exposure. Measuring them
from the reference decode will move masked areas a little.

- **Decision needed (R2):** either accept the shift once, with a note in the release, or the
  first time an old edit opens, measure its masks the old way (at its base exposure), store
  them as its auto masks, and freeze them like any other.
- `MaskAdjustments` per `MaskRegion` become one `MaskLayer` per region in use, sourced from
  the matching auto mask, with no refinements. `.background` becomes Subject, inverted.

## Steps

| Step | What | Done when |
| --- | --- | --- |
| P0 | **Baseline timings** (Rendering performance, "Measured against") with `RenderLog` and the `PhotoReading` timings, Mac and phone. Also the reference decode's cost on the phone. | Numbers in this doc. |
| M1 | **Reference decode** and **8-bit masks.** Build the metered decode; measure masks from it; store them 8-bit; measure the real file sizes. | Masks don't change when Exposure, white balance or noise reduction move. The save-matches-preview tests pass with 8-bit masks. Sizes known. |
| M2 | **Persisted auto masks and attributes.** `PhotoMeasurements`, mask files, store records and sync. Editor and export load them instead of measuring. Regenerate (all). | Export of a masked edit doesn't measure. A second device shows the same masks. A model change doesn't change an existing edit. |
| M3 | **Mask layers in `EditSettings`.** Edit-version bump and migration from per-region adjustments (R2). The one resolver. Editor UI lists masks as items. Regenerate per mask. | Old edits open and render as before (within the chosen tolerance). Editor and export compare pixel-equal at the same size. |
| M4 | **Refinements and baked masks**: edges, luminance, colour, feather, choke; mask combinations; the resolver bakes, everything renders from baked masks. | Export and a second device render from baked masks without the reference decode, pixel-equal to the editor at the same size. Refinements don't move with Exposure. Baked-at-1500 edge softness at full size measured and accepted. **Performance 1 and 2:** no mask fitting in a drag frame or a preview render; the zoomed view does one upsample per mask. Drag frame and first zoomed render compared with P0. |
| P1 | **Bounding boxes** (Rendering performance, 3): skip masks outside the zoomed area; crop each region's adjusted picture to its box plus reach. | Same pixels as without (test). Detail-in-a-small-mask render compared with P0. |
| M5 | **Drawn masks** (Mac first): brush, linear and radial gradient, then brush refinement on any mask. | Drawn masks sync and export as drawn. |
| M6 | **Attributes used**: Auto reads stored attributes; optional XMP export (R4); library filters later. | Auto on a measured photo runs without measuring. |
| P2 | **2× baked copies** of small masks for zoom, if M4's numbers show the zoomed upsample still costs or 100 % edges look soft. | Measured against M4. |
| P3 | **Packed masks**, then one kernel for every region's tone and colour, if profiling after P1 shows the per-region blends matter. | Measured against P1; same pixels. |

## Open questions

- **R1** The reference decode's metering: what target midtone and which meter (whole frame,
  centre-weighted, or the subject meter Auto uses). What to do with stored masks when
  `ReferenceDecode.version` changes and the old code is gone.
- **R2** Migration: accept a small one-time shift in old masked edits, or measure them the old
  way once and freeze that.
- **R3** Refinements reading the reference decode (chosen) vs. the current render. Revisit if
  luminance ranges feel wrong after big exposure changes.
- **R4** Which attributes, if any, go into exported files' XMP, and under what namespace.
- **R5** ~~A photo without its original on this device~~ Resolved by baked masks: it renders
  them as saved. Editing a mask's refinements there still needs the original (the reference
  decode), so mask editing is disabled until it's downloaded.
- **R6** Keep every auto mask version a variant uses, or ask before regenerating if other
  variants still use the old one.
