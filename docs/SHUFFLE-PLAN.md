# Shuffle

A daily editing challenge: each day the library offers one good RAW that hasn't been edited, to
edit that day, with a streak. Shuffle was set aside in the library index plan
(docs/LIBRARY-INDEX-PLAN.md, "Designed for later: Shuffle") to be built on the index as its own
enhancement. The index, the catalog in `Library.sqlite` and the data layer
(docs/LIBRARY-DATA-PLAN.md) are now built and merged.

Status: steps 1–3 built (Dec 26, 2026) and merged to main (b90d1c0): the kit and the iPhone
card, with a done screen after the edit. Step 4, the Mac card, and Past Shuffles, built on `shuffle-mac`.

## What the owner asked for (Dec 24)

- A daily editing challenge on a random, good RAW, with a streak.
- It's its own enhancement, built on the index.
- Already settled in the index plan:
  - Shuffle history and skip reasons are the owner's decisions, so they are records, not
    index rows.
  - The same pick on both devices.

## Decisions (owner, Dec 26)

- **The pool:** RAWs only, and one photo per moment until burst duplicates are detected
  (replaced after step 1: bursts as one, below).
- **The edit goes on the main variant if it's still unedited, otherwise on a new variant.**
  The pool holds only unedited photos, so a new variant is for a photo edited after it was
  offered (on the other device, say) or one that comes back after "not now".
- **The streak:** the day's last chance can't be skipped; not editing it breaks the streak.
  No allowance for missed days for now.
- **"Not now" brings a photo back eventually.**
- **The iPhone first.**
- **Two skips a day:** three photos, the third can't be skipped.
- **"Not now" keeps a photo out for 90 days.**

- **When the pool runs out, a rematch:** a photo edited at least a year ago, edited again on
  a new variant without seeing the first edit, then the two side by side. Only then; the
  cutoffs aren't lowered.
- **Kept simple:** no briefs or moods for now (they stay under "Later").
- **The cutoffs (after step 1):** aesthetics at least 0.6, highlights clipped 2% or less,
  shadows 5% or less, the softest quarter left out, not a utility shot.
- **Bursts as one** in place of one per moment: of photos taken within 2 s of each other,
  only the best by aesthetics is in the pool (about 1,900 photos on Dec 26).

## What's already there

**The index (`analysis`, read through the `best` view)**, one row per photo, holds what a
quality gate needs:

| Gate | Column |
|---|---|
| Good | `aesthetics` (Vision, -1…1); the Quality filter already uses it |
| Sharp | `sharpness`; the Sharp filter leaves out the softest quarter for each preview size |
| No heavy clipping | `shadowsClipped`, `highlightsClipped` |
| Not a utility shot | `isUtility` (Vision); the Hide Utility filter |
| Faces and eyes | `faceCount`, `faceQuality`, `eyesOpen` |
| For a brief | `keywords` (and the `keyword` table), `light` (Auto's light class), `brightness`, `saturation`, `hue` |
| Similar scenes | `print` (feature print); More Like This (`LibrarySimilar`) |

**Elsewhere:**

- **Unedited:** the mirror has `variant.isEdited` for each variant, and the edit-state
  filter already finds unedited photos.
- **Moments:** each photo's item has `moment`, the key of its moment's first frame.
- **RAW:** `Original.kind` tells a RAF from a JPEG or HEIC.
- **Library-wide records:** presets and refined stocks are synced as `SharedRecord`s, one
  file each in `Presets/`, merged by `Stamp`. This works the same on the folder store and on
  Drive.

**Not there:**

- **Burst duplicates:** detecting them from feature prints is one of the index plan's later
  additions and hasn't been built. A moment is a coarser stand-in: one candidate per moment.
- **How many photos pass the gate:** not measured. The first build step measures it.

## The pool, measured (Dec 26, step 1)

On a copy of the iPhone's `Library.sqlite`, taken from the device on Dec 26, with a script
over the database (`analysis` through `best`, the mirror, and each catalog entry's item for
the original's kind and moment). The script isn't in the repo; the query moves into the kit
in step 2.

- **The library:** 11,230 photos, every one with an index row (all from the iPhone). 11,031
  main variants have never been edited.
- **Originals:** 11,129 RAF, 72 CR2, 13 DNG, 3 NEF, 13 merged.
- **Moments:** only 151 photos have one, so one photo per moment hardly thins the pool.
- **Spread of the index values:**

  | Column | 10% | 25% | 50% | 75% | 90% | 99% |
  |---|---|---|---|---|---|---|
  | aesthetics | 0.34 | 0.44 | 0.55 | 0.65 | 0.73 | 0.84 |
  | highlightsClipped | 0 | 0 | 0 | 0.0007 | 0.015 | 0.16 |
  | shadowsClipped | 0 | 0 | 0.0005 | 0.010 | 0.047 | 0.31 |

- **The pool by aesthetics cutoff:** RAW (RAF, CR2, NEF, DNG), main variant never edited,
  not a utility shot, not in the softest quarter (sharpness 162.9 or more), highlights
  clipped 2% or less, shadows 5% or less, one per moment. "Bursts as one" also keeps only the
  best of photos taken within 2 s (or 10 s) of each other.

  | Aesthetics at least | Photos | Within 2 s of another | Bursts as one (2 s) | (10 s) |
  |---|---|---|---|---|
  | 0.3 | 6,345 | 2,819 | 4,482 | 3,643 |
  | 0.5 | 4,289 | 1,878 | 3,043 | 2,514 |
  | 0.6 | 2,720 | 1,233 | 1,913 | 1,549 |
  | 0.7 | 1,159 | 522 | 829 | 684 |

- **Clipping:** at 0.6, tighter cutoffs (1% and 2%) leave 2,415 photos; looser ones (5% and
  10%) 2,915.
- **By year at 0.6** (before bursts are taken as one): 2014: 2, 2015: 155, 2016: 249,
  2017: 153, 2018: 617, 2019: 78, 2020: 262, 2021: 387, 2022: 199, 2023: 161, 2024: 318,
  2025: 138, undated: 1. By camera: X-T1 1,461, X-E1 1,088, X-E2 167, others 4.
- **A sample:** 30 photos at 0.6, bursts as one (2 s), seeded at random, shown to the owner
  as a contact sheet from the iPhone's small previews (kept out of the repo).

## Design (proposed)

### The day's photo

- **The gate is one query** over the mirror and `best`. A photo passes when it:
  - is a RAW (`Original.kind`);
  - has a main variant that has never been edited;
  - has an index row;
  - has aesthetics above a cutoff;
  - isn't in the softest quarter;
  - has highlights and shadows clipped below a cutoff;
  - isn't a utility shot;
  - has never been offered by Shuffle before.

  Of photos taken within 2 s of each other, only the best by aesthetics can pass.
- **The cutoffs aren't picked yet.** They are set from the measurement in step 1, aiming for a
  pool of at least a year of days, and you look over a sample before they're settled.
- **RAWs only, bursts as one** (owner, Dec 26).
- **The pick is seeded by the date,** so both devices choose the same photo from the same pool.
  The device that opens Shuffle first saves the pick as the day's record, and from then on the
  record is what both devices show. If both devices pick while offline, the newer `Stamp` wins,
  as for every other record. With the same pool both picks are the same photo anyway.

### The records

- **One `SharedRecord` per day:** `shuffle-<yyyy-mm-dd>.json` in `Presets/`, synced like
  presets.
- **Each record holds:** the date, the photo offered, what happened, and the reason for any
  skip. What happened is one of offered, edited or skipped. The skip reasons are:
  - not good enough;
  - a duplicate;
  - private;
  - not now.
- **History is the set of these records.** Every photo Shuffle has ever offered stays out of
  the pool, except one skipped as "not now", which comes back after 90 days (owner, Dec 26).
- **The number of files:** about 365 a year in `Presets/`. One file per month would mean far
  fewer files, but then two devices writing on the same day would conflict over the whole
  month. Per day is simpler. Every sync lists `Presets/`, so this needs checking on Drive
  once there are a few hundred files.

### Doing the challenge

- **You edit in the normal editor: the main variant if it's still unedited, otherwise a new
  variant** (owner, Dec 26). A Shuffle edit is an ordinary edit: it shows in the library,
  exports, and goes through Auto Miss marking as usual.
- **The day counts as done** when the variant is edited on that day, by the device's own
  calendar. The record notes which variant was edited and when.
- **Skipping** offers the next photo from the same seeded order and keeps the day open, up to
  the day's last chance, which can't be skipped: two skips a day (owner, Dec 26).
- **The streak** is the run of days, up to today, whose record is edited. A day not edited
  breaks it, and there's no allowance for missed days (owner, Dec 26). Today doesn't break it
  until it's over.

### Where it shows

- **The iPhone first** (owner, Dec 26), then the Mac: a Shuffle button in the library toolbar. It opens a card with the photo, the
  streak and two buttons: **Edit** and **Skip**. Edit opens the photo in the editor.
- **No notifications.**
- **The logic lives in the kit;** the apps keep only the card and the button. That covers the
  gate, the pick, the records and the streak (a `Shuffle` type next to `LibraryFeed`).

### Later, not in this plan

- **Briefs:** a short prompt for the day from the photo's keywords and light, such as "Golden
  hour: keep the warmth" or "Near monochrome: try black and white". A brief is only a
  suggestion, never a setting. Everything Auto sets stays a visible slider.
- **Compare:** after the edit, your past edits of similar scenes, using More Like This
  restricted to edited photos.
- **Burst duplicates** from feature prints, in place of the 2 s rule.

## Build plan (proposed)

Each step's design goes to you before it's built, as with the data plan.

1. **Measure the gate.** A test runs the gate query at a few cutoffs on each device's
   database and reports:
   - the pool's size;
   - how it splits by year and by camera;
   - a sample of about 30 photos at the proposed cutoffs, as a contact sheet.

   You set the cutoffs.
2. **The kit:** the `Shuffle` type (the gate, the seeded pick, the day records as
   `SharedRecord`s, the streak), with tests for the same pick on two libraries, a skip, a
   streak across days, and two devices picking offline.
3. **The iPhone:** the toolbar button and the card. You try it.
4. **The Mac:** the same card.

## As built

**Step 2, the kit (Dec 26).** `Library/Shuffle.swift`:

- `ShuffleDay`: one day's record (`shuffle-<day>.json` in `Presets/`), its offers in order with
  what became of each, synced like a preset. A done day beats one that isn't when two copies
  meet; otherwise the newest wins.
- The pool: one query over the mirror, `best` and the catalog's records (the original's kind
  read from `catalogEntry.item`, so no new column), then bursts as one (`MomentGrouper` at 2 s);
  a burst with an edited or offered photo is left out whole. On the Dec 26 copy of the
  iPhone's database: 1,911 photos, in 0.34 s on the Mac.
- The day's order: the pool sorted, then shuffled by a generator seeded from the day.
- Skips: refused on the third photo, and when no photo would come next.
- Rematches: a camera RAW whose main variant was last edited a year or more ago, including
  one edited through Shuffle; never one skipped or rematched before. Every edit in the library
  so far is from December 2026, so the first rematch can come in December 2027.
- The day is done when an edit is saved to today's photo (`updateVariant`), on the variant
  Shuffle chose once it has chosen one: the main variant if unedited, else a new variant
  "Shuffle Dec 26".
- A day with nothing to offer leaves no record, so it breaks the streak.
- A photo offered that has since left the library gives way to the next, without using up
  a chance.
- Tests: `ShuffleTests` (10).

**Step 3, the iPhone (Dec 26).** A Shuffle button in the Library's toolbar opens a sheet
(`ShuffleCard`): the photo whole, its name and date, a line saying which chance it is (or a
rematch, or done), the streak at the top left, Edit (the editor opens on the variant Shuffle
chose once the sheet has closed) and Skip, a menu of the four reasons, disabled on the last
chance. The card's state is `ShuffleModel` in `Apps/Shared`, for the Mac's card later; it
reloads when the library opens, when another device's day syncs, and at midnight.

**After the edit (owner, Dec 26).** Closing the editor opened from Shuffle shows the card again.
Once the day is done the card shows the streak large, the edit with "Hold to see before" (the
photo as it opened unedited, rendered from the original; a rematch's before is its earlier
edit), Keep Editing and Share.

**Step 4, the Mac (Dec 26).** A Shuffle button in the Library's toolbar (hidden while editing)
opens `MacShuffleCard`, a sheet with the iPhone card's content over the same `ShuffleModel`:
Edit (↵) and Skip, then once done the streak, the edit with hold for before, Keep Editing and
Export…. Edit closes the sheet and opens the photo in the gallery's editor; leaving the editor
shows the card again.


**Past Shuffles (owner, Dec 26).** Both cards have a Past Shuffles button (once a day is done):
a grid of every day done, newest first, each tile the variant edited that day with its date and
a tag for a rematch. A day opens the done screen for it: the edit with hold for before, Keep
Editing and Share (Export… on the Mac). Read from the day records (`shufflePast`), nothing new
stored: a tile shows the variant as it is now, so an edit made later shows there; a day whose
photo or variant is gone is left out, and so are days missed or skipped.

**Jump to Day (Jan 1, 2027).** Under the photo's name and date, on today's card, the done screen
and a past day, on both devices: closes the card and shows the day the photo was taken in the
Library. On the iPhone the day's grid opens scrolled to the photo; on the Mac the sidebar picks
the day, in the grid, the photo selected at its top. The button isn't there when the Library
doesn't have the photo (on the iPhone, also when the filters hide it).
