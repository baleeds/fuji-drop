# Edit session plan: one editing core for both editors, one object per open photo

From the `/simplify` review of the Mac editor (Dec 4, 2026, branch `claude/mac-app` at
9cb3fa1). Two findings were left for a deliberate pass:

1. **A shared editing session.** The iPhone's `EditorModel` and the Mac's `MacEditorModel`
   carry the same editing rules as near-copies.
2. **One object per open photo.** The Mac model holds one photo's state in about 30 fields,
   cleared by hand when the next photo opens, with a counter to drop work for a photo that's
   gone.

The two come together: the shared session *is* the per-photo object. The iPhone already makes
one `EditorModel` per photo, so it wraps one session. The Mac's editor keeps a session for the
photo on screen and makes a new one for each photo it opens.

## Where things stand (at 9cb3fa1)

- `Apps/Lightsmith/EditorModel.swift`: 1155 lines. `Apps/LightsmithMac/Editor/MacEditorModel.swift`:
  1108 lines.
- **Already shared:**
  - the engine (`PhotoEngine`, `PhotoEngines`, `RenderLoop`, `EnginePriority`);
  - the white-balance slider maths (`EditRenderer.Source.temperature(atSlider:)` and friends);
  - the open-time fix-ups (`EditSettings.prepareForEditing(on:)`);
  - the crop-aspect maths (`CropAspect` in `Apps/Shared`).
- **Still duplicated, with the same behaviour in both:**
  - resets: by tool part, Color page, selected mask with the five face fields;
  - Auto: the solve, the regions, the report, Undo Auto;
  - masks: `MasksState`, `masksFound`, `availableTargets`, `isAvailable`, `isAdjusted(target)`;
  - the crop state: `aspect`, `cropPortrait`, `setAspect`, `syncAspect`, `rotateLeft`;
  - the render loop job, the zoomed-in render (`scheduleDetail`, `analysisFits`,
    `detailWaiting`) and the Stock thumbnails;
  - autosave (`scheduleAutosave`, `writeVariant`) and storing the preview on leaving;
  - other devices: `watchOtherDevices`, `otherDevicesChanged`, `loadTheirs`, `keepMine`,
    `keepAsNewVariant`, `duplicateAsVariant`;
  - messages (`say`, the timer).
- **iPhone only:**
  - the Photos target (`PhotoEditor` open/prepare/commit/revert, `save()`), used by the
    editor's `.photos(assetID:)` target;
  - `Haptics` calls;
  - `UIImage` wrapping;
  - Undo Changes and Reset as whole-edit buttons.
- **Mac only:**
  - undo and redo (a stack of `EditSettings` + Auto baseline, kept per variant while Keepers
    runs);
  - crop as a mode (`cropping`);
  - the preview size from the view (`previewLongEdge`);
  - loading neighbours ahead;
  - the picture held in its own observed object (`MacEditorPicture`).
- **Mac per-photo state:** `resetPhotoState()` clears 29 fields. The guard
  `generation == self.generation` appears in 8 async paths: opening, the dropper, Auto, masks,
  rendering, and others.
- **Tests:** the kit has 491 tests. Neither editor model has tests. `MemoryStore` and the
  library tests (`LightsmithLibraryTests`, `LibraryStoreTests`) give a store for autosave and
  conflict tests. `ZoomedRenderTests.fixture` makes a small DNG for render tests.

## Shape

A `@MainActor` `ObservableObject` in LightsmithKit (`Editor/EditSession.swift`), like
`LibrarySession`, for **one variant of one photo**. It is built when the photo opens and
finished when it closes. Platform-neutral: pictures are `CGImage`, and it uses no UIKit or
AppKit.

It owns:
- the edit: `settings`, `fresh`, `autoBaseline`, the undo and redo stacks (used by the Mac only),
  `replaceEdit`;
- the rules: resets, crop aspect, Auto, masks;
- the photo's `PhotoEngine` (handed in, so the Mac's `PhotoEngines` cache still owns memory);
- the render loop, the zoomed-in render and the Stock thumbnails;
- the library side: the variant it edits, autosave, the conflict with another device, and
  `finish()`.

The app tells it what the picture should show through one value, set as the view changes:

```swift
struct PictureState: Equatable {
    var showingOriginal = false
    var uncropped = false            // the iPhone's Crop tool, the Mac's crop mode
    var overlay: MaskTarget?         // Show Mask
    var visible = PhotoEngine.wholePicture
    var scopeZoom = 1.0
    var scopes = true
    var previewLongEdge = EditAnalysis.decodeLongEdge
}
```

It publishes:
- the picture, the zoomed-in area, the scopes' traces and the Stock thumbnails, each in a
  small object of its own so a render only redraws what watches it (as `MacEditorPicture` and
  `MacScopeTraces` do now);
- `masks`, Auto's stage and report, `conflict`, and the message (worded in the session for
  both apps).

Platform differences enter as plain values or closures:
- a `log` closure;
- an `onEvent` closure for the iPhone's haptics (Auto applied, white balance set, reset,
  aspect picked);
- the `LibrarySession` (both apps already use the kit's: `AppLibrary` is a typealias).

The Photos target has no variant. Its session has autosave off and the iPhone keeps its own
`save()`.

**Async work** checks `self.isOpen` (false once `finish()` or `close()` ran), instead of a
generation counter. A session that's been replaced simply has nobody watching it.

## Steps

Each step lands on its own with its tests. Run `swift test` in Packages/LightsmithKit after
each (491 tests at 9cb3fa1, one intermittent: `ZoomedRenderTests`), and build both apps
(LightsmithMac, Lightsmith), with `xcodegen generate` when files are added.

### Step 1: The edit and its rules (kit, no engine)

- Move `CropAspect` from `Apps/Shared` into the kit (`Editor/CropAspect.swift`).
- Add a shared tool type with `part`, plus the Color pages.
- `EditSession` with:
  - `settings`, `fresh`, `autoBaseline`;
  - undo and redo with `commit` on a click or a drag's end;
  - `replaceEdit(_:saves:)`, `setDragging`;
  - resets: `resetTool`, `canReset`, `resetName`, `isAdjusted` for tool, page and mask
    target, `resetAll`, `undoChanges`;
  - crop: `aspect`, `cropPortrait`, `setAspect`, `syncAspect`, `rotateLeft`, `mirror`,
    `cropAspect`.
- Built from `(settings, fresh, autoBaseline)`, so it can be tested without a RAW.
- Tests:
  - a drag is one undo step;
  - undo and redo restore the Auto baseline too;
  - `replaceEdit` adds no undo step;
  - Reset on Masks touches only the selected mask (face fields with People);
  - Reset on Color touches only the page shown;
  - the aspect found again from a crop after a rotation.

### Step 2: Masks and Auto (kit, with the engine)

- The session takes a `PhotoEngine`.
- Masks: `findMasks`, `MasksState`, `availableTargets`, `isAvailable`, `hasFaces`.
- Auto: `auto()`, `canUndoAuto`, `autoStage`, and `AutoReport` built in one place
  (`AutoAdjust.Report`).
- Tests, on `ZoomedRenderTests.fixture`:
  - Auto applies and sets the baseline;
  - a second `auto()` right after undoes it;
  - an edit made while Auto runs keeps the edit, and the report says not applied;
  - Auto after `finish()` changes nothing.

### Step 3: Rendering (kit)

- The render loop, the zoomed-in render (with `analysisFits` and waiting for masks), the Stock
  thumbnails and white-balance picking, driven by `PictureState`.
- `lastExact`: the last exact picture of the edit as it is, for the Library preview.
- Tests on the fixture:
  - a `PictureState` change with the same edit re-renders without decoding (`engine.decodes`
    unchanged);
  - a drag renders approximately, then exactly on release;
  - no zoomed render while dragging;
  - nothing renders after `finish()`.

### Step 4: The library side (kit)

- The variant the session edits.
- Autosave one second after a change, and at a drag's end.
- Read-only variants.
- `finish()`: write what's left, and store `lastExact` as the variant's preview, downscaled
  to `LibraryKeeping.previewPixels` (a new `LibraryKeeping.previewHEIC(of: CGImage)`, which
  the iPhone gains too).
- Other devices: `conflict`, `loadTheirs`, `keepMine`, `keepAsNewVariant`,
  `duplicateAsVariant`.
- Tests with `MemoryStore` and two `LightsmithLibrary` instances:
  - one write for a burst of changes;
  - `finish()` writes and stores a preview only when edited;
  - a change from the other device with nothing unsaved here, and one with something
    unsaved here (the conflict);
  - deleted elsewhere → keep as a new variant;
  - read-only never writes.

### Step 5: The Mac uses it

- `MacEditorModel` keeps the shared parts: the tab, the crop mode, the scopes chosen,
  `PhotoEngines`, loading ahead, and each variant's undo history.
- The rest moves into the photo's session: `current: EditSession?`.
- Opening a photo:
  - finishes the session open now (`old.finish()`);
  - builds a new one from the engine (loaded ahead or not);
  - restores its undo history.
- What goes:
  - `resetPhotoState()` and the generation counter (8 guards);
  - the Mac's own copies of the step 1–4 code.
- Views read `model.current`. The canvas watches the session's picture object.
- Check by hand in the app:
  - ← → through a day keeps each photo's undo;
  - a photo loaded ahead opens with no decode;
  - Esc back to the viewer shows the edit's new preview;
  - a change from the phone while open asks what to keep.

### Step 6: The iPhone uses it

- `EditorModel` wraps one `EditSession`. It keeps:
  - the Photos target and `save()` / `revertInPhotos()`;
  - `Haptics`, through `onEvent`;
  - Undo Changes (no undo and redo stack);
  - `UIImage` wrapping for its views;
  - the floating Auto capsule and the tool bar.
- Its copies of steps 1–4 go.
- Behaviour stays as it is. Check on the phone:
  - each tool's Reset;
  - Undo Changes;
  - Auto and Undo Auto;
  - masks and Show Mask;
  - crop with each aspect and rotate;
  - the zoomed-in area;
  - Stock thumbnails;
  - autosave and leaving;
  - a conflict from the Mac;
  - editing a Photos photo and saving it to Photos.

## Decisions (owner, Dec 4)

- **The session lives in the kit** (`Packages/LightsmithKit/Sources/LightsmithKit/Editor/`),
  tested with `swift test`.
- **Messages are shared:** the session words them once for both apps.
- **No undo or redo on the iPhone:** it keeps Undo Changes as today. The session's undo and
  redo stacks are used by the Mac only, and the iPhone keeps no undo history.

- **Mac undo history:** kept per variant until Keepers quits, never on disk. A variant's
  history is dropped when a newer edit arrives from another device, or when you choose Use
  Theirs.
- **Shared messages are aligned:** one wording for both apps, with "Tap" or "Click" filled
  in by device (for example the dropper's "Tap something light grey or white").
- **The Library preview on leaving follows `claude/ecstatic-bohr-cwehhw`** ("Show a library
  edit at once when the editor closes", bb0db04 → 1c2c17f). That branch:
  - stores the edit as saved (its recipe, exact quality, cropped), rendered anew when the
    editor closed in Crop, holding Before or with a tint;
  - writes the recipe locally first, with the picture on screen standing in for the preview
    until its file is written (`LibraryImageLoader.showJustEdited`), and one store flush after.

  The session takes this over as it is. The Mac also downscales the picture to
  `LibraryKeeping.previewPixels`: its on-screen picture can be about 5000 px.

## Before step 1

`claude/ecstatic-bohr-cwehhw` is off `main` (d5581ec) and isn't merged into `main` or
`claude/mac-app` yet. It changes `Apps/Lightsmith/AppLibrary.swift`, `EditorModel.swift`,
`LibraryModel.swift`, and the kit's `ImageLoading.swift` and `LightsmithLibrary.swift`.
- Merge it into `claude/mac-app` first.
- On `claude/mac-app`, `AppLibrary` is a typealias for the kit's `LibrarySession`, so its
  `AppLibrary.swift` changes are applied to `LibrarySession.swift`, as main's editor-hold
  change was in 6158904.
- The Mac editor's `leave()` then uses the same stand-in path.
