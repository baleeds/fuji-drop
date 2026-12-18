# Claude's tools: masks and people

Dec 18, 2026. Claude's tools (docs/CLAUDE-MCP-PLAN.md) see and propose the whole-frame sliders
only: `list_controls` says "Masks, colour ranges, curves and per-person Portrait values aren't
included". This plan lets Claude read, preview and propose **mask adjustments** and **Portrait's
per-person values**, through the same gate, preview and proposal as today. Claude still never
changes the edit itself: the owner applies a proposal or dismisses it.

Draft for the owner's decisions: the open questions are at the end.

## What there is to work with

- **Masks** (docs/MASKS-PLAN.md): `EditSettings.layers: [Mask]`, each a list of selections (an
  auto mask, a gradient, a brush or a smart selection, added, subtracted or intersected), a name,
  and `MaskAdjustments` (the region's sliders, `MaskRegion.sliders`: Exposure, Highlights,
  Shadows, Contrast, Dehaze, Clarity, Texture, Sharpening, Saturation, Temperature, Tint, Lens
  Blur; Skin's Uniformity). A layer's id is stable (a found region's first layer has a fixed id,
  `Mask.regionID`). `EditMasks.coverage(region)` says how much of the picture each found region is.
  Each mask also has its wheels and colour ranges (`colorGrading`, `colorStudio`): not in this plan.
- **People** (docs/PER-PERSON-PLAN.md): `settings.portraitFaces(found:source:)` lists the faces
  as the strip shows them, largest first, each with its `FaceKey`, its square in the finished
  picture (normalized, top-left origin: a ready-made `render` region) and whether it has
  overrides. Values are read and set per `PortraitControl` with `value(_:person:)` and
  `setValue(_:_:person:)` (nil person: All).
- **The proposal** carries `[(control: EditControl, value: Double)]`, and `EditControl` is a name,
  range, readout and a `get` and `set` on `EditSettings`. Preview, propose, the panel's
  from → to and Apply all go through `EditControls.apply`.

## The idea: every slider is an `EditControl`

A mask's slider and a person's slider are made as `EditControl`s on the fly, their `get` and
`set` addressing one layer (by id) or one person (by `FaceKey`). Then `preview_changes`,
`propose_plan`, the panel and Apply need almost no new code: they already take controls.

- **A change names where it applies.** `changes` items gain two optional fields:
  `{name, value, mask?, person?}`. No `mask` and no `person`: the whole-frame slider, as now.
  - `mask`: a layer's id from `list_masks`, **or a found region's name** ("Sky") meaning its
    plain layer (`layerIndex(region)`), which the proposal adds if the edit has none
    (`addLayer`), as a person's first Person value adds the People layers today.
  - `person`: a face's number from `list_people` (1 = largest), or "all". With a person, `name`
    is a Portrait slider (Person's, Skin's, or Face Enhance's).
  - `mask` and `person` together are refused.
- **Names Claude reads back** and the panel shows: "Sky · Exposure", "Person 2 · Smooth Skin".
  The panel groups changes under the mask or person, after the whole-frame sections.
- **Faces are keyed, not numbered, once read.** The number is resolved to a `FaceKey` when the
  change is parsed, so the proposal still points at the same face if the strip's order shifts.
- **Unknown masks, people or sliders are refused before the owner is asked**, as unknown
  slider names are now. A slider the region doesn't offer (`MaskRegion.sliders`) is refused too.

## New read tools

| Tool | Gives |
| --- | --- |
| `list_masks` | The edit's layers in render order: id, title, what its selections are ("Sky − Person", inverted, drawn), Choke and Feather, and each slider's value and range (only the region's sliders). Then the regions found in this photo that have no layer yet, with their coverage (% of the picture), which a change can name to add. Whether masks are still being found |
| `list_people` | The faces in the strip, largest first: number, region (the strip's square, ready for `render`), whether they have values of their own, and with `values` each Portrait slider's All value and theirs where it differs. Says when people couldn't be told apart (All only) |

`get_photo` keeps its counts and adds the number of faces in the strip.

**Seeing a mask.** `render` gains `show_mask: <layer id or region>`: the picture with that mask's
coverage as the editor's overlay shows it (its colour at half opacity), so Claude can check what
a mask covers before adjusting it. People's masks (`person: n`) show that person's share, as the
eye does with one person selected.

## In the editor

- **The proposal panel** lists the whole-frame changes by section (as now), then one heading
  per mask ("Sky", "Mask 3 (new)") and per person (the strip's square beside "Person 2").
- **Applied, it's one undo step** (`.claude`), masks added with it.
- **While a proposal shows**, the Masks and Portrait tabs are covered as the others are
  (`coversTabs`); a person-only proposal could select that person on the strip so the picture
  zooms to them. (Question 4.)

## Build order

1. **People, read and propose.** `list_people`; `person` on changes; per-person `EditControl`s;
   panel grouping. Smallest step: the values model and face list already exist.
2. **Masks on existing layers.** `list_masks`; `mask` by id; per-layer `EditControl`s.
3. **Adding a found region's layer** from a change (`mask: "Sky"`).
4. **`render` with `show_mask`** (and a person's share).
5. Docs: CLAUDE-MCP-PLAN.md's tool table and "Not yet"; the server's `instructions`.

Tests at each step: the controls' get/set round-trip on a layer and a person, refusals before
the gate, a proposal adding a layer applies as one step and undoes whole.

## Open questions (owner)

1. **Adding masks.** Can Claude propose new masks? Options: (a) only adjust layers that exist;
   (b) also add a found region's plain layer (Sky, Subject, Background, People…) — this plan's
   default; (c) also place gradients (linear: two points; radial: centre, radii, angle,
   feather), given in finished-picture coordinates and converted to the decode's. Brush and
   smart selection stay the owner's in every option.
2. **Mask edges.** Should Claude be able to change Choke and Feather, or invert a mask? Or only
   the sliders?
3. **Mask colour.** Leave each mask's wheels and colour ranges out for now (as the whole frame's
   are)?
4. **People in the panel.** Should a proposal that touches one person select them on the strip
   (zooming to their face) when the owner opens Portrait, or leave the strip as it is?
5. **All vs a person.** When Claude sets a person's value equal to All's, it's no override (as in
   the editor). Fine to report that to Claude as "follows All", or should Claude be told to set
   All instead?
6. **Read-only first?** Ship `list_masks`, `list_people` and `show_mask` before any proposal
   touches them, to see how Claude uses them?
