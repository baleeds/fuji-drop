# Keepers on the Mac (draft, Dec 3, 2026)

The Mac app runs on the same model as the iPhone (`KEEPERS-LIBRARY-PLAN.md`): one library in
the store the owner picks, the same import and culling engine, and the same editor engine
rendering the same recipes. This plan covers the Mac's **UI and flow**. On the desktop the app
is about getting through work quickly:

- a **library with nothing to organise**,
- **culling as the import**,
- **editing photos one after another**, and **batch edits** across photos.

Status: mockups only (terminal sketches below). Nothing is built.

## Decisions (from the owner, Dec 3)

- **Copy a day when it's opened.** Full RAFs come off the card for a day only once the owner
  opens that day in Import, not for the whole card: cards often hold old days that won't be
  looked at.
- **Culling keys.** A moment opens on its suggested best frame. **↵ keeps the frame on
  screen and moves to the next moment**, even if other frames in the moment are already kept.
  **Space toggles keep** on the frame on screen. There's no separate keep key (K). The rest
  of the key table below was agreed as proposed.
- **Faces in culling only when F is pressed.** It never opens by itself, even for group shots.
- **No "Needs export" view.** The ● dots on tiles are enough.
- **The day cache:** frames that weren't kept are removed when the card is ejected, or after
  about a week.
- **⌘V pastes with the choices last confirmed in Paste… (⇧⌘V).** The first time, it uses the
  sheet's defaults.
- **Running the image models ahead (the owner's idea)** starts when the editor opens on a
  day and covers the whole day. Browsing the Library doesn't start it.
- **A batch paste lands on each photo's main variant** by default. "As a new variant" is
  the option.
- **Corrections in a batch paste are copied one of two ways, the owner's choice each time:**
  **based on Auto** (the source's difference from its own Auto, added to each photo's Auto)
  or **same values** (the source's numbers as they are).

## Principles (proposed, to confirm)

- **The same flow as the iPhone, faster.** Days, then moments, then a photo, with Library
  and Import as views of one browser. On the Mac every decision in culling and editing
  should take one key, with the next item already loaded.
- **Status shows only when it means something:** export dots (none, ✓, ●), ⚠ for a missing
  original, and the store's state in one footer line. This follows the iPhone table in
  `KEEPERS-LIBRARY-PLAN.md` › Library and viewer.

## Library

- One tile per moment, laid out in rows by day. The tile shows the main variant, with a stack
  count when the moment has more than one keeper. It's never a contact sheet of every frame.
- **Sidebar:** All keepers, then years, months and days with counts. **Sources** lists a
  connected camera or card ("X-T1 · 212 new"), which opens Import.
- There are no albums, folders, import sessions or smart views. *(Decided:* no Needs
  export view; the ● dots are enough.)

```
┌─ Keepers ──────────────────────────────────────────────────────────────────────────────────────┐
│ ◀ ▶                          Library   Import   Edit                      Search ⌕   ↑ Export  │
├───────────────────┬────────────────────────────────────────────────────────────────────────────┤
│ LIBRARY           │  Sat 29 Nov · Hampstead Heath                      14 keepers · 9 moments  │
│  All keepers      │ ┌──────────────────┐ ┌──────────────────┐ ┌──────────────────┐ ┌─────────  │
│                   │ │                  │ │                  │ │                  │ │           │
│  ─────────────    │ │                  │ │             ❐ 3  │ │                  │ │           │
│  2026             │ │                  │ │                  │ │                  │ │           │
│   ▾ November      │ │                ● │ │                ✓ │ │                ✓ │ │           │
│     Sat 29     14 │ └──────────────────┘ └──────────────────┘ └──────────────────┘ └─────────  │
│     Thu 27      8 │  09:14               09:31 · 3 variants   10:02                10:05       │
│     Sun 23     31 │                                                                            │
│   ▸ October       │  Thu 27 Nov                                         8 keepers · 5 moments  │
│   ▸ September     │ ┌──────────────────┐ ┌──────────────────┐ ┌──────────────────┐ ┌─────────  │
│  ─────────────    │ │                  │ │                  │ │    ⚠ Original    │ │           │
│ SOURCES           │ │                  │ │                  │ │      missing     │ │           │
│  ⏏ X-T1 · 212 new │ │                  │ │                  │ │                  │ │           │
│  ⏏ SD card        │ │                  │ │                  │ │                  │ │           │
│                   │ └──────────────────┘ └──────────────────┘ └──────────────────┘ └─────────  │
├───────────────────┴────────────────────────────────────────────────────────────────────────────┤
│ Google Drive · up to date                                     ● changed since export   ✓ done  │
└────────────────────────────────────────────────────────────────────────────────────────────────┘
```

## Import and culling

### Copying the card (decided: a day at a time)

- **Previews for the whole card, full RAFs only for the open day.** Moments, scores and
  flaws come from each RAF's embedded preview, as on the iPhone. The spike measured those at
  1920×1280, about 682 KB in 107 ms each over the X-T1's cable
  (`spike-findings.md`). So every day on the card shows its moments and best frames without
  a full copy.
- **Opening a day starts copying its RAFs** to a local cache. Proposed order: the current
  moment and the next few first, then the rest of the day in moment order. Jumping ahead
  moves the copy with you.
- **Expected time:** the spike measured a full RAF at 33.3 MB in 1.41 s (23.6 MB/s) over the
  X-T1's USB. At that rate a 212-frame day takes about 5 minutes. Card-reader speed on the
  Mac isn't measured. The owner's estimate from experience is about 5 minutes for 150 photos
  (about 2 s per RAF).
- **Culling never waits for the copy** *(decided)*. At about 2 s per RAF, a moment of four
  frames takes about 8 s to copy, and deciding on it with ↵ can take a few seconds, so the
  copy falls behind:
  - **Judging uses previews.** They're there for the whole card, so moving on is never
    blocked.
  - **A keep counts at once.** The frame goes into the library when its RAF arrives. The
    "Kept 23 of 212" count includes it straight away.
  - **Compare and 100 % zoom need the RAF**, so opening them moves that moment to the front
    of the copy. Each pane shows the preview until then, then "RAW".
  - **Ejecting with keeps still copying asks first:** "4 kept frames are still copying".
- Days the owner hasn't opened sit under **older**: their moments are listed, but nothing
  copies.
- **Cache** (clearing decided; the rest proposed):
  - A kept frame's cached RAF becomes its staged original, so it isn't copied twice.
  - Frames that weren't kept are removed when the card is ejected, or after about a week, so
    a half-culled day can be picked up again.
  - Ejecting mid-copy, once you've confirmed it: the day carries on from previews, and copying
    (with any keeps still waiting) resumes when the card is back.
- Today's `RawCache` keeps 6 RAFs and is cleared when a session ends. On the Mac it becomes the
  day cache, with its size set per platform (`KEEPERS-LIBRARY-PLAN.md` › One engine on iPhone
  and Mac).

### Culling one moment at a time

- The suggested best frame is shown large, with the moment's frames below it, each with its
  score and flaw tips (`BestShot.Flaw`).
- **Keys** (decided). A moment opens on its suggested best frame.

| Key | Action |
|---|---|
| ↵ | keep the frame on screen and move to the next moment (adds to any already kept) |
| Space | toggle keep on the frame on screen (stay, to keep more) |
| 1–9 | show that frame |
| ← → | previous / next moment, without keeping |
| F | show or hide Faces |
| C | compare two frames |
| M | merge (bracket or burst, `STACK-PLAN.md`) |
| ⌫ | skip the moment (marked as seen, nothing kept) |

  For example: Space on frame 2, then ↵ on frame 4 keeps both. Space on frame 2, then → keeps
  only frame 2. ↵ on a frame just unkept with Space keeps it again.

- Frames already kept on any device show as done ("kept anywhere counts"). The sidebar can
  hide moments that are already kept.

```
┌───────────────────────┬──────────────────────────────────────────────┐
│ CARD · X-T1           │  Moment 7 of 41 · 11:42 · burst of 5         │
│  Sat 29 Nov  212      │                                              │
│   ↓ copying 88 of 212 │                                              │
│   ✓ 1–6  done         │                 frame 3                      │
│   ▸ 7   ●○○○○         │                                              │
│     8   ○○            │                                              │
│  Fri 28 Nov   46      │                                              │
│  ─ older ─────────    │                                              │
│  Sun 12 Oct   93  ⋯   │                                              │
│  Sat 11 Oct  140  ⋯   │                                              │
└───────────────────────┴──────────────────────────────────────────────┘
```

```
┌─ Keepers ─ Import · X-T1 ──────────────────────────────────────────────────────────────────────┐
│ ◀ ▶                          Library   Import   Edit               Kept 23 of 212 · ⏏ Eject    │
├───────────────────┬────────────────────────────────────────────────────────────────────────────┤
│ CARD · X-T1       │  Moment 7 of 41 · 11:42 · burst of 5                     ← prev   next →   │
│  Sat 29 Nov  212  │ ┌──────────────────────────────────────────────────────────────────────┐   │
│   ✓ 1–6  done     │ │                                                                      │   │
│   ▸ 7   ●○○○○     │ │                                                                      │   │
│     8   ○○        │ │                      frame 3 · large, fit to window                  │   │
│     9   ○         │ │                                                                      │   │
│    10   ○○○       │ │                                                                      │   │
│    …              │ │                                                                      │   │
│  Fri 28 Nov   46  │ └──────────────────────────────────────────────────────────────────────┘   │
│                   │  ┌────────┐ ┌────────┐ ┏━━━━━━━━┓ ┌────────┐ ┌────────┐                    │
│ ONLY SHOW         │  │        │ │  eyes  │ ┃   ★    ┃ │  soft  │ │        │                    │
│  ☐ already kept   │  │   1    │ │ closed │ ┃   3    ┃ │ focus  │ │   5    │                    │
│  ☑ undecided      │  └────────┘ └────────┘ ┗━━━━━━━━┛ └────────┘ └────────┘                    │
│                   │    72         41          ★ 88       38         70                         │
├───────────────────┴────────────────────────────────────────────────────────────────────────────┤
│ ↵ keep + next  Space keep/unkeep  1–9 show frame  ← → moment  C compare  M merge  ⌫ skip       │
└────────────────────────────────────────────────────────────────────────────────────────────────┘
```

### Faces

The phone's Faces panel (`FacesPanel` in `MomentViewer.swift`) comes to the Mac: one row
per person and one column per frame, so the frame where everyone looks good stands out. It
helps most with group shots.

- **F shows or hides it** *(decided: only with F, never automatically)*.
- **Proposed:**
  - The on/off setting is remembered, as on the phone.
  - On the Mac the face rows sit **under the filmstrip in the same columns**, where the phone
    swaps the filmstrip out. Frame 3's faces are directly under frame 3.
  - Each column ends with a short summary ("1 eyes", "1 blur", "all good") from the same
    checks as the phone ("still finding faces", faces not found, eyes closed).
  - Clicking a face shows its frame. Space and ↵ then work as usual.

```
┌─ Keepers ─ Import · X-T1 ──────────────────────────────────────────────────────────────────────┐
│ ◀ ▶                          Library   Import   Edit               Kept 23 of 212 · ⏏ Eject    │
├───────────────────┬────────────────────────────────────────────────────────────────────────────┤
│ CARD · X-T1       │  Moment 9 of 41 · 12:10 · burst of 5                     ← prev   next →   │
│  Sat 29 Nov  212  │ ┌──────────────────────────────────────────────────────────────────────┐   │
│   ✓ 1–8  done     │ │                                                                      │   │
│   ▸ 9   ○○○○●     │ │                      frame 5 · group of three                        │   │
│    10   ○○○       │ │                                                                      │   │
│    …              │ └──────────────────────────────────────────────────────────────────────┘   │
│                   │           1          2          3          4        ┏━━ 5 ━━┓              │
│                   │  frames ┌──────┐   ┌──────┐   ┌──────┐   ┌──────┐   ┃   ★   ┃              │
│                   │         └──────┘   └──────┘   └──────┘   └──────┘   ┗━━━━━━━┛              │
│                   │  ────────────────────────────────────────────────────────────────          │
│                   │  face A ┌──────┐   ┌──────┐   ┌──────┐   ┌──────┐   ┌──────┐               │
│                   │         └──────┘   └─eyes─┘   └──────┘   └──────┘   └──────┘               │
│                   │  face B ┌──────┐   ┌──────┐   ┌──────┐   ┌──────┐   ┌──────┐               │
│                   │         └──────┘   └──────┘   └─eyes─┘   └──────┘   └──────┘               │
│                   │  face C ┌──────┐   ┌──────┐   ┌──────┐   ┌──────┐   ┌──────┐               │
│                   │         └─eyes─┘   └──────┘   └──────┘   └─blur─┘   └──────┘               │
│                   │          1 eyes     1 eyes     1 eyes     1 blur     all good              │
├───────────────────┴────────────────────────────────────────────────────────────────────────────┤
│ ↵ keep + next  Space keep/unkeep  1–9 show frame  F faces  ← → moment  C compare  ⌫ skip       │
└────────────────────────────────────────────────────────────────────────────────────────────────┘
```

### Compare

Two frames side by side, zoomed together and locked to 100 % (Z), because burst frames are
usually decided on focus. ← → swaps the right-hand frame. Space toggles keep on the left frame, ⇧Space on the right,
and ↵ keeps the left frame and moves to the next moment. Each of these must also work with
the mouse, for example a Keep button under each frame *(decided)*.

```
┌─ Keepers ─ Compare · Moment 7 ───────────────────────────────────────────────────────────────────┐
│ ┌──────────────────────────────────────────────┐ ┌─────────────────────────────────────────────┐ │
│ │                                              │ │                                             │ │
│ │                                              │ │                                             │ │
│ │               frame 3  ★                     │ │              frame 5                        │ │
│ │                                              │ │                                             │ │
│ │                                              │ │                                             │ │
│ │                                              │ │                                             │ │
│ └──────────────────────────────────────────────┘ └─────────────────────────────────────────────┘ │
│   1/250 · f/2 · ISO 400     sharpness 0.91          1/250 · f/2 · ISO 400     sharpness 0.62     │
│                                                                                                  │
│   Z zoom both 100%   ← → swap right   Space keep left   ⇧Space keep right   ↵ keep + next        │
└──────────────────────────────────────────────────────────────────────────────────────────────────┘
```

## Editing one photo after another

- **Autosave** (from `KEEPERS-LIBRARY-PLAN.md`): ← → moves to the next photo with no save step.
- **Load the next photo ahead:** download the original if it's in the cloud, decode the RAW,
  and find faces and masks for the next photo while the current one is open. The phone allows
  two Vision requests at a time; on the Mac that's a setting.
- **Run the image models on the whole day (the owner's idea; trigger and range decided,
  the rest proposed).** It starts only when the editor opens on a day, not when browsing the
  Library, and covers the whole day. When the editor opens, the models run ahead over that day's keepers in filmstrip order,
  starting from the open photo: the analysis decode, faces and face parts, people, subject and
  scene masks, the scene classifier, and Auto's solve where a keeper has none yet. The
  results are cached on this Mac, keyed by original and model version, the way
  `SavedAnalysis` already keys scores (and thrown away when the OS changes Vision's models).
  Moving to the next photo then only renders. Masks stay out of recipes (rule 5): this is a
  device cache, not synced.
  - **Priority:** the photo on screen first, then its neighbours, then the rest of the day.
    Background work gives way whenever the editor needs the GPU.
  - **Limits:** `VisionGate`'s two-at-a-time limit becomes a Mac setting. Originals still in
    the cloud download in the same order.
  - **Batch paste benefits too:** by-region and based-on-Auto pastes need each photo's masks
    and Auto, so a day that's already been processed pastes at once.
- Every keeper starts from Auto, so desktop editing is mostly checking and adjusting Auto. The
  panel shows that Auto ran, with Redo, and the sliders start at Auto's values.
- The filmstrip holds the open day's keepers, each with its export dot.
- **Keys (proposed):** ⌘C copy edit, ⌘V paste (last settings), ⇧⌘V Paste…, ⌘D duplicate as
  variant, `\` before/after, ⌘Z / ⇧⌘Z undo and redo.

```
┌─ Keepers ─ Edit · Sat 29 Nov · 6 of 14 ──────────────────────────────────────────────────────────┐
│ ◀ ▶                          Library   Import   Edit           ↶ ↷    ◐ Before   Variants ▾      │
├──────────────────────────────────────────────────────────────────────┬───────────────────────────┤
│                                                                      │ Auto ✓ applied   Redo     │
│                                                                      │───────────────────────────│
│                                                                      │ ▾ Look                    │
│                                                                      │   Classic Chrome   70%    │
│                                                                      │ ▾ Light                   │
│                           photo                                      │   Exposure  ───●── +0.4   │
│                                                                      │   Highlights ─●─── -30    │
│                                                                      │   Shadows   ───●──  +18   │
│                                                                      │ ▸ White balance           │
│                                                                      │ ▸ Colour                  │
│                                                                      │ ▸ Detail                  │
│                                                                      │ ▸ Faces & masks           │
│                                                                      │ ▸ Crop & straighten       │
├──────────────────────────────────────────────────────────────────────┴───────────────────────────┤
│ ┌────┐┌────┐┌────┐┌────┐┌────┐┏━━━━┓┌────┐┌────┐┌────┐┌────┐┌────┐┌────┐┌────┐┌────┐             │
│ │ ✓  ││ ✓  ││ ✓  ││ ●  ││    │┃    ┃│    ││    ││    ││    ││    ││    ││    ││    │             │
│ └────┘└────┘└────┘└────┘└────┘┗━━━━┛└────┘└────┘└────┘└────┘└────┘└────┘└────┘└────┘             │
│ ←/→ next photo (autosaves)  ⌘C copy edit  ⌘V paste  ⇧⌘V paste…  ⌘D new variant  \ before         │
└──────────────────────────────────────────────────────────────────────────────────────────────────┘
```

## Batch edits

Select photos in the filmstrip or a day, then paste. ⌘V pastes with the choices last
confirmed in the sheet, or the sheet's defaults the first time *(decided)*. ⇧⌘V opens the
sheet. Settings fall into four groups.

| Group | What | How it's copied |
|---|---|---|
| **The look** | film stock and intensity, colour mixer and wheels, grain, halation, vignette | as is |
| **Corrections** | exposure, highlights and shadows, white balance | **based on Auto** or **same values** *(decided: owner's choice)* |
| **By region** | sky, faces, subject, and the other masks | the region's settings, applied to the region found again on each photo |
| **Never by default** | crop, straighten, rotation | only when ticked |

- **Where it lands:** each photo's main variant *(decided)*, or a new variant. One undo
  reverses the whole paste.
- **Proposed details for "based on Auto":**
  - The toggle sits on Corrections only: a difference from Auto doesn't mean anything for a
    film stock or grain. Region exposure follows the same toggle.
  - The paste is worked out once, when you paste, into ordinary values in each recipe. A
    later, better Auto doesn't move a pasted photo.
  - White balance differences are in mireds, so the same warming looks alike on warm and cool
    photos. Same values copies Kelvin and tint exactly.
  - If the source has no Auto baseline (reset to the original, or edited before the
    baseline existed), "based on Auto" is greyed out ("No Auto to compare with").
  - The sheet remembers the last choice. Same values suits a series in one light (a studio,
    a portrait session); based on Auto suits a day out in changing light.
- Regions: recipes store settings, not masks (`KEEPERS-LIBRARY-PLAN.md`, rule 5), so a pasted
  Sky adjustment applies to each photo's own sky. A photo without that region is left alone.

```
┌─ Paste edit to 5 photos ─────────────────────────────────────────┐
│  From DSCF2731 · "Classic Chrome"                                │
│                                                                  │
│  THE LOOK              copied as is                              │
│   ☑ Film stock & intensity      Classic Chrome · 70%             │
│   ☑ Colour mixer & wheels                                        │
│   ☑ Grain                                                        │
│                                                                  │
│  CORRECTIONS        ┌───────────────┬───────────────┐            │
│                     │ ● Auto + diff │   Same values │            │
│                     └───────────────┴───────────────┘            │
│   ☑ Exposure                    Auto  +0.3                       │
│   ☑ Highlights & shadows        Auto  −10 / +5                   │
│   ☐ White balance               Auto  +150 K                     │
│                                                                  │
│  BY REGION             found again on each photo                 │
│   ☑ Sky                         Texture −12, Exposure −0.2       │
│   ☐ Faces                                                        │
│                                                                  │
│  NEVER BY DEFAULT                                                │
│   ☐ Crop & straighten                                            │
│                                                                  │
│  Apply to   ◉ each photo's main variant   ○ as a new variant     │
│                                                                  │
│                                       Cancel     Paste to 5      │
└──────────────────────────────────────────────────────────────────┘
```

## Technical

- **The Auto baseline (needed for "based on Auto").** Today a `Variant` stores only the
  final `settings: EditSettings`. Once a slider moves, Auto's own numbers are lost.
  Proposed: add `auto: EditSettings?` to `Variant` (`LibraryRecords.swift`), set when Auto
  runs (the keeper's first variant, and Redo) and cleared by Reset to original. Duplicate as
  variant copies it. It's optional and older records decode without it, so this bumps
  `Variant.currentVersion` only if an older app would otherwise drop it on write (to check
  against the "newer record wins" rule).
- **Paste for a photo without a baseline:** the paste runs Auto on that photo first, which is
  slower and needs its original. The paste queue shows progress, like the export queue.
- **Two devices:** a paste to 30 photos made while the phone is offline is the likeliest
  source of conflicts. Merging is per variant and the newest wins, as on the iPhone. Worth a
  two-device test against `MemoryStore`.
- The day cache, culling model and paste logic belong in `FujiDropKit` (no AppKit), next to
  the culling model being extracted from `ImportModel`.

## Open questions

- None open at the moment. Proposals marked *proposed* above still need the owner's yes.
