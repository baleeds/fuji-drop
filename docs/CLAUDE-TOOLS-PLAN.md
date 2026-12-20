# Claude's tools: masks and people

Dec 18, 2026. Claude's tools (docs/CLAUDE-MCP-PLAN.md) see and propose the whole-frame sliders
only: `list_controls` says "Masks, colour ranges, curves and per-person Portrait values aren't
included". This plan lets Claude read, preview and propose **mask adjustments** and **Portrait's
per-person values**, through the same gate, preview and proposal as today. Claude still never
changes the edit itself: the owner applies a proposal or dismisses it.

Owner's decisions (Dec 18) are under "Decided"; what's still open is at the end.

## As built (Dec 19)

The tools and the model, with a first, plain panel; the panel's look is to be refined to the
mockup (`docs/mockups/claude-proposal.html`).

- **Kit** (`LightsmithKit/MCP/ClaudePlan.swift`): `ChangeTarget` (whole, a layer by id, a found
  region, All, a person by number and `FaceKey`), `ProposalCard` (a section, a mask, All, a
  person; grouped Whole Picture, Masks, People), `TargetedChange`, and `ClaudePlan`, which makes
  the changes in order (people last), drops changes that change nothing, reports each row (from →
  to, own before and after, adds a mask) and leaves out unchecked cards. `EditControls.mask` and
  `EditControls.portrait` make the controls; `ClaudeMasks` and `ClaudePeople` describe them for
  Claude; `MCPImages.labelled` draws the numbers. Tests: `ClaudePlanTests`.
- **Tools** (`ClaudeTools.swift`): `list_masks`, `list_people`; `mask` and `person` on changes
  (names checked before the owner is asked, targets resolved once the photo is read);
  `label_people` on `render` and `preview_changes`; `get_photo` gives `people` and
  `lastProposalLeftOut`.
- **Editor** (`MacEditorModel`, `ClaudeProposal.swift`): `proposalExcluded` (cards left out;
  the picture follows at once); Apply makes the checked cards, and the outcome is `partly
  applied` with the cards left out. The panel: a summary line, then cards by group, each with a
  checkbox, a New tag for a mask Apply adds, rows with an "own" tag or "follows All"; Apply says
  "Apply 7 of 9 Changes".
- **Measuring through a mask or a person (Dec 19, owner: build before the panel's look):** below,
  "Measuring a mask or a person". Kit: `ScopeTarget`, `WeightedScopes`,
  `MaskOverlay.coverage(of:person:)`; tests `WeightedScopesTests`. Tools: `targets` on
  `get_scopes` and `preview_changes`.
- **From a working session's feedback (owner, Dec 19: build these, and stock and crop):**
  - *Refused, not silent.* `ClaudePlan.resolve` refuses a mask or person change while the masks
    are being found or when they couldn't be, All's Portrait sliders with no people found, and a
    person when the photo has no split of its people (`PeopleSplit`; without one their own values
    don't render, `PortraitPasses`). `preview_changes` and `propose_plan` then measure each mask's
    and person's coverage of the finished picture (the editor's overlay made alone) and refuse one
    covering none (under 0.05 %); a preview reads the coverages back ("Reach: Sky 31 % of the
    picture, Person 3 2.1 %").
  - *`neutral_white_balance`* {x, y} in the finished picture: the Temperature and Tint the
    white balance dropper would set there (`EditRenderer.neutralWhiteBalance`), not applied.
  - *`by`* on a change, instead of `value`: added to the slider's value as it is when resolved.
  - *Directions in Portrait's help* (from the masks' help: Skin Tint "negative greener, positive
    more magenta"), and `list_people` with `values` gives each slider's help.
  - *Film stock.* `list_stocks` (the Stock tab's choices: film, refined, imported looks; which is
    current); `stock` on `preview_changes` and `propose_plan`, made first, as the Stock tab
    makes it (`StockChoice.applied`: its grain, halation and Intensity). Its card, Film Stock,
    lists "Classic → Portra 400" and each slider the stock moved, marked as the stock's own.
  - *Crop.* `crop` on both: "none", or a rectangle in the uncropped picture as it's turned
    (`EditSettings.shownCrop`; `render` with `uncropped` shows it) and/or an aspect (width:height
    or "original"), trimmed about its centre (`AskedCrop`). Its card, Crop, lists "Whole picture,
    6000×4000 → 3200×4000 (4:5)". `get_photo` gives the crop the same way.
  - Not built: noise reduction for Claude, several variants in one preview, drawn masks.
  Tests: `ClaudePlanTests` (refusals, `by`, stock rows, crop by aspect and rectangle).
- **The panel's look (owner, Dec 19: tidy it, faces on people's cards; no hover marks):** chips
  for the summary; each card a checkbox, an icon (the section's or mask's symbol, the film strip,
  the crop) and its title; a person's card their face cropped from the picture as it shows
  (`MacEditorModel.shownFaces`, as Portrait's strip crops it) with their number, All's up to four
  faces tiled; rows in columns, name, from, → to; the stock's sliders and "follows All"
  secondary; a value kept to its range dotted. Cards fold by their chevron, folded showing
  "N changes"; a proposal of more than 8 rows opens with only each group's first card unfolded.
  Hover marks and the summary's buttons aren't built.

## Decided (owner, Dec 18)

- **Start simple.** Claude moves sliders on masks; it doesn't make or reshape them. No brush or
  smart selection, and no Choke, Feather or Invert on any mask. (Adding a found region's plain
  layer, as a slider change on "Sky" does, is the one structural change; gradients are later.)
- **Mask colour** (wheels, ranges) stays out for now, as the whole frame's does.
- **No zoom for Claude's people.** A proposal touching a person doesn't select them on the strip
  or zoom the picture.
- **Claude is told how people work:** each person's slider follows All's unless it's overridden
  for them (`list_people` and the tools' `instructions` say so).
- **Cards can be unchecked**, and the picture follows at once ("The proposal panel").
- **Ships at one time**: the read tools, labels and proposals for masks and people together.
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

## Naming a person (owner, Dec 18: numbers)

Claude sees "the boy on the right needs to be brighter" in a render; it must turn that into a
person it can name in a change, cheaply and without guessing.

- **Numbers on the picture.** `render` and `preview_changes` gain `label_people: true`: each
  face in the strip gets its number drawn beside it (a small tag), on Claude's copy only, never
  the owner's view. Claude already renders to judge the photo, so the same call says "the boy on
  the right is 3", and the change says `person: 3`. No coordinates to estimate, which is where a
  model's reading of a picture is weakest.
- **The number is the strip's.** The strip calls a face "Person \(index + 1)" (its index in the
  masks' faces, largest first); Claude's tag, `list_people` and the proposal panel use that same
  number, so a face cropped out of the strip leaves a gap rather than renumbering the rest.
- **Not by position** (owner, Dec 18: fragile). No boxes in words, no `{x, y}` point.
- **The owner checks it in the panel**: each person's changes sit under their face's crop and
  number, and hovering them marks that face on the picture ("The proposal panel"). A label tells
  Claude who; the panel tells the owner.

## New read tools

| Tool | Gives |
| --- | --- |
| `list_masks` | The edit's layers in render order: id, title, what its selections are ("Sky − Person", inverted, drawn), Choke and Feather, and each slider's value and range (only the region's sliders). Then the regions found in this photo that have no layer yet, with their coverage (% of the picture), which a change can name to add. Whether masks are still being found |
| `list_people` | The faces in the strip, largest first: number, region (the strip's square, ready for `render`), whether they have values of their own, and with `values` each Portrait slider's All value and theirs where it differs. Says that a person's slider follows All's unless it's their own, and when people couldn't be told apart (All only) |

`get_photo` keeps its counts and adds the number of faces in the strip.

**Seeing a mask.** `render` gains `show_mask: <layer id or region>`: the picture with that mask's
coverage as the editor's overlay shows it (its colour at half opacity), so Claude can check what
a mask covers before adjusting it. People's masks (`person: n`) show that person's share, as the
eye does with one person selected.

## The proposal panel

Today it's a reason, Show Your Edit, then rows ("Exposure +0.00 EV → +0.30 EV") under section
headings. With masks and people a proposal can touch a dozen sliders in five places; a flat list
stops reading. New elements, kept to what the panel already looks like (`OverTabsPanel`,
`SectionHeader`, Claude's orange):

- **A summary line under the reason**: "4 sliders · 2 masks · 3 people", each part a button
  that scrolls to its group. One glance says how big the proposal is.
- **Three groups, always in this order**: Whole Picture (today's sections: Light, Color …),
  Masks, People. A group with no changes isn't shown.
- **A card per mask and per person**, inside its group:
  - **Mask card:** the mask's icon and colour as in the Masks list, its title, and a **New**
    tag when Apply adds it ("Sky · New"). Its rows below.
  - **Person card:** the strip's face crop (the same square, about 28 pt) with its number on
    it, "Person 3", then its rows. **All** is a card too, first, its square tiled as the
    strip's is, when All's Portrait sliders change.
  - **Collapsible.** Each card has a disclosure arrow and, closed, says "3 changes". All open
    when the proposal has up to about 8 rows; past that, open only the first card of each group.
- **Row kinds**, so what Apply does is plain:
  - a slider moved: "Exposure +0.00 EV → +0.30 EV" (as now);
  - a person's own value: "Exposure All +0.10 → +0.40 EV" with a small "own" tag, so it reads
    as theirs, not everyone's;
  - an own value cleared by the cleanup: "Exposure +0.40 → follows All", secondary, with the
    link symbol;
  - kept to its range: as now (help text with what Claude asked).
- **Hover to check, no zoom.** Hovering a person card outlines that face on the picture with its
  number, in Claude's orange; hovering a mask card shows that mask's tint, as the Masks tool's eye
  does. Off when the pointer leaves. Nothing selects or zooms (owner, Dec 18), so the owner can
  check "is Person 3 the boy on the right?" without leaving the proposal.
- **Cards can be unchecked** (owner, Dec 18). Each card has a checkbox, on by default; Whole
  Picture's sections are cards too. Unchecked, the card dims, its rows stay readable, and the
  **picture updates at once** to the proposal without it, as a slider drag does (interactive
  render, then exact). Apply makes the checked cards' changes, as one step; the button says how
  many ("Apply 9 of 12 Changes") when any is unchecked. All unchecked, Apply is off. The cleanup
  runs again on what's checked: unchecking All's card can make a person's own value no longer
  equal All's, so their row changes back from "follows All" to "own".
- **Claude learns what was left out.** `get_photo`'s `lastProposal` becomes `applied`,
  `partly applied` (with the cards left out, by mask or person number), `dismissed` or
  `closed`.
- **Tabs covered** while it shows, Masks and Portrait included (`coversTabs`); the strip's
  selection and zoom stay as they are.
- **Applied, it's one undo step** (`.claude`), masks added with it.

A mockup (`docs/mockups/claude-proposal.html`, as the other mockups) comes before the panel's
code, with a small, a mixed and a large proposal.

## Measuring a mask or a person (owner, Dec 19)

Claude judged a face's brightness by eye, or through `get_scopes`' rectangle, which takes in the
background round the face, the hair, the shirt. It needs the numbers of what a change would touch:
the person, their skin, the sky's mask.

- **Targets.** `get_scopes` takes `targets`, up to 6, each measured on its own, so one call
  compares: `{}` the whole picture; `{mask}` a layer's id or a found region's name (its layer if
  the edit has one, as the edit has it; else the region as found); `{person: n}` one person, or
  `"all"` for everyone, with `skin_only` for only their skin. No targets: the whole picture.
  `region` (the rectangle) still works, and crops every target.
- **Weighted, not cut out.** Each pixel counts as much as the mask covers it (a soft edge
  partly), and a person is their share of the person or skin mask (`PeopleSplit`), as the eye shows
  them with one person selected. The weight is the editor's overlay for that mask, made alone
  (`MaskOverlay.coverage(of:person:)` through `PhotoEngine.renderOverlay`), laid over the
  preview-sized picture: no full-RAW render, and a geometry change in a preview moves both alike.
- **The numbers.** The histogram numbers as before (per channel mean, percentiles, clipping; luma
  in 16 bins), weighted; and per target: `coveragePercent` (how much of the area measured it
  covers), `meanStopsFromMidGray` (mean linear luminance against 18% grey), and `color` — the mean
  colour's hue as the vectorscope places it, its saturation and each pixel's, and
  `skinLineOffsetDegrees` from the skin-tone line (negative redder, positive yellower).
- **Previews too.** `preview_changes` takes the same `targets` (with or without `scopes`), measured
  on the result: "is person 2's face half a stop brighter now?" in one call.
- **Measured at 512 px** on the long side of the whole picture: plenty for a histogram, and quick.
  A small region is measured from fewer pixels than before (it was rendered from the RAW); for
  numbers that's fine.

## Build order

1. **The panel's mockup**, for the owner's look before code.
2. **People, read and propose.** `list_people`; `render`'s `label_people`; `person` on changes;
   per-person `EditControl`s; the cleanup; the panel's groups, cards and row kinds, People first. Smallest step:
   the values model and face list already exist.
3. **Masks on existing layers.** `list_masks`; `mask` by id; per-layer `EditControl`s.
4. **Adding a found region's layer** from a change (`mask: "Sky"`).
5. **`render` with `show_mask`** (and a person's share).
6. Docs: CLAUDE-MCP-PLAN.md's tool table and "Not yet"; the server's `instructions`.

Tests at each step: the controls' get/set round-trip on a layer and a person, refusals before
the gate, a proposal adding a layer applies as one step and undoes whole.

## Open questions (owner)

1. **Gradients later?** Claude placing a linear or radial gradient (two points; centre, radii,
   angle), in finished-picture coordinates converted to the decode's. Left out of this round.
