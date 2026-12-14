# Copy, paste and presets

Copy an edit from one photo and paste it onto others, and save edits as named presets. Mac
first; presets sync to the phone later. Builds on the batch-paste decisions of Dec 3
(`DESKTOP-PLAN.md`, Batch edits, on `claude/desktop-mockups`).

## Decisions (owner, Dec 3 and Dec 10, 2026)

- **Each group has its own switch: Fixed or Auto-based.** Fixed copies the source's values.
  Auto-based copies the source's difference from its own Auto (the offset) and adds it to each
  target's Auto.
- **The look is always copied as is** (Auto never sets it, so an offset means nothing).
- **Stored Auto baselines are used as they are** (`Variant.auto`). Nothing re-runs Auto to
  refresh a baseline. A target with no baseline gets Auto run on it during the paste.
- **A preset applies whole.** Off · Fixed · Auto per group is chosen when the preset is made
  (or edited), not when it's applied: clicking a preset applies exactly that to the selected
  photos, with no sheet (Dec 10; replaces "chosen at apply time").
- **Presets have their own place in the UI**, not the Paste sheet (Dec 10).
- **Presets sync between devices.** Mac first; the phone applies them later.
- **A layer Auto made that the source deleted pastes as a deletion.**
- **Geometry is off by default.** In Fixed mode the crop goes across as an aspect ratio
  (centred), with straighten and rotation as values. In Auto-based mode, Geometry means each
  target's own Auto upright.
- **The groups are as in the table below.** Regions has its own switch. Settings Auto never
  writes are copied as values in either mode. Noise reduction isn't pasted: each photo keeps
  its own, set for its ISO (owner, Dec 11).
- **Regions merge by region** (step 5 below).
- **A source with no Auto baseline greys out Auto-based** ("No Auto to compare with").
- **The sheet warns when a paste mixes cameras** (X-T1 and iPhone): their base exposures
  differ, so Fixed Light lands differently on each.
- A paste lands on each photo's main variant, or on a new variant if chosen. One undo
  reverses the whole paste.
- **The Paste sheet has one control per group: Off · Fixed · Auto** (Look: Off · As is), with
  each group's numbers beside it (prototype option B, `docs/mockups/paste-options.html`).
- **What you paste with becomes the default for the next paste**: the groups, their modes,
  where it lands and gradients. ⌘V opens the sheet with them; ⇧⌘V pastes with them at once
  (swapped Dec 11, at the owner's request: the sheet was ⇧⌘V at first).
  Cancel leaves them as they were. A "Defaults" button goes back to the original choices.
  They're kept per device (presets are what syncs). When the source has no Auto, Auto shows
  greyed out and stays the remembered choice for the next paste.

## Groups

| Group | Settings | Fixed | Auto-based |
|---|---|---|---|
| **Look** | stock and intensity, custom look, grain, halation, vignette | values | (no switch: values) |
| **Light** | Exposure, Highlights, Shadows; Contrast, Whites, Blacks, Dehaze | values | target's Auto + offset for what Auto sets; values for the rest |
| **White balance** | Temperature, Tint | values (Kelvin, tint); as shot pastes as as shot | target's Auto + offset (mireds; tint added) |
| **Colour** | Vibrance, Saturation, mixer, grading | values | Vibrance and Saturation: target's Auto + offset; mixer and grading: values |
| **Regions** | auto-mask layers (Sky, Background, Subject, Skin, …), their Choke and Feather | values per region | per region and slider: target's Auto + offset (a layer Auto didn't make counts as an offset from 0) |
| **Faces** | Face Enhance (skin, eyes, teeth, lips, hair); the People and Skin layers | values | target's Auto + offset |
| **Detail** | Texture, Clarity, Sharpening, Lens Blur (not Noise: each photo keeps its own) | values | offsets for what Auto sets; values for the rest |
| **Geometry** | crop, straighten, rotation, mirror, Vertical, Horizontal | aspect ratio centred; values | target's Auto upright |

Never copied: base exposure, focal35 (they belong to the photo), brush and smart selections,
removals. Gradients: in Regions, off by default.

## How a paste works out each target

1. Start from the target's current settings.
2. Apply Look and every Fixed group.
3. If any group is Auto-based: take the target's `Variant.auto`; if it has none, run Auto on
   the target and keep the result as its baseline. (Auto solves on Neutral, so the stock
   doesn't affect it: `AutoAdjust.solve`.)
4. For each Auto-based group, the target's Auto value plus the source's offset, clamped to
   the slider's range.
5. Regions: merge by region. A pasted region replaces the target's; the target's other layers
   stay. A region the target doesn't have is skipped. A region the source deleted from its
   Auto is removed.
6. The result is ordinary values in the recipe; a later Auto doesn't move it. The target's
   Auto button reads "Auto" afterwards.

Offsets are measured at copy time (`source.settings − source.auto`), so editing the source
after ⌘C doesn't change what's pasted.

Known limits (accepted):
- A baseline is what Auto gave when it ran. A later, changed Auto makes old baselines and
  new ones disagree a little.
- Auto leaves Dehaze, Saturation and detail alone where the edit already has them, so a
  baseline depends slightly on what was in the edit before Auto ran.
- Exposure added to make up for a stock is part of the offset (and of a Fixed value). Pasted
  with the Look it's right; pasted without it onto a photo on another stock, it isn't.

## Presets

A preset is a library record next to the photos, synced like variants (newest `Stamp`
wins, per preset). Proposed fields: `id`, `name`, `created`, `modified: Stamp`, each group's
Off / Fixed / Auto, the source's `settings` and `auto` at save time, and the source camera.
Keeping both `settings` and `auto` lets Edit switch a group between Fixed and Auto later
without the original photo. A preset made from a photo with no Auto baseline can only hold
Off or Fixed (Auto greyed out, as in a paste).

Proposed (in the prototype, to confirm): a Presets panel in the editor's side panel; + makes a
preset from the current photo (name, then Off · Fixed · Auto per group); clicking a preset
applies it to the selected photos with one undo; Edit changes its name and groups, not its
values; Delete removes it on every device.

## Open questions

None at the moment.

## Build plan

### What the code has today (Dec 10)

- **Auto baselines** are saved by both editors (`Variant.auto`). Auto solves on Neutral, so a
  baseline doesn't depend on the stock.
- **No editor filmstrip on the Mac.** The editor shows one photo, paged with ← →. Choosing
  several photos happens in the Library browser (`MacLibraryModel.selection`, used today by
  Export…). So a multi-photo paste or preset targets the browser's selection; in the editor
  it targets the open photo.
- **Auto runs only inside the editor**, on the open photo and the neighbours it loads ahead.
  Nothing yet runs Auto on a photo that isn't open, which a paste needs for targets with no
  baseline.
- **Undo is per photo**, inside the editor (`Snapshot`s). Nothing undoes a change across many
  photos.
- **The store only holds keepers' records** (`LibraryStore`: an item and its variants per
  keeper). A preset belongs to no keeper, so syncing presets needs a library-wide record kind
  in every store (Folder, Drive, Memory) and in `StoreContractTests`.
- **Slider ranges live in the app** (`EditSlider(range:)` in `EditorPanel.swift`). Clamping
  offsets in the kit needs those ranges in the kit.
- **White balance nil means as shot.** An Auto-based white balance where the source or its
  Auto is as shot needs the source's as-shot Kelvin and tint; onto a target whose Auto is as
  shot, the target's (and the target's always, for clamping). A Fixed white balance left as
  shot pastes as as shot, so it needs neither.

### Milestones

1. **B1: the transfer, in the kit** (`LightsmithKit/Editor`, no AppKit).
   - `EditSettings.Group` (the plan's eight groups; not the editor's `Part`) and which fields
     each one holds. Proposed: the People and Skin layers go with Faces, the other auto-mask
     layers with Regions.
   - `GroupMode` (Off, Fixed, Auto) and `PasteChoices` (a mode per group, where it lands,
     gradients). Codable, for remembering the choices and for presets.
   - `CopiedEdit` (settings, Auto baseline, as-shot white balance, camera), and
     `applied(onto:targetAuto:targetAsShot:choices:)`: the per-target steps above.
   - The slider ranges move into the kit, so the app and the transfer share them.
   - Tests on made-up settings: each group in each mode, white balance in mireds including
     as shot, clamping, a region missing on the target, a deleted Auto layer, drawn masks
     left out, crop as an aspect across orientations, Geometry Auto taking the target's
     upright.
   - **Done (Dec 10, branch `presets`):** `Editor/EditTransfer.swift` (`EditSettings.Group`,
     `GroupMode`, `PasteChoices`, `CopiedEdit`, `PasteTarget`, `SliderRange`) and
     `EditTransferTests` (26 tests). As built:
     - A target with no baseline gets Auto run on it during the paste (step 3), and its
       result saved as the baseline. The kit's `applied(onto:choices:)` can't run Auto (that
       needs the decoded photo and its masks), so the paste in B4 runs it first (B3) for every
       target `needsTargetAuto` picks out, then calls `applied`. The errors `needsTargetAuto`
       and `needsAsShot` only catch a caller that skipped that step. The person pasting never
       sees them.
     - People and Skin go with Faces.
     - Regions skips a region not found in the target when the caller passes the target's
       regions; without them every region counts as found.
     - The gradients choice also covers masks combined from regions and gradients. They are
       matched by layer id, so pasting again replaces them, and they use the target's own
       masks.
     - A Fixed crop needs both pixel sizes; without them the crop goes across as it is.
     - A deletion is an Auto layer that's gone from the source altogether. One the source
       inverted or combined is still there: the target's layer stays. With a Fixed paste
       too, when the source has a baseline.
     - Face Enhance is skipped on a target known to have no faces. The People layers follow
       the person mask, like any region. A target with faces but no person mask gets Face
       Enhance and no People layer.
     - Detail leaves each target's own noise reduction alone, because it's set for that
       photo's ISO.
     - An Auto-based region layer shifts its sliders and keeps the source layer's other
       values, the way Fixed does.
     - A combined or inverted region layer keeps the region's id. With gradients on, it never
       replaces the target's plain layer of that region: it is pasted on an id of its own,
       the same every time, so pasting again still replaces it.
     - Geometry Auto works without the source's baseline: it only takes the target's own
       upright.
     - Remembered choices and presets decode leniently: a mode a newer app added falls back to
       the group's default.
     - Region Choke is an offset in Auto mode (Auto sets the Background's); Feather is a value.
     - `SliderRange` (in `EditSettings.swift`) gives both apps' sliders their ranges: the
       `EditSlider` default, Exposure, Face Enhance, Straighten, Vertical and Horizontal.
       `MaskSlider.range(in:)` gives a layer's.
     - Which sliders Auto sets is one table in the paste (`autoSets`). If Auto starts setting
       another slider, add it there.
2. **B2: applying to many photos, in the library.** `LightsmithLibrary` writes one edit to many
   keepers (the main variant, or a new one) and returns what's needed to undo it: each
   variant's settings and baseline before, and the variants it made. Undoing restores those
   and removes the new variants. A two-device test on `MemoryStore`: a paste on one device
   while the other edits one of the same photos.
   - **Done (Dec 10):** `Library/LibraryBatchEdit.swift`: `LightsmithLibrary.apply([VariantChange])`
     returns a `BatchEdit`, and `undo(_:)` takes it back. `LibraryBatchEditTests` has 4 tests. As built:
     - A change names a variant, or nil for a new one, named after its look. A new variant
       isn't made main. A change can also set or clear the baseline, for one Auto made for the
       paste.
     - Every write is made locally, then all of them go to the store in one flush.
       `createVariant` and `deleteVariant` have a `flush` option, as `updateVariant` already
       had, so undo also sends everything in one flush.
     - A keeper that can't be changed is listed in `skipped` with the reason, and the rest
       go ahead. A change that leaves a variant as it was isn't counted.
     - Undo puts back each variant's settings and baseline, a baseline Auto made for the
       paste included, and deletes the variants the paste made. A variant changed since,
       on this device or another, is left alone and returned, so undo never throws away a
       later edit. A new variant that has since been made main is also left. So is a
       rewritten variant deleted since: it can't be brought back.
3. **B3: Auto outside the editor.** Run Auto on a keeper that isn't open: original (downloaded
   if needed), decode, masks and scene, the same steps the editor uses for its neighbours.
   Save the result as the variant's baseline. Runs as a queue with progress, under the Vision
   limit. **Spike first:** seconds per photo on the Mac, RAF and iPhone, to know whether a
   20-photo paste is quick or needs a progress bar.
   - **Done (Dec 10):** `Library/PasteReading.swift`:
     - `PasteReading.read` reads one variant into a `PasteTarget`, with the settings it would
       open with, the as-shot white balance, the size and the regions found. When Auto is
       asked for and the variant has no baseline, it runs Auto first, the editor's way:
       saved masks, or measured and saved; then Auto's scene, the solve and the region recipe.
       It returns the new baseline (`newAuto`) to save with the paste.
     - Regions and faces are read only when the paste touches Regions or Faces
       (`CopiedEdit.needsTargetRegions`). A keeper with no saved record has its masks
       measured and saved, rather than every region counting as found.
     - `readAll` returns one result per target, in order, so two variants of one keeper both
       come back. When cancelled, it stops at once and cancels its downloads.
     - Without Auto, regions come from the keeper's saved masks record alone
       (`PhotoMeasurements.regions`). That's one small file; no mask image is fetched or
       decoded. The record and measured masks share one rule (`MaskRegion.found`).
     - `readAll` reads the targets one at a time, with the next 3 originals downloading
       meanwhile. It reports done and total after each target, and one failing doesn't stop
       the rest.
   - **Spike (Dec 10, this Mac, optimised build, VisionGate 2):** `PasteReadingTests`, 8
     samples (6 RAF, 2 NEF), read one after another:

     | Case | Per photo | 8 photos |
     |---|---|---|
     | New keeper: masks measured and saved, then Auto | 3.1 s (2.6–4.5) | 24.6 s |
     | Masks saved, no baseline: Auto alone | 1.3 s (1.1–1.7) | 10.7 s |
     | Baseline already there: header and saved masks | 0.1 s | 1.0 s |

     Auto from the saved masks gave the same baseline as the first run on all 8. A second run
     after the clean-up (masks measured on the paste's queue, not the editor's) gave 2.9 s,
     1.0 s and 0.1 s a photo. With regions read from the record: 2.6 s, 0.9 s and under
     0.05 s; the regions matched the masks' on all 8.
   - The settings a variant opens with (`Variant.opening(on:)`, `EditSettings.opening`) and
     Auto on a reading (`PhotoReading.solveAuto`) are in the kit. Both editors and
     `PasteReading` use them, so a pasted baseline is the one the editor's Auto gives. The phone
     isn't measured yet: there are no iPhone samples on the Mac, and it needs a run on the
     device.
4. **B4: copy and paste on the Mac.**
   - ⌘C in the editor copies the open photo's edit. In the browser it copies the single
     selected photo's main variant.
   - ⌘V opens the sheet: one Off · Fixed · Auto control per group with its numbers, an All
     row that sets every group at once, Defaults, the mixed-camera warning, Auto
     greyed out when the source has no baseline. ⇧⌘V pastes at once with the remembered
     choices.
   - The choices are remembered in `UserDefaults` (per device).
   - Targets: the browser's selection, or the open photo in the editor. When the open photo
     is a target, the editor reloads its edit.
   - One ⌘Z undoes the whole paste (B2). The paste queue shows progress while B3 runs.
   - Owner checks it on a real day.
   - **Built (Dec 11), not yet checked in the app:** `Apps/LightsmithMac/Library/MacPaste.swift`
     (`MacPasteModel`, `PasteSheet`, the footer line) on the kit's:
     - `LightsmithLibrary.paste`: reads every target, runs Auto where needed, works out each
       edit, writes them in one go, and returns the batch for undo plus what wasn't pasted.
       Presets (B6) and the phone (B7) use the same call.
     - `PasteReading.copy`: a variant as copied, from its original's header.
     - `CopiedEdit.summary`: the sheet's numbers, as the editor's sliders show them (Kelvin
       to 50, Tint from as shot, the angles shown). `offersAuto` and `mixesCameras` hold the
       sheet's rules. `PasteChoices.remembered`/`remember` hold the per-device choices.

     Downloads during a paste don't refresh the Library one by one
     (`originalFile(refreshing: false)`); it refreshes once at the end. As built:
     - ⌘C, ⌘V and ⇧⌘V are key handlers (`libraryKeys`), as ⌘A is, so a text field keeps its
       own. The same three are in the Library's one menu as Copy Edit, Choose What to Paste…
       (⌘V) and Paste Edit (⇧⌘V, with the last choices).
     - The sheet's All row: Off or Fixed sets every group so; Auto sets every group that
       offers Auto, the rest Fixed. Nothing is picked in it when the groups differ.
     - Copy: in the grid, the main variant of the one selected moment's first keeper (with
       several selected, nothing). In the viewer, the variant shown. In the editor, the edit as it is that
       moment. The original's header gives the as-shot white balance and size; it's
       downloaded if it isn't on the Mac. Paste waits for a copy still reading; a later copy
       wins over an earlier one.
     - Paste: onto the main variants of every keeper of the grid's selected moments (or the
       right-clicked moment), as Export, or the photo shown or open.
       Choices are remembered in `UserDefaults` (`mac.paste.choices`). The sheet's choices
       become the remembered ones; Cancel leaves them.
     - The sheet only offers Auto when the copied photo has a baseline (Geometry always). A
       remembered Auto shows as Fixed and stays remembered.
     - The mixed-camera warning compares camera models. Targets without camera details don't
       count.
     - Progress, Stop, then "Pasted to N", what wasn't pasted, and Undo appear in the footer.
       ⌘Z in the grid and the viewer undoes the last paste. In the editor ⌘Z is the editor's,
       and a paste onto the open photo comes in as one of its steps (`takeFromLibrary`).
     - A paste onto the open photo saves the editor's unsaved change first. A target changed
       after the paste read it is skipped ("changed while pasting"). Targets a stopped paste
       didn't reach are listed as stopped.
     - In the editor, a paste that lands mid-drag comes in when the drag ends. It drops the
       editor's pending autosave; that edit stays one ⌘Z back.
     - A paste that writes nothing keeps the last paste's Undo (⌘Z), but its own line doesn't
       offer Undo (Dec 13). Pasting waits while an undo runs.
5. **B5: syncing presets.**
   - A library-wide record kind in `LibraryStore`: Folder, Drive and Memory stores, plus
     contract tests.
   - The `Preset` record: name, a mode per group, settings and baseline, camera, `Stamp`.
     A preset from a newer app is read but never written back, as with variants.
   - The newest edit wins. Deleting leaves a marker, so another device doesn't bring the
     preset back.
   - Built (Dec 11), in the kit only (no UI yet):
     - `SharedRecord.preset(id)`. `LibraryStore.readShared` and `writeShared`;
       `StoreChanges.shared` reports what another device wrote. Shared records are never
       removed: a deletion is a marker.
     - Where each store keeps them:
       - Local folder: `<root>/Presets/preset-<id>.json`. A provider's copies and conflict
         versions are settled into the preset's own file.
       - Drive: a `Presets/` folder, one JSON per preset with `appProperties.record`. It is
         followed in the change feed, listed on a first sync, and not in `snapshot.json`.
         Two files for one preset are settled into the one with the lowest ID, and the other
         is trashed. Each preset's bytes are kept in `drive-state.json` with its file ID and
         revision, so a read downloads only when another device changed it. A first sync
         downloads presets in parallel.
       - Memory: kept in memory, for tests.
     - `Preset` holds a name, `PasteChoices` and a `CopiedEdit` (settings, Auto baseline, as
       shot, size, camera), plus `deleted` and `modified: Stamp`. Settings are stored as a
       variant's are.
     - `LightsmithLibrary`:
       - Calls: `presets()`, `preset(id)`, `createPreset`, `updatePreset`, `deletePreset`.
       - Presets go in `catalog.plist` and through the outbox (read, settle, write), as
         records do.
       - `ReconcileReport.changedPresets` lists what changed elsewhere.
     - Merge rule: the newest wins, deletions included. A preset from a newer app is never
       written back and can't be edited here. This app's edits never beat it, but a newer
       deletion does.
     - Tests: `StoreContractTests.testSharedRecordsReachTheOtherDevice` (all three stores) and
       `LibraryPresetTests` (10 tests).
6. **B6: presets on the Mac.** The Presets panel in the editor's side panel: + makes a preset
   from the open photo; a click applies it to the open photo; Edit and Delete. In the
   browser, a Presets menu applies one to the selection. One undo, as with a paste.
   - **Built (Dec 11), not yet checked in the app:** `Apps/LightsmithMac/Library/MacPresets.swift`
     (`MacPresetsModel`, the Presets popover, `PresetSheet`, `PresetMenuItems`). As built:
     - In the editor, Presets is a button beside Auto that opens a list. The tool tabs are the
       kit's `EditorTool`, which the phone shares. + makes a preset from the photo open; a
       click applies one to it; Edit shows on hover, and right-click has Edit… and Delete….
     - The toolbar has a Presets menu (Apply Auto, Apply Preset, New Preset from This Photo…,
       Edit Preset), and the Library's one menu (⋯ and every right-click) has the same first
       three. Both work on the selection (see "One selection, one set of actions" below).
     - The sheet: a name, then the paste sheet's groups (`GroupModesGrid`, shared) and
       gradients. A new preset starts from the default choices. Editing changes the name and
       groups, never the values. Delete… asks first, then deletes on every device.
     - The kit keeps a preset's choices as it applies them: `createPreset` and `updatePreset`
       store Auto as Fixed where the photo had no baseline (`Preset.stored`), and a preset
       never makes a new variant (`Preset.pasteChoices`): it lands on the variant shown, else
       the main one (owner, Dec 13). `Preset.displayName` and
       `groupsLine` are in the kit too, for the phone (B7).
     - Applying is a paste (`MacPasteModel.apply`): the footer reads "Applying “name”" and then
       "Applied “name” to N", with Stop and one Undo. In the editor it comes in as one of the
       editor's steps.
     - A preset from a newer app is applied and deleted here, but not edited.
     - Apply Auto (Dec 11, owner's request) is beside Apply Preset in the same menus. It sets
       each photo to its own Auto, as the editor's Auto button does: Auto runs afresh from the
       photo's settings, and its result becomes both the settings and the baseline
       (`LightsmithLibrary.applyAuto`). Same progress and one Undo as a paste.
     - The footer shows what ⌘C copied ("Copied the edit of …"), and a paste that changes
       nothing says so.
   - **One selection, one set of actions (Dec 11, owner's request; built, not yet checked in the
     app).** The grid and the gallery (the old viewer: one photo large over the film strip) are
     two layouts of the same photos, switched in the toolbar (↵ and Esc too); there is no open or
     close. The editor is the gallery with the panel in.
     - `LibrarySelection` (kit, `LibrarySelectionTests`) is the one selection, a keeper at a time
       (no moments since Dec 12): ⌘ adds or takes away, ⇧ extends, ⌘A selects all, ← → go a
       photo at a time. What an action works on: the selection, or what a right-click was on
       when it isn't selected; nothing selected, the current photo.
     - `LibraryActions` (app) holds every action and builds the one menu (`PhotoActionsMenu`):
       the toolbar's ⋯ and every right-click (tile, strip frame, photo), in the grid, the gallery
       and the editor. In order: Edit/Done, Export…; Copy Edit, Choose What to Paste…, Paste Edit;
       Apply Auto, Apply Preset ▸, New Preset from This Photo…; Rename…, Make Main, Find
       Original…; Delete Variant…, Delete Keeper…; then the editor's own items while editing, and
       the backdrop on the photo. Each has an icon and its shortcut; what doesn't apply is
       greyed, never hidden.
     - The toolbar is the same in all three (`LibraryToolbar`): Grid | Gallery and ‹ › on the
       left; the editor's tools while it's in; then Presets, Export… and ⋯ (always the last
       icon), and Edit or Done on its own.
     - The keys are the same in all three (`libraryKeys`); the editor's own (A, C, R, Y, \, [ ])
       come first while it's in. Delete works in the editor too: the panel goes out first.
     - The lists reload when the library opens and when a sync reports changed presets
       (`LibrarySession.presetsRevision`), not on every Library change.
7. **B7: the phone.** Apply synced presets, then copy and paste.
   - **Decisions (owner, Dec 12):**
     - Moments are for culling. The Library shows no moments, on either app: a day is one
       grid of every keeper, in time order. The import keeps its moments, merging and faces.
     - The phone's day grid has square tiles in fixed columns (no pinch to resize yet). The
       Mac's grid has one tile per keeper. The gallery's strip has no gaps between moments.
     - The Mac's day header reads "14 keepers" (no moment count).
     - The phone keeps its Days screen. A day drills in to its grid, a photo to the gallery,
       Edit to the editor: no Grid | Gallery switch on the phone.
     - The Day grid and the gallery share one selection and one menu, as on the Mac. Copy,
       paste and presets come after that.
     - Undo on the phone: the status banner's Undo, and in the editor a step it can undo. No
       shake to undo.
     - Info stays in the gallery's bottom bar.
   - Order: measure Auto on the phone; share the action list and the paste and presets code
     between the apps; one selection and one menu on the phone; then copy, paste, presets and
     Auto on the phone.
   - **Built (Dec 12), not yet checked in the apps:**
     - No moments in the Library. `LibraryListing.Day.libraryPhotos` is the day in time order (ties by
       key); `KeeperGrouping` is gone. `LibrarySelection` takes a flat list of keepers; Select All
       / Deselect All (`allSelected`, `toggleAll`) and `add` are its too.
     - Mac: the grid has a tile per keeper (justified rows by day, no stack count); the day
       header reads "14 keepers"; the strip has a gap between days only.
     - iPhone: a day is a grid of square tiles (`LibraryDayGrid`: three across in portrait, more
       as the screen widens), with Edited, a variants stack, the original's state and the
       select circle (the marks are the strip's: `photoMarks`). A tap opens the gallery (`LibraryRoute.photo`) on that photo, swiping
       through its day. Select mode and its picks are one object (`LibrarySelectMode`), shared by the day
       grid and the gallery: Select in the gallery, then Back, and the grid is selecting the
       same photos. The gallery keeps Back while selecting; Select All and Cancel are top
       right. Only keepers in the Keepers library can be picked. A place saved by the earlier
       version (on a moment) reopens the gallery on that photo.
     - iPhone: Time Paste Reading in the editor's ⋯ (library photos). It reads up to 8 keepers of
       the open photo's day twice, as a paste would: with no baseline (Auto runs; masks from the
       saved record, else measured) and with that baseline. Nothing is saved; download time
       isn't counted. The report shows seconds per photo and the averages.
       - Measured Dec 12, iPhone 16, release build, 8 X-T1 keepers of one day (seconds: no
         baseline · baseline there):
         - Masks saved (4): 1.4 · 0.02, 0.7 · 0.02, 0.8 · 0.03, 0.3 · 0.03.
         - Masks measured (4): 3.7 · 3.51, 3.2 · 3.22, 3.6 · 3.24, 4.7 · 4.35. Nothing is saved, so
           the second read measures the masks again.
         - Averages: 2.3 · 1.80. Free memory fell to about 820 MB while masks were measured
           (2.8 GB at the start).
     - Shared between the apps (P1, Dec 12):
       - `PhotoAction` (kit, `PhotoActionTests`): every Library action, the menu's order and
         sections, each one's title ("Paste Edit to 3", "Delete Variant “B&W”…"), icon, ⌘ key,
         hint, and when it applies (from a `PhotoAction.State`). Apply Auto, Apply Preset and New
         Preset are the Presets menu and a section of the menu.
       - `PhotoActionItems` (`Apps/Shared`) draws them as menu items, Apply Preset as a submenu.
         The Mac's ⋯, right-click and Presets menus are drawn by it; the app only says what
         each action does (`LibraryActions.perform`).
       - `PasteModel` and `PresetsModel` (`Apps/Shared`, were the Mac's): the clip, the run with
         its progress and one Undo, the presets list. They reach the open editor through
         `PasteEditor` (photo open, save now, its edit as copied, a paste taken in as a step),
         which the Mac's editor is; on the iPhone the editor comes and goes (`editor` is weak).
         Each app keeps its choices under its own key (`mac.paste.choices` on the Mac).
       - The paste sheet's All row is the kit's (`CopiedEdit.allMode`, `settingAll`, tested).
     - The iPhone's one menu, with copy, paste, presets and Auto (P2 and P3, Dec 12; built,
       not yet checked on the phone):
       - `PhoneLibraryActions` (as the Mac's `LibraryActions`) holds every action and its
         sheets and dialogs, hosted once over the Library (`phoneLibraryActions`) and again in
         the editor while it covers the Library. It presents the editor too.
       - One menu (`PhoneActionsMenu`, drawn by the shared `PhotoActionItems`): the gallery's
         ⋯ (after Select), a long press on a grid tile, a strip frame or a variant, and the
         selection bar's ⋯; then Info and, for a keeper still in Photos, Remove from Keepers.
         It works on the selection while selecting (when what was pressed is in it), else on
         what was pressed, with the variant shown. A keeper still in Photos can only be edited
         or deleted (`PhotoAction.State.inLibrary`).
       - The gallery's bar keeps Export, Edit, Info, Delete, doing the menu's actions. The
         selection bar (grid and gallery): the count, Export, Presets (Apply Auto, Apply
         Preset ▸, New Preset…, Edit Preset ▸) and ⋯, on what's picked.
       - Deleting several keepers asks once. The photo shown, when it goes, gives way to the
         next in the day, else the one before.
       - The banner (`PasteBanner`, above the bottom bar, and in the editor): "Copied the edit
         of …", then progress with Stop, then what it did with Undo and ✕. Its wording is
         shared with the Mac's footer (`PasteStatus.Progress.text`).
       - Choose What to Paste and the preset sheet are lists (`PhonePasteSheet`,
         `PhonePresetSheet`): All, then each group with its numbers and Off · Fixed · Auto,
         gradients, main or new variant, Defaults, the Auto and mixed-camera notes. The choices
         are kept on this iPhone (`phone.paste.choices`).
       - In the editor's ⋯ (library photos): Copy Edit, Choose What to Paste…, Paste Edit, Apply
         Preset ▸, New Preset from This Photo…, Edit Preset ▸. Auto is the Auto button. A paste
         onto the photo open shows at once (`EditorModel.takeFromLibrary`); the banner's Undo
         takes it back, and Undo Changes still goes back to the edit as opened.
       - Presets beside Auto on the picture (`PresetsButton` in `EditorView`, Dec 12; built,
         not yet checked on the phone): each preset, with what it applies, applies to the photo
         open; then New Preset from This Photo… and Edit Preset ▸. Library photos only, as the
         Mac's.
     - One way to show a job (Dec 12, owner's request; built, not yet checked in the apps):
       - `Activity` (`Apps/Shared`) is a job's status, the same shape for keeping picks,
         exporting, a paste, a preset, Apply Auto and Copy Edit: title, done of total, a second
         line, what failed, an icon or the photo being worked on, and its buttons (Stop, Close,
         and the rest: Undo, Open, Retry, Share…). What waits on you is flagged apart from how
         it went (`waitsForYou`). Keeping's and the paste's wording are shared
         (`KeepQueue.Progress.activity`, `PasteModel.activity`); exports differ by app.
       - iPhone: every job is an `ActivityBar` (glass, at the bottom; jobs at once stack).
         `SaveBar`, `ExportBar` and `PasteBanner` only say what their job is doing.
       - iPhone timeout (owner, Dec 12: for finished jobs and one-time messages): a finished
         job's bar, failures included, and the editor's notes and errors go by themselves after
         time to read them (`Activity.readingTime`: about three words a second, never under 4 s,
         or 8 s with something to do, such as Undo, Open or Retry, or when something went
         wrong). Running work stays, and so does what waits on you (Photos permission, files to
         share). Before, keeping and exporting went after 3 s, a paste stayed until closed, and
         the editor's errors stayed until tapped.
       - Mac: every job is an `ActivityFooterItem` in the footer, with links for its buttons,
         until closed.
       - Not jobs, and left as they are: the store's problems (`LibraryStoreBanner`), the camera
         banner, the move from Photos (`MigrationBanner`) and the editor's notes.
     - Review fixes (Dec 13):
       - Keeping into the library when it can't be reached says so ("Can't reach the Keepers
         Library", Try Again, Close), on both apps; Photos permission only when saving to
         Photos. A stopped keep with failures offers Retry.
       - A paste starting clears the copy's line.
       - iPhone editor: a paste (preset, Apply Auto) landing on the photo open while it has
         changes not saved yet asks ("Pasted while you edited": Load Paste or Keep mine),
         rather than dropping them.
       - Mac: a click on the grid's background leaves nothing selected or current
         (`LibrarySelection.clear`), so the toolbar and keys act on nothing.
     - Review fixes (Dec 12):
       - A catalog that can't be read (missing, or another version) has the store forget what
         it read (`LibraryStore.forgetReads`, all three stores, a contract test), so the next
         sync brings every keeper and preset in again. Uploads waiting stay.
       - Drive lists `Presets/` once on state from before presets were followed
         (`presetsListed`), even when this device has written a preset already.
       - Mac: Undo of a paste saves the open editor first, so a change made since the paste
         is left as it is (and counted as left) rather than overwritten.

B1 and the B3 spike don't depend on anything and can start together. B4 needs B1 to B3. B5
can run alongside B4. B6 needs B5.
