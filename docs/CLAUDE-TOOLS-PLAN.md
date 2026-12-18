# Claude's tools: masks and people

Dec 18, 2026. Claude's tools (docs/CLAUDE-MCP-PLAN.md) see and propose the whole-frame sliders
only: `list_controls` says "Masks, colour ranges, curves and per-person Portrait values aren't
included". This plan lets Claude read, preview and propose **mask adjustments** and **Portrait's
per-person values**, through the same gate, preview and proposal as today. Claude still never
changes the edit itself: the owner applies a proposal or dismisses it.

Owner's decisions (Dec 18) are under "Decided"; what's still open is at the end.

## Decided (owner, Dec 18)

- **Start simple.** Claude moves sliders on masks; it doesn't make or reshape them. No brush or
  smart selection, and no Choke, Feather or Invert on any mask. (Adding a found region's plain
  layer, as a slider change on "Sky" does, is the one structural change; gradients are later.)
- **Mask colour** (wheels, ranges) stays out for now, as the whole frame's does.
- **No zoom for Claude's people.** A proposal touching a person doesn't select them on the strip
  or zoom the picture.
- **Claude is told how people work:** each person's slider follows All's unless it's overridden
  for them (`list_people` and the tools' `instructions` say so).
- **Conflicts are cleaned up before the proposal is shown**, not refused (below, "Cleanup").
- **Claude needs an easy way to name a person** ("the boy on the right"): below, "Naming a
  person".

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
- **Cleanup before it's shown.** The proposal is normalized once, as Apply would make it: every
  whole-frame and All change first, then each person's; then any person's value equal to All's
  final value becomes "follows All" (the override cleared, `clearOverride`), and a change that
  ends where it started is dropped. So "All Exposure +0.3, Person 2 Exposure +0.3" shows as All's
  change alone; if Person 2 had their own Exposure, the panel shows it cleared ("Person 2 ·
  Exposure: own → follows All"). Claude's tool result reads back the cleaned list, so it learns
  what happened.
- **Faces are keyed, not numbered, once read.** The number is resolved to a `FaceKey` when the
  change is parsed, so the proposal still points at the same face if the strip's order shifts.
- **Unknown masks, people or sliders are refused before the owner is asked**, as unknown
  slider names are now. A slider the region doesn't offer (`MaskRegion.sliders`) is refused too.

## Naming a person

Claude sees "the boy on the right needs to be brighter" in a render; it must turn that into a
person it can name in a change, cheaply and without guessing. Three ways, best first:

1. **Numbers on the picture** (recommended, the main way). `render` (and `preview_changes`)
   gain `label_people: true`: each face in the strip gets its number drawn beside it (a small
   tag, the strip's order, 1 = largest), on Claude's copy only, never the owner's view. Claude
   already renders to judge the photo, so the same call says "the boy on the right is 3". No
   coordinates to estimate, which is where a model's reading of a picture is weakest: two children
   side by side would be easy to mix up by position, hard to mix up by a number on each.
2. **Positions in `list_people`**, for text-only reasoning and as a check: each person's face
   centre and box and their body's box (`PeopleSplit`'s share, `covered`), in the finished
   picture's 0–1 coordinates (as `region` takes them), and a rough place in words ("right
   third, middle") and their size rank.
3. **A point** (maybe later): `person: {x, y}` meaning whoever's share is largest there. Fewest
   calls, but it relies on Claude placing a point on the right body; refused where no one's share
   is clear, and the result names the person (number and face box) it picked.

Whichever way it's named, the owner can check it: the proposal panel shows each person's square
(the strip's crop) beside their changes, so a change to the wrong child is plain to see before
Apply. (A label tells Claude who; the panel tells the owner.)

## New read tools

| Tool | Gives |
| --- | --- |
| `list_masks` | The edit's layers in render order: id, title, what its selections are ("Sky − Person", inverted, drawn), Choke and Feather, and each slider's value and range (only the region's sliders). Then the regions found in this photo that have no layer yet, with their coverage (% of the picture), which a change can name to add. Whether masks are still being found |
| `list_people` | The faces in the strip, largest first: number, region (the strip's square, ready for `render`), face and body boxes and a place in words ("Naming a person"), whether they have values of their own, and with `values` each Portrait slider's All value and theirs where it differs. Says that a person's slider follows All's unless it's their own, and when people couldn't be told apart (All only) |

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
  (`coversTabs`). The strip's selection and the zoom stay as they are.

## Build order

1. **People, read and propose.** `list_people`; `render`'s `label_people`; `person` on changes;
   per-person `EditControl`s; the cleanup; the panel's people with their squares. Smallest step:
   the values model and face list already exist.
2. **Masks on existing layers.** `list_masks`; `mask` by id; per-layer `EditControl`s.
3. **Adding a found region's layer** from a change (`mask: "Sky"`).
4. **`render` with `show_mask`** (and a person's share).
5. Docs: CLAUDE-MCP-PLAN.md's tool table and "Not yet"; the server's `instructions`.

Tests at each step: the controls' get/set round-trip on a layer and a person, refusals before
the gate, a proposal adding a layer applies as one step and undoes whole.

## Open questions (owner)

1. **Gradients later?** Claude placing a linear or radial gradient (two points; centre, radii,
   angle), in finished-picture coordinates converted to the decode's. Left out of this round.
2. **Naming a person:** numbers on the render as the main way, positions in `list_people` as
   the check; a point (`{x, y}`) only if those prove clumsy?
3. **Read-only first?** Ship `list_masks`, `list_people` and the labels before any proposal
   touches them, or all of step 1 together?
