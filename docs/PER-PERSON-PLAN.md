# Per-person Portrait adjustments

Dec 18, 2026. Portrait's sliders apply to everyone (docs/PORTRAIT-PLAN.md lists "per-person
adjustments" under Later). This plan lets each person found by their face have their own values,
with All still moving everyone who hasn't been set apart.

The method for finding each person comes from a spike on group photos, `tools/person-split`
(its README has the pictures, the measurements and what fails).

**Built (Dec 18): milestones 1–4**, on the Mac and the iPhone. Where it differs from the plan
below, "As built" says how.

## As built

- **Measurement:** `PeopleSplit` (kit, `Editor/PeopleSplit.swift`) and `PeopleFound` (pose,
  instances, instance crops for faces no instance holds). It is measured with the people when
  faces are found, saved with the masks as `split.<i>` planes (`MeasurementKey` 3). Masks saved
  before that are split when Portrait is opened or the edit has people of its own
  (`PhotoReading.measuringSplit`), and not saved, so they are measured again on the next open.
  Faces with no person mask, or whose split can't be measured, stay out of the strip: All alone.
- **The edit:** as planned (`PortraitControl`, `PortraitPerson`, `FaceKey`, version 34). Two
  changes:
  - **Lens Blur is All's alone.** People's Lens Blur from older edits has no control; it shows
    only on All's page.
  - **A person's value set back to All's clears their own** (`setValue`): a reset (double-click,
    double tap) goes to All's value, so a slider is theirs only while it differs.
- **Rendering:** class passes for every Portrait pass, Smooth Skin and Blemishes included
  (`EditRenderer.PortraitPasses`). Blemishes are healed per class from the one set of grids, and
  only eye shadows are applied per face. A person's Person or Skin pass copies All's People or Skin
  layer with the class's values, so their first own value adds the People layers. Each set of
  faces' share is summed once per render.
- **UI:** `PortraitStrip` and `PortraitPeopleEditing` (Apps/Shared) serve both editors.
  - The Mac canvas zooms by a scale (fit, 100 %, or the face). The iPhone's `ZoomableImage` takes
    a `focus` rect.
  - Both use `PortraitStrip.zoom(toFit:)` and `fullZoom`.
  - The squares are cropped from the preview. They keep their crops while a mask's tint shows or
    a slider drags.
- **Paste:** overrides never paste.
- **Tests:** `PeopleSplitTests`, `PortraitPeopleTests`. `PeopleSplitProbeTests` draws the split of
  the spike's photos (the Per-person workflow uploads them).

## Decided (owner, Dec 18)

- **A strip of squares at the top of Portrait**, in place of the face count: the first is **All**,
  then **each face, largest to smallest**, each square a crop on the face.
- **Adjustments apply to All or to one person**, the person whose face it is.
- **All moves everyone who isn't overridden.** A person's slider shows All's value until it's
  moved there; moving it makes that slider an **override** for that person.
- **An override is per slider.** Only the slider that was moved stops following All. The person's
  other sliders still follow it. Resetting the slider (double-click or double-tap) makes it
  follow All again: **a person's default for a slider is All's value**.
- **A person with any override has a dot** on their square.
- **Every Portrait slider can be overridden:** Person, Skin, Face, Eyes, Mouth and Hair.
- **People with no usable face are in All only.** That covers people turned away, faces too small
  or blurred, faces cut by the frame's edge, and faces past the 24 kept. They get no square, and
  their body is no one's, so a person's adjustment never reaches them.
- **The eye with one person selected shows that person's masks only:** their person, skin and face
  parts. It's how to check that the right body was matched to the face.
- **Selecting a person zooms onto their face**, with a little room round it. Selecting All zooms back
  out to fit. This is on both the iPhone and the Mac, never past 100 %.
- **The People mask in Masks stays all people.** Per-person is Portrait only.

### Answers to the plan's questions (owner, Dec 18)

- **Leaving Portrait while zoomed on a person zooms back to fit.**
- **The squares show the edited picture.** They may be taken from a cheaper render, before
  sharpening and other finishing steps, if that's what keeps them quick.
- **No count of overridden people beside All's sliders**, not yet.
- **Overrides never paste**, not even to another version of the same photo, not yet.
- **24 faces at most**, as today. The rest are All only.

## What the spike found

- **Face outlines alone don't split people well.** Where people touch, a body goes to the nearest
  face. Shoulders and chests swap between neighbours in matching clothes, and anyone whose face
  isn't found is given to a neighbour: a photographer facing away, dancers in profile, a man looking
  up.
- **Skeletons fix most of that.** Vision's body pose finds several people. A skeleton matched to a
  face (its nose, eyes and ears inside the face) adds that person's limbs to the face's seed. A
  skeleton with no face is a faceless person, which is exactly "All only".
- **Instance masks finish it.** Vision's person instance mask gives at most four people. It cleans up
  bodies in matching clothes, where the picture has no edge between people. Run again on a crop
  round each face the first four miss (the crop `segmentEveryone` already uses), it covers bigger
  groups. An instance holding no face or skeleton is another faceless person, such as a face cut
  by the frame's edge.
- **Each pixel goes to its nearest seed by a path inside the people.** The path pays for crossing
  the picture's edges and is measured in that person's face widths. The weights come from a softmax
  of the distances, brought up to the decode with a guided filter (`CIGuidedFilter`) and multiplied
  by today's person mask. A person's outline is the person mask's own, so nothing changes at the
  edge between people and background.
- **What still fails:** a pose model that joins two people's limbs into one skeleton carries the
  mistake through, and so does an arm across someone whose wrist isn't found. Faces under 20 px
  at the decode get no square; that's right, but in a big group most people may be All only.
- **The stand-ins were open models, not Vision.** Vision's own quality and cost have to be measured
  on the Mac (milestone 1's probe) before the UI is built on them.

## Measurement (kit)

**`PeopleSplit`** (new, `Editor/PeopleSplit.swift`): each face's share of the person mask, and the
faceless people's share.

- **Inputs:**
  - `PeopleMask`'s person mask (unchanged);
  - `FaceParts.faces`, in their order: outline points (`points`, the mesh oval) and bounds;
  - Vision's body pose (`VNDetectHumanBodyPoseRequest`), added to the whole-frame segmentation
    pass's `also:`, so it shares the request handler;
  - Vision's person instance mask (`VNGeneratePersonInstanceMaskRequest`): whole frame, then again
    on `segmentEveryone`'s crop round each face the whole frame's four don't hold. The crop list
    is today's (`maxCrops` 40). A crop pass runs the segmentation and the instances together.
- **The split** runs on a grid at most 400 px long:
  1. Seeds:
     - each face's outline;
     - plus its matched skeleton's limbs, where both ends are seen. A face matches a skeleton
       when two or more of the skeleton's nose, eyes and ears fall inside the face box widened by a
       third; the most first, ties broken by the nose's distance;
     - skeletons and instances holding no face are faceless seeds;
     - a pixel two seeds claim belongs to neither.
  2. Cost: 1 + 4·(Lab gradient, normalised to its 90th percentile on people, capped at 3)
     + 30·max(0.5 − person, 0).
  3. A Dijkstra per seed:
     - distance divided by the seed's face width (a skeleton's: half its shoulder width);
     - plus 3·(face widths above the face's top, past 0.6);
     - an instance holding just one seed multiplies that seed's distance by 0.3 inside it, and adds 5
       to every other seed's.
  4. Weights are `softmax(−d / 0.12)` across seeds, brought up with `CIGuidedFilter` (radius 8 at
     the decode, ε 1e-3) and normalised. Each face's share is multiplied by the person mask.
  5. The spike's constants are the starting values (`PeopleSplit.Tuning`).
- **Output:**
  - one 8-bit plane per face, cropped to that person's bounds (an origin and a plane), at the
    decode's size;
  - one plane for the faceless people;
  - `shares(for faces: IndexSet) -> CIImage`, the sum for a set of faces, held like the other
    masks (`heldMask`).
- **Order:**
  - `PhotoReading.assembleMasks` runs it after `refiningSkin` (it needs people and faces);
  - `EditMasks` gains `split: PeopleSplit?`;
  - `hasPeople`'s early check doesn't wait for it; the strip shows as soon as faces are in, and
    the split follows.
- **Face parts per person:** the flattened part masks × that person's share. Faces rarely overlap,
  and where they do, the share decides. Per-face part planes aren't kept.
- **Skin per person:** the refined skin × the share.
- **Persistence:**
  - `MeasurementSnapshot` saves the planes (`"split.<i>"`, `"split.faceless"`) with their origins
    in the people group;
  - `MeasurementKey.currentVersion` goes to 3, so saved masks without a split are measured again.
    The split alone can be measured from saved people and faces if the pose and instance passes
    are cheap enough (the probe decides).
- **Zoomed renders:** `ZoomedRender` holds the split's planes with the other maps (`HeldMaps`).

## The edit

- **`EditSettings.portraitPeople: [PortraitPerson]`**, saved only when not empty:
  - `PortraitPerson { face: FaceKey, values: [PortraitControl: Double] }`;
  - `values` holds only the overridden sliders. A slider not in it follows All.
- **`PortraitControl`** (kit, new): a stable id per Portrait slider:
  - `person.exposure`, `.contrast`, `.highlights`, `.shadows` (and `.lensBlur` while an older
    edit has it);
  - `skin.highlights` (Shine), `.uniformity`, `.temperature`, `.tint`, `.saturation`;
  - and the Face Enhance keys (`faceSkin`, `faceBlemishes`, `faceBrowShadow`, `faceUnderEyes`,
    `faceEyeWhites`, `faceIris`, `faceLips`, `faceTeeth`, `faceHairDefinition`, `faceHairColor`).

  `PortraitSection.Slider` moves into the kit as `PortraitControl`, so the renderer, paste and the
  UI share one list.
- **All is where it is today**: the person and skin layers and the face fields. Nothing older
  changes, and an edit with no overrides saves as before.
- **`FaceKey`**: the face's centre (normalised in the decode, top-left origin) and its width as a
  share of the decode's width. The edit doesn't hold face indices: a new Vision, or measuring at
  another size, can reorder the faces.
  - On open, each `PortraitPerson` goes to the measured face nearest its centre, if that face's
    centre is within half its width and its width is within 1.5×. Two people never take the same
    face.
  - A person whose face isn't found any more keeps their overrides in the edit but renders nowhere
    (as a drawn mask off the picture would). They come back if the face does.
- **Version 34** (`portraitPeopleVersion`), saved as 34 only when `portraitPeople` isn't empty.
  Older apps open such an edit as from a newer app, as for any new version.
- **API:**
  - `s.value(_ control, person: FaceKey?) -> Double`: the override, or All's;
  - `s.setValue(_:_:person:)`: All when `person` is nil, otherwise writes the override;
  - `s.isOverridden(_:person:)`;
  - `s.clearOverride(_:person:)`;
  - `s.hasOverrides(person:)`;
  - `resetPortrait()` clears All and every override;
  - `resetPortrait(person:)` clears one person's.

## Rendering

The aim is that a photo with no overrides renders exactly as today, at today's cost.

- **Groups.** Each Portrait adjustment is one pass today:
  - Person's tone;
  - Skin's balance, Shine, Uniformity and Saturation;
  - Smooth Skin;
  - Blemishes;
  - each eye shadow;
  - Eye Whites, Iris, Lips, Teeth;
  - Hair.

  For each pass, the people are put in **classes by the values that pass uses**.
  - The class holding All covers everyone who isn't overridden there: the faceless people, and
    those whose overrides are elsewhere. Its mask is today's mask × (1 − the other classes'
    shares).
  - Each other class's mask is today's mask × the sum of its people's shares.
  - Each class is one pass with its own values. With no overrides there is one class, today's
    pass on today's mask.
- **Blending.** Every class adjusts the same input and is blended by its mask: out = in + Σ mask·(adjusted − in). The classes' masks add up to the region's mask, so a seam between two people is a soft mix of their two adjustments with no double step.
  - Today's `blend` chain does this when each class blends over the running result with its own
    mask, since the masks don't overlap except at the soft seam.
  - Tone needs care: its kernel reads the base for the region term (`filmMaskedTone`), so each
    class passes the same base.
- **Per face already:**
  - Blemishes heal per face (`Blemishes.Grid.face`): each grid's heal is scaled by that face's
    amount before the maximum, with no class passes;
  - Eye shadows loop per face (`EyeShadows.Grid.face`): the face's own Brow Shadow and Under
    Eyes go into its pass.
- **Shared statistics stay shared at first:**
  - the people's tone pivot (`personTones`, one for all);
  - Uniformity's average round each pixel;
  - Smooth Skin's `faceWidth` (the median face).

  A person's Exposure then behaves exactly as All's does. Measuring a pivot per person can come
  later if overrides look off on a person much darker than the rest.
- **`MaskResolver`**:
  - `mask(layer, faces: IndexSet?)` for the person and skin layers;
  - `facePart(part, faces:)` for Face Enhance;
  - the remainder for All's class.

  All are made from held planes (multiply and add), so a slider drag re-renders without measuring.
- **Cost:** one more pass per extra class, only on the passes where people differ. Probes
  (`RenderCostProbeTests`): no overrides (must equal today), one person overridden on every
  slider, and 5 people each overridden on Exposure.

## Auto, paste and presets

- **Auto** sets All only and never touches overrides. Per-person Auto, such as each face's Shine
  from its own skin, is later.
- **Paste, sync, presets and batch** copy All as today (the Faces group). Overrides never go,
  not even to another version of the same photo (owner, Dec 18: not yet). Pasting Faces leaves the
  target's own overrides as they are.
- **Masks' People mask:** unchanged, all people.

## The UI

### The strip (both apps)

- **A row of squares** at the top of Portrait, where the face count was. It scrolls sideways when it
  doesn't fit.
  - The first square is **All**: up to four of the faces tiled 2×2, or one face when there's one.
  - Then **each face, largest first** (`FaceParts.faces` order). The crop is `FaceBox.cropRect`'s
    square, 1.6× the face's longer side, from the edited picture so it follows the edit
    (re-cropped when the preview finishes, throttled). It may come from a cheaper render, before
    sharpening and other finishing steps (the owner's choice), if cropping the preview is slow.
- **The selected square** has the accent border used for selected chips. A **dot** at its top right
  means overrides.
- **Faces cropped out** (centre outside the crop, `EditRenderer.shownPoint`) are left out of the
  strip. Their overrides stay.
- **The eye** stays at the end of the row.
  - With All selected, it shows what it shows today.
  - With a person selected, it shows that person's person, skin and face parts only
    (`MaskOverlay.portrait(person:)`).
- **Before the split is ready**, the faces show and can be selected; their sliders are disabled until
  the split arrives, with "Finding people…" under the strip.

### Sliders with a person selected

- Each slider shows `value(control, person:)`.
  - Moving it writes the override.
  - Its anchor (the default a reset goes to, and the slider's tick) is **All's value**, not 0.
    `EditSlider` and `ScrubSlider` take a `defaultValue`.
- The value label is bright when the slider is **overridden**, not when it's off 0, so a person's
  page shows at a glance what's theirs.
- Double-click (Mac) or double-tap (iPhone) clears the override.
- **Section dots** in a person's view mean overrides in that section. In All's view they mean what
  they mean today.
- **Reset** says "Reset Person" with a person selected and clears their overrides. With All selected,
  "Reset Portrait" clears All and every override.
- With **All** selected, nothing marks a slider some people override (owner, Dec 18: not yet). The
  squares' dots say who has overrides.

### Zoom

- **Target:** the face's bounds in the finished picture (`EditRenderer.shownPoint` on the corners),
  grown to the strip square's framing (1.6× the face's longer side), centred on the face. The scale
  is what fits that square in the canvas, **capped at 100 %**: one finished-picture pixel per screen
  pixel, as the Mac's 100 % is today (`EditorCanvas.zoomScale`). The iPhone uses the same
  definition.
- Selecting All zooms back to fit. Selecting another person while zoomed animates from face to face.
- **Leaving Portrait zooms back to fit** when a person's zoom is on (owner, Dec 18). The selection is
  kept, and coming back to Portrait with a person selected zooms onto them again.
- **Mac:**
  - `EditorCanvas`'s zoom is two states (`zoomed: Bool`, private). It becomes a scale
    (1 = fit … `zoomScale` = 100 %) and a centre, held by the model so Portrait can set them, and
    animated.
  - Click-to-toggle, drag to pan, and the 100 % pill keep working. A click while zoomed to a face
    goes to fit, as today.
  - The sharp zoomed area (`scheduleDetail`) already works from any visible rect.
- **iPhone:**
  - `ZoomableImage` gains an external request: a `Viewport` the model publishes, applied with the
    existing `apply(_:animated:)`, as `ZoomGroup` does.
  - Zoom is relative to fit, so the target is `zoom = min(1/w, 1/h)` for the square's normalised
    size, capped at 100 % (the finished picture's long edge ÷ (screen scale × fitted long edge in
    points)). `centre` is the face.
  - Pinching away from it leaves the selection as it is.

### Mac specifics

- The strip sits under the panel title, squares 40 pt, in a horizontal `ScrollView`.
- ← → keep moving between photos. Selecting people from the keyboard can come later.

### iPhone specifics

- The strip sits above the section chips, squares 48 pt, with the eye at its end.
- The selected person stays while switching sections. It resets to All when the photo changes.

## Build order (recommended)

The Mac comes first, then the iPhone, as for Portrait. Each milestone is tried before the next.

1. **Measure on the Mac.** Port the split to Swift (`PeopleSplit`) with the pose and instance passes.
   - A probe test runs it on the spike's photos (and the owner's) and writes the same split and
     alternating-stops pictures, with Vision's timings for each pass.
   - **Stop here and look** before building on it: if Vision's pose or instances are much worse or
     slower than the stand-ins, the plan changes, for example face-and-instance seeds only, or the
     instance crops only on request.
   - Persistence and `MeasurementKey` 3 follow.
2. **The edit and rendering.**
   - `PortraitControl`, `PortraitPerson`, `FaceKey` matching, version 34, the value API;
   - the class passes in the renderer, the per-face Blemishes and eye shadows, the masks;
   - paste and sync rules.
   - Tests:
     - no overrides renders bit-identical to today;
     - one person's Exposure changes their pixels only (outside a narrow seam);
     - an override survives reordered faces;
     - overrides drop on another photo;
     - version rules;
     - cost probes.
3. **Mac UI.** The strip, the selection, sliders bound through the value API with All as their
   anchor, override labels and dots, Reset, the eye per person, and zoom (the canvas's scale
   refactor).
4. **iPhone UI.** The same, and `ZoomableImage`'s external viewport.
5. **Later, not planned:**
   - correcting a person's mask (a brush to give pixels to them or take them away), for when pose
     merges two people;
   - per-person Auto;
   - remembering a person by face across photos;
   - a per-person tone pivot.

## Open questions

None. The owner answered the plan's five (Dec 18, under "Decided").
