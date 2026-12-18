# Edit rules plan: one "has changes" rule and one undo history, in the kit

From a review of how the editors decide what's changed and how they undo (Dec 18, 2026, branch
`claude/kind-fermat-7ql44i` at f7674ed), after the per-person Portrait work
(docs/PER-PERSON-PLAN.md).

The aim is mechanics that scale. A new feature should get its dot, its Reset and its undo by
being written as edit values plus a scope. It shouldn't touch either editor model's reset,
dot or undo code.

This is a narrower first slice of docs/EDIT-SESSION-PLAN.md step 1, which was never started.
Everything here is a value type in the kit (no engine, no library), so the `EditSession`
object that plan describes can own these types later as they are. One decision of that plan
changes: the iPhone now gets the undo history in its engine (owner, Dec 18). It still gets no
undo or redo buttons.

## Where things stand

The one thing everything shares is that the edit is a single value (`EditSettings`, Equatable),
set through one `settings` property in each model. Both "changed" and "an undo step" come down
to comparing two edits. That's the right foundation. What's built on it isn't shared.

### "Has changes" (dots and Reset)

| What gets a dot | How it decides | Where |
|---|---|---|
| A tool's tab | `EditorTool.isAdjusted(_:fresh:)`: `differs(in: part)`, with special cases for Masks (`listedMaskItems`) and Portrait (`usesPortrait`) | Shared |
| Color tool's tab | Mac: any Color page adjusted. iPhone: `differs(in: .color)` | Each model, different |
| A Color page | `resetting(page, s) != s` | Copied in both models; the pages are named differently (Basic/Ranges/Wheels vs Basic/Editor/Balance) |
| The Reset button | `canReset`: the Mac uses `resetting(tool) != s`; the iPhone uses the same plus its own special cases | Copied in both models |
| Reset's name | `resetName` | Copied in both models |
| A mask in the list | `EditSettings.isAdjusted(MaskItem)` | Kit |
| A mask's Color Tools pages | `MaskColorPage.isAdjusted` | Shared |
| A Portrait section | `PortraitSection.isAdjusted`: face values above 0.001 | Shared |
| A person, their sections, their sliders | `hasOverrides`, `isOverridden` (any value of their own) | Kit and Shared |
| Refinery pages, curve tabs | Hand-written checks for each case | Mac only |

The problems:
- **Two rules.** The Color pages and the Reset button use "Reset would change something", but
  tool tabs use `differs` plus special cases. The dot and Reset can drift apart. Portrait's did
  until f7674ed: one person's values reset but didn't light the tab.
- **Three thresholds.** Section dots use 0.001, people's values count at any size, and sliders
  use 1e-6 and 1e-9.
- **Two copies of the reset code**, each slightly different.
- **Dots are found in different ways.** The iPhone keeps `adjustedTools`, refreshed in
  `settings` didSet but not mid-drag. The Mac works them out on every redraw.

### Undo

| | Mac | iPhone |
|---|---|---|
| Whole-edit undo and redo | `undoStack`/`redoStack` of `Snapshot(settings, auto)`, up to 200 steps; `commit()` from `settings` didSet unless dragging or `replacing`; `checkpoint()`/`rollBack`; `draftFloor` for the Refinery; `histories` per variant while the app runs | None |
| Back to as opened | No | Undo Changes: `settings = opened` |
| Undo Auto | `autoUndo` record; Undo Auto sets `settings = before`, which commits as a new step | The same record, copied |
| Remove marking | `markSteps`/`undoMark()`, ahead of ⌘Z | The same, copied |
| Removals made in Remove | Undone by ⌘Z like any step | `removalsMade`, a list only for the draw bar's Undo |
| A recipe written from outside (paste, preset, another window) | `takeFromLibrary`: one undo step; an unsaved edit goes into that step | Replaces the edit; with unsaved changes, asks first (`conflict = .pasted`) |
| Brush strokes | Kit `BrushStrokes` | Same |
| Replacing the whole edit without a step | `replacing` (`.saved`/`.unsaved`) | `loadingSettings` |

The problems:
- The history exists only in the Mac model.
- There are five small undo mechanisms (whole edit, Auto, marking, removals made, strokes)
  with no shared idea of a step. Each `undo()` wires their order by hand.
- Auto's undo is a second history beside the real one. On the Mac, Undo Auto adds a new step
  rather than going back one, so it can't be redone.

## Shape

Three layers. Each knows nothing of the layer above it.

1. **Kit, the rules: value types, no UI, tested with `swift test`.**
   - `EditTool`, `ColorPage`, `EditScope` and `EditSettings.resetting(_:fresh:)` /
     `isAdjusted(_:fresh:)`: what Reset covers, and therefore what's changed.
   - `EditChanges`: the set of scopes that are adjusted, worked out once per change.
   - `EditHistory`: undo and redo of whole edits, with Auto, floors and checkpoints.
   - `EditHistories`: each variant's history while the app runs.
2. **Shared, the editor glue: protocol extensions, as `PortraitPeopleEditing` does.**
   - `EditResetting`: what's shown maps to a scope; gives `canReset`, `resetName`,
     `resetTool()`, `isAdjusted(...)` and `changes`.
   - `EditHistoryHosting`: `commit()`, `undo()`, `redo()`, `replaceEdit`, `checkpoint` and
     `rollBack`, Undo Auto, Undo Changes.
3. **The models.** They keep only what differs by platform:
   - what's shown (tab, page, selection);
   - haptics;
   - the Mac's Refinery floor and its per-variant store;
   - the iPhone's conflict prompt.

### 1. The reset rule (kit)

**`EditTool`** (kit, `Editor/EditScope.swift`): `EditorTool`'s cases, `part`,
`changesFrame`, `panels` and `modes` move into the kit. `systemImage` stays an app extension
in Shared, and `typealias EditorTool = EditTool` keeps the apps' names.

**`ColorPage`** (kit): `basic`, `editor`, `balance`, titled Basic, Editor and Balance on both
apps. This replaces both models' own enums, and the iPhone's Ranges and Wheels are renamed
(Decisions).

`MaskColorPage` (a mask's Color Tools pages, in Shared) moves into the kit with them.

**`EditScope`** (kit): what one Reset covers.

```swift
public enum EditScope: Hashable, Sendable {
    case part(EditSettings.Part)                 // Light, Stock, Detail, Crop (geometry), Remove (removals)
    case color(ColorPage)                        // one Color page
    case mask(UUID)                              // one mask item, by its first layer's id (People: with Face Enhance)
    case maskColor(UUID, MaskColorPage)          // a mask's Color Tools page
    case portrait(person: FaceKey?)              // nil: All and everyone; a person: their own values
    case portraitControls([PortraitControl], person: FaceKey?)  // a section; for a person, their own values of those
    case portraitControl(PortraitControl, person: FaceKey)      // one slider's override (its accent title)
}
```

**One rule**, in the kit on `EditSettings`:

```swift
public func resetting(_ scope: EditScope, fresh: EditSettings) -> EditSettings
public func isAdjusted(_ scope: EditScope, fresh: EditSettings) -> Bool {
    resetting(scope, fresh: fresh) != self
}
```

- Every dot is `isAdjusted(scope)` and every Reset is `resetting(scope)`. A dot and its
  Reset can't disagree, because they're the same function.
- The comparison is exact: "different from what Reset gives". The 0.001 thresholds in dot code
  go. A slider's double-click sets its default exactly, and the kit's people keep clearing an
  override equal to All's (1e-9). Render thresholds (skipping work below 0.001) are a separate
  question and stay as they are.
- The Masks and Portrait special cases become cases of `resetting`:
  - `.part(.masks)` is "the listed masks only". The tab's dot is the listed items adjusted, as
    today, expressed as resetting each listed item.
  - The Portrait tab is `.portrait(person: nil)`. That resets All, everyone's own values and
    Face Enhance, so it covers f7674ed's case by construction.
- The Portrait sections' slider lists (`PortraitSection` in Shared) map to `PortraitControl`
  lists. Everything but the old People Lens Blur already has a control. That lets a section's
  scope live in the kit while its titles and layout stay in Shared.

**`EditChanges`** (kit): the adjusted scopes for an edit, worked out once.

```swift
public struct EditChanges: Equatable, Sendable {
    public init(_ s: EditSettings, fresh: EditSettings, scopes: [EditScope])
    public func contains(_ scope: EditScope) -> Bool
}
```

- Both models keep one, `@Published private(set) var changes`, refreshed in `settings` didSet
  when not dragging, and when a drag ends. This is the iPhone's `adjustedTools` behaviour, now
  on both. The Mac stops working dots out on every redraw, and neither shows dots flickering
  mid-drag.
- The scopes listed are the ones on screen: tools, Color pages, the selected mask's pages,
  Portrait's sections and the selected person's. The strip's per-person dots stay
  `hasOverrides` (now `isAdjusted(.portrait(person:))`) inside `PortraitFace`.
- Tool tabs use the same rule. Color's tab is `.part(.color)`, which for each page is the same
  as "any page adjusted". The Mac/iPhone difference goes, with a test that the two agree.

**Tests (kit):**
- For every scope, `resetting` makes `isAdjusted` false and touches only that scope (the rest
  of the edit is unchanged).
- Color pages add up to `.part(.color)`.
- A mask's reset leaves the other masks alone, and with People it clears Face Enhance.
- `.portrait(person:)` clears only that person; `.portrait(person: nil)` clears all of
  Portrait.
- One person's override lights `.portrait(person: nil)`, the person, their section and their
  control.
- A value 0.0005 off default is adjusted (exact rule).
- `EditChanges` matches `isAdjusted` scope by scope.

### 2. The shared reset glue

`Apps/Shared/EditResetting.swift`:

```swift
@MainActor protocol EditResetting: AnyObject {
    var settings: EditSettings { get set }
    var fresh: EditSettings { get }
    /// What Reset covers now: from the tab, the Color page, the selected mask, the selected person.
    var shownScope: EditScope { get }
    func didReset(_ scope: EditScope)       // the iPhone's haptic; the Mac does nothing
}
extension EditResetting {
    var canReset: Bool
    var resetName: String                   // from the scope: "Light", "Ranges", the mask's title, "Person"
    func resetTool()                        // settings = settings.resetting(shownScope, fresh:)
    func resetAll()                         // settings = fresh, Auto baseline cleared
}
```

- `shownScope` is each model's one remaining reset function: a switch over its tab, page and
  selection. `portraitResetName` and `resettingPortrait` from `PortraitPeopleEditing` fold in
  here.
- **Crop's aspect:** the iPhone syncs after a Reset when `cropping`, the Mac when the tab is
  Crop. Both become "whenever the geometry changed": `syncAspect()` in the shared Reset and
  in `replaceEdit` if `settings.differs(in: .geometry, from: old)`.
- **Names:** the iPhone's `reset()` becomes `resetAll()`, as on the Mac.
- What goes from the models:
  - `resetting(_ tool:)`, `resetting(_ page:)`, `resettingShown`, `resettingSelectedMask`;
  - `canReset`, `resetName`, `isAdjusted(_ tool:)` and `isAdjusted(_ page:)` in both;
  - the iPhone's `adjustedTools` (now `changes`);
  - `PortraitSection.isAdjusted` and `isOverridden`, and `EditorTool.isAdjusted`.
- The views read `model.changes.contains(scope)`. Mac `PageTab`/`SectionHeader` take `dot:`
  as today. The iPhone's `.editedDot()` and the face strip's dot stay as views: only where
  their Bool comes from changes.

### 3. The undo history (kit)

`Editor/EditHistory.swift`:

```swift
/// One undoable state: the edit and its Auto baseline.
public struct EditSnapshot: Equatable, Sendable {
    public var settings: EditSettings
    public var auto: EditSettings?
}

/// What made a step, for Undo Auto now and the Edit menu's "Undo …" titles later.
public enum EditStepKind: Equatable, Sendable { case edit, auto, reset(EditScope), fromLibrary, undoChanges }

public struct EditHistory: Sendable {
    public static let limit = 200
    public private(set) var committed: EditSnapshot
    public private(set) var floor: Int?     // steps at or below it can't be undone (Refinery, Remove's draw bar)

    public init(_ opened: EditSnapshot)
    /// The edit as it is now made a step (a click, a drag's end). False if nothing changed.
    public mutating func commit(_ current: EditSnapshot, kind: EditStepKind = .edit) -> Bool
    public func canUndo(_ current: EditSnapshot) -> Bool     // includes an uncommitted change
    public var canRedo: Bool
    /// The edit to show: one step back (committing `current` first) or forward. Nil if none.
    public mutating func undo(from current: EditSnapshot) -> EditSnapshot?
    public mutating func redo(from current: EditSnapshot) -> EditSnapshot?
    /// The whole edit replaced without a step (opening, another device's edit taken in).
    public mutating func replace(with s: EditSnapshot)
    /// Undo Auto: the last step was Auto and nothing has changed since.
    public func canUndoAuto(_ current: EditSnapshot) -> Bool
    public mutating func setFloor() / clearFloor()
    public func checkpoint(_ current: EditSnapshot) -> Checkpoint ; public mutating func rollBack(to: Checkpoint)
}

/// Each variant's history while the app runs (never on disk); dropped when another device's
/// edit replaces the variant's, or with Use Theirs.
public struct EditHistories { subscript(_ v: VariantRef) -> EditHistory? ; mutating func drop(_ v: VariantRef) }
```

- **Steps record their kind.** Undo Auto is `history.undo()` when the top step is `.auto` and
  the edit is still what Auto made. Both `autoUndo` records go. The Auto baseline travels in
  the snapshot, as the Mac's does now. Behaviour change: on the Mac, Undo Auto can now be
  redone (today it adds a new step).
- **Floors** are one mechanism for "undo stops here":
  - the Mac's Refinery `draftFloor`, including its adjustment when old steps drop off the
    200-step limit;
  - the iPhone's Remove draw bar (below).
- **Steps are whole edits.** They aren't diffs: `EditSettings` is copy-on-write, and 200 steps
  of it are small. This matches the Mac today.
- **Marking steps:** `markSteps` and `undoMark()` move into the kit as a small
  `RemovalMarking` value (the draft and its steps, `canUndo`, `undo()`), the same on both. The
  ⌘Z chain (marking first, then the edit) becomes one shared function in `EditHistoryHosting`.
  `BrushStrokes` stays as it is (already shared, and its steps are pixels, not edits).

**Tests (kit):**
- A drag is one step, and a click is one step.
- `replace` adds no step.
- Undo and redo restore the Auto baseline.
- Undo commits an uncommitted change first, so redo comes back to it.
- The 200-step limit keeps the newest steps and moves the floor down with them.
- Undo stops at the floor.
- `canUndoAuto` only straight after Auto; Undo Auto is undoable and redoable.
- `rollBack` restores the edit and both stacks.
- `EditHistories.drop`.

### 4. The shared undo glue

`Apps/Shared/EditHistoryHosting.swift`:

```swift
@MainActor protocol EditHistoryHosting: AnyObject {
    var settings: EditSettings { get set }
    var autoBaseline: EditSettings? { get set }
    var history: EditHistory { get set }
    var dragging: Bool { get }
    var isReplacing: Bool { get set }          // the didSet doesn't commit while true
    func willStep()                            // ends a stroke under way (both)
    func editReplaced(geometryChanged: Bool)   // syncAspect, findMasks when needed
}
extension EditHistoryHosting {
    func commit(kind: EditStepKind = .edit)    // from settings didSet (not dragging, not replacing) and drag end
    func undo() ; func redo() ; var canUndo: Bool ; var canRedo: Bool
    func replaceEdit(_ s: EditSnapshot, saves: Bool)
    func undoAuto() ; var canUndoAuto: Bool
    func undoChanges(to opened: EditSnapshot)  // one step, so it can be undone
}
```

- Both models' `settings` didSet call `commit()` on the same condition:
  `!dragging && !isReplacing`. That's the Mac's rule today. The iPhone gains it, and its
  `loadingSettings` becomes `isReplacing`.
- `replaceEdit(_:saves:)` is the one way to set the whole edit without a step: opening, undo
  and redo, another device's edit. The iPhone's three hand-written versions in `load()`,
  `loadTheirs` and `takeFromLibrary` go.

**Differences between the apps, resolved:**

| | Now | After |
|---|---|---|
| iPhone history | none | `EditHistory` in the model; no buttons yet (owner, Dec 18) |
| Undo Auto | separate record, copied; the Mac's isn't redoable | a step of kind `.auto` on both |
| Undo Changes (iPhone) | `settings = opened`, no way back | one `.undoChanges` step, so the engine could undo it once the phone has buttons |
| Recipe from outside | Mac: one undo step. iPhone: replace, or ask when unsaved | both: one `.fromLibrary` step. The iPhone keeps asking when it has unsaved changes, because without undo buttons the step can't be reached. That prompt goes when the phone gets undo. |
| Remove draw bar's Undo (iPhone) | `removalsMade`, a list only for removals | marking steps first, then `history.undo()` above a floor set when Remove starts. Behaviour change: it also takes back other edits made inside Remove (a removal's eye, a deleted removal), in order. That's the same as ⌘Z on the Mac. |
| Marking steps | copied | kit `RemovalMarking` |
| Replacing without a step | `replacing` / `loadingSettings` | `isReplacing` plus `replaceEdit` |
| Reset's aspect sync | `cropping` / tab is Crop | geometry changed |
| Dots | cached on the iPhone / per redraw on the Mac | `changes`, cached, both |
| Reset All's name | `reset()` / `resetAll()` | `resetAll()` |

## Milestones

Each lands on its own: `swift test` in Packages/LightsmithKit, both apps built (the Apps
workflow), then `/simplify`, then the next milestone. A `/code-review` comes at the end.

**R1: the reset rule in the kit.**
- `EditTool`, `ColorPage`, `EditScope`, `resetting`/`isAdjusted`, `EditChanges`.
- PortraitSection's control lists exposed for scopes.
- The tests in section 1.
- The apps compile against the moved `EditTool`. No behaviour changes yet.

**R2: both models use it.**
- `EditResetting` in Shared; `changes` replaces `adjustedTools` and the Mac's per-redraw
  dots.
- The models' reset code, `PortraitSection.isAdjusted`/`isOverridden` and
  `EditorTool.isAdjusted` deleted; the geometry-change aspect sync; `resetAll()` on both.
- Check by hand: each tab's dot and Reset on both apps, Color's pages, a mask, Portrait All, a
  person, a section, a slider's accent title.

**R3: the history in the kit.**
- `EditSnapshot`, `EditStepKind`, `EditHistory`, `EditHistories`, `RemovalMarking`.
- The tests in section 3. No app changes.

**R4: the Mac uses it.**
- Undo Changes in the Edit menu (Decisions), through `undoChanges(to: opened)`.
- `EditHistoryHosting` in Shared. The Mac's stacks, `committed`, `Snapshot`, `Checkpoint`,
  `pushUndo`, `draftFloor`, `histories` and `autoUndo` go.
- Its marking uses `RemovalMarking`.
- Check by hand:
  - ⌘Z/⇧⌘Z through sliders, Auto (now redoable), Reset, a paste;
  - the Refinery stopping at its floor and Cancel;
  - ← → keeping each photo's history;
  - a change from the phone dropping the history.

**R5: the iPhone uses it (engine only).**
- `history` in `EditorModel`; `settings` didSet commits; `loadingSettings` becomes
  `isReplacing`/`replaceEdit`.
- Undo Auto, Undo Changes and `takeFromLibrary` become steps (the conflict prompt kept).
- The Remove draw bar uses marking steps plus a floor. `removalsMade` and `autoUndo` go.
- No new controls.
- Check on the phone:
  - Auto then Undo Auto;
  - Undo Changes;
  - a paste with and without unsaved changes;
  - Remove: mark, remove, Undo on the draw bar, Done;
  - leaving and reopening.

**R6: code review** of the whole range, with fixes.

## Not in this plan

- **Undo and redo buttons on the iPhone:** the engine is ready after R5. It needs a design: top
  bar buttons beside or instead of Undo Changes, or a shake gesture.
- **Edit menu titles** ("Undo Auto", "Undo Reset Portrait"): `EditStepKind` records what's
  needed, but no menu changes here.
- **The rest of docs/EDIT-SESSION-PLAN.md:** Auto's run (copied in both models), masks,
  rendering, autosave and other devices. Those types would then be owned by `EditSession`
  as they are.
- **Refinery page dots and curve tabs:** local and simple, so they stay as they are.

## Decisions (owner, Dec 18)

- **Color pages are Basic, Editor and Balance on both apps.** The kit's `ColorPage` is
  `basic`, `editor`, `balance`, and the iPhone's Ranges and Wheels are renamed.
- **The Mac gets Undo Changes**: back to the edit as it opened, as one undoable step, in the
  Edit menu (R4).

## As built (R1–R5)

Where the code differs from the shape above:

- **Scopes.** `.portrait(person:)` became `.person(FaceKey)`. `EditChanges` caches only the tools' and Color pages' dots; the rest are read directly, cheaply (a test pins the fast paths to the rule).
- **Step kinds.** `edit`, `auto`, `fromLibrary`, `undoChanges`. There's no `.reset` yet: a Reset is an ordinary step until the Edit menu names steps.
- **Checkpoints** are the history value itself (`checkpoint` returns it; `rollBack(to:)` puts it back), not a separate type.
- **No `EditHistories` or `RemovalMarking`.** The Mac keeps a plain dictionary of histories per variant. Marking steps stay in each app: they're a few lines each, and the iPhone's draw bar now undoes removals through the history and a floor set when Remove starts.
- **Shared glue.** `EditHistoryHosting` owns `setEdit` (the whole edit at once, no step), the didSet's commit rule (`commitsOnChange`), the edit as opened, Undo Changes and its enabled state, Undo Auto, pinning masks on regeneration, checkpoints and rollback (keeping refined edges), and a `willStep` hook that ends a stroke. The apps add only their own parts (finding masks, the Refinery's guard, haptics through `didReset`).
- **Undo Changes** on the Mac is in the toolbar's ⋯ menu, above Reset to Original. On both apps it's one step, so it can be undone.
- **`BatchEdit.Recipe`** is `EditSnapshot`: one type for an edit and its Auto baseline.
