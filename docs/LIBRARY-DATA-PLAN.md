# The library as a data access layer

The library reads what each screen or action needs from the database and the other sources
(preview files, the store), behind a cache layer that can't go wrong, rather than holding the
whole catalog in memory. It follows the library index (docs/LIBRARY-INDEX-PLAN.md, done), which
put the catalog, the mirror and the index in `Library.sqlite`.

Status: **done** (Dec 25, 2026): steps 1–5 built on `library-data`, merged to main (efa9026).
Later, if wanted (not planned): photo details read only for the slots on screen (the feed still
reads every photo's after the first page, ~1.2 s in the background, ~50 MB).

## What the owner asked for (Dec 25)

- Eventually: jump quickly through the feed to a point in time, like Google Photos' scrubber.
  That needs a very fast load of counts and the details that arrange the feed (dates, shapes),
  with thumbnails pulled in as slots need them.
- The library becomes the data access layer: it reads from the database and the other sources,
  behind a cache layer that can't go wrong.
- The same logic on both apps, as much of it in the kit as possible.

## Where it stands (measured Dec 25, iPhone, 11,230 photos)

- Opening the library decodes the whole catalog into memory: 1.7 s across the cores (2.9 s on
  one), on the main thread, before the days screen can show. Free memory fell ~175 MB while it
  loaded (3,282 to 3,107 MB in `render.log`).
- From launch to the days showing: 2.8 s (`LaunchTimeline` in `render.log`).
- The screens already read only the mirror. Fetching every mirror row (photos and variants)
  took 0.09 s; building the listing from them 0.8 s across the cores.
- Each variant row already holds its picture's shape (`variant.aspect`), so a layout of the
  whole library needs only the mirror's dates and shapes.

## What reads the whole in-memory catalog today

85 places look up one photo by key. These are the ones that read every photo, by the data
they need:

| Need | Where (`LightsmithLibrary` unless named) | Data |
|---|---|---|
| Every key, the count, every item by date | `keys`, `count`, `items` (editor, edit export, `LibraryListing`), `sendIndexMonths` | key, capture date: in the mirror |
| Preview upkeep, each sync pass | `makeSmallPreviews`, `missingPreviews`, `variantsMissingPreviews`, `previewlessPhotos`, `sendMissingSharedPreviews`, `sendMissingSmallPreviews` | preview tags, main and other variants, then a file check per photo |
| What's in the edits | `autoMisses` (Export Auto Misses), `onOlderVersions` and `stockVersionsArrived` (refined stocks) | each variant's Auto Miss (in the mirror), its refined stock version (not) |
| Originals | `reconcile` (originals not seen yet), `originalsChanged` | `originalSeen` (not in the mirror) |
| Mirror upkeep | `updateMirror` (full check: every key against its row) | keys, original status |
| Saving | `save()`: only the changed entries; every entry only when rewriting | changed keys |

Some of these run per sync pass over every photo (the preview upkeep checks a file for each).

## Decisions (owner, Dec 25)

- **Three levels of data.** The layout: every photo's key, date and shape, from the mirror,
  for the whole library at once. Photo details (name, variants, edit state): read for the
  slots on screen and near it. The full entry (the record, every variant's settings): read
  when acting on a photo, through the cache.
- **The cache.** Every write goes through the library, which updates the cache and the
  database together; anything cached is checked against the change token the records already
  carry (a variant's change, a preview's version); each cache has a size limit and one owner.
  Thumbnails keep the image cache, keyed by preview version.
- **Both apps, the same logic,** as much of it in the kit as possible, the scrubber included.

## Build plan (owner, Dec 25)

A commit each, with timings and memory on the phone before and after.

1. **The columns the scans need,** filled from the records by a migration and kept up by
   writes: preview tags, original seen, each variant's refined stock version. No change in
   behaviour.
2. **The catalog table backed by the database and the cache:** a photo's entry read when it's
   needed, not the whole catalog at launch.
3. **The scans as queries,** over the mirror and the new columns.
4. **A first page at launch:** the newest photos first, the rest after.
5. **The scrubber,** on both apps, from the layout level.

## The scrubber (owner, Dec 25)

- A track on the right edge, its handle following the scroll position; year labels along it,
  the month in a bubble while dragging, the list moving to that day as it's dragged.
- **By scroll length:** each day takes the track its height takes in the list (busy months
  more, quiet years less), so the handle and the scroll agree.
- **Mac:** it replaces the grid's scroll bar: always there, year labels on hover.
- **iPhone:** over the days list only (a day's grid is short); shows while scrolling, fades.
- Shared: the timeline (`LibraryTimeline`, in the kit) and the track (`Apps/Shared`); each app
  gives its days' heights (iPhone: one card height; Mac: the day's rows from its photos' shapes)
  and scrolls to a day.

## As built (Dec 25)

1. 6f9e0cd. `catalogEntry` gained the item record, capture date, main variant, preview tags,
   original seen and first seen; `catalogVariant` has a row per live variant (created, refined
   version, Auto Miss). Migration v6 fills them; each open refills rows an older build rewrote.
2. 7241275. `EntryTable` holds the keys; an entry is read from the database when needed and kept
   decoded in a cache of 512. Entries written since the last save are held (the truth) until
   the save writes them. `catalog.plist` is moved by the first save.
3. 41e1a86. The scans read `CatalogScan`s: an SQL condition on the stored rows, and the same
   test of held entries. A scan that can't read the database does nothing that pass.
4. dd65d43. The feed shows the newest 300 photos (whole days) from one date-bounded mirror read,
   then every photo (`LibraryFeed.partial` until then). The apps restore the last place and set
   culling's kept-elsewhere only once the listing is whole.

Measured on the iPhone (11,230 photos, release build, Dec 25; `LaunchTimeline` in `render.log`),
before (main, 11:31) and after (two launches, 13:09):

| | Before | After |
|---|---|---|
| Library open (catalog read) | 1.94 s | 0.23 s |
| Days screen showing photos | 2.86 s (all) | 0.36 s (first page: 306 photos, 27 days) |
| Every photo listed | 2.86 s | 1.15 s |
| Mirror's full check done | 8.3 s | 7.2 s |
| Free memory at "feed shown" | 3,088 MB | 3,186 MB |

The v6 migration, once, at the first launch: the catalog read at 2.56 s that time (~2.2 s
filling the columns). Free memory before had a model load during the open, so the ~100 MB is
approximate.

5. 9450e48. The scrubber, as decided above. The Mac's timeline is laid out again only when the
   shown days or the width change; on the iPhone only the handle takes a touch.
   After the owner tried it (7085336, ebdc7f9): the year labels read across (they had wrapped a
   digit to a line); scrolling faster than 2 screens a second shows the month and the years, as
   dragging does, on both apps, until the track fades. Only the user's scrolling is measured,
   not a jump such as restoring the place.
