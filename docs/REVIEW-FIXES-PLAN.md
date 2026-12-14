# Review fixes plan (library integration)

Code review of 2026-12-03 over the culling refactor, library engine, store protocol and
Google Drive store, on branch `claude/library-integration` at d018ad5. Findings below were
checked against the code. Fix in the order given; each fix lands with a test that fails
before it. Run `swift test` in Packages/LightsmithKit after each step (396 tests, 37 skipped
at d018ad5); `xcodegen generate` if files are added; release build + Stocks check before
installing on the phone.

## Step 1: Engine outbox (LightsmithLibrary.swift)

**1a. Skip superseded writes.** `flushOutbox` (~:479) iterates a snapshot. Before each
`perform`, `continue` unless `outbox[pending.slot]?.sequence == pending.sequence`. After the
`await` in `perform(.write)` (~:556), call `adopt` only if the slot still holds the same
sequence; otherwise merge `settled` into the catalog entry by Stamp (never overwrite a newer
local value).
- Test: a slow store (MemoryStore wrapper that suspends in `read`/`write` until released);
  queue S1, start flush, queue S2 for the same variant, release; catalog and store end at S2,
  and a following `updateVariant(name:)` keeps S2.

**1b. Deleted keepers stay deleted.** In `perform`, don't rebuild a missing catalog entry
from `pending.item` when the keeper was deleted (1a's check covers the case where
`deletePhoto` dropped the slot). `perform(.remove)` clears `entries[key]` and its preview.
- Test: delete during a slow flush; the keeper is not rewritten to the store and is gone
  from the catalog after the flush.

**1c. Stamps always newer than what they replace.** Where edits/deletes are stamped
(`now()` at ~:326, :341, :366 and tombstones), use `max(now(), current.modified.date + 1 ms)`
for the record being replaced (and the same device id rule as today).
- Test: device A with clock +1 h writes; device B (correct clock) edits A's version; B's
  edit wins in B's catalog and in the store. Same for a delete.

**1d. Pending removes win locally.** `ingest` skips keys with a pending `remove` in the
outbox. `keep` of a key with a pending remove: drop the queued remove and write the keeper
fresh (new item stamp), rather than `claim` adopting the doomed copy.
- Tests: offline delete + remote edit + reconcile → keeper stays gone locally; offline
  delete + keep same frame + flush → keeper exists in store.

**1e. ingest always merges by Stamp.** `ingest` (~:694–709) merges catalog and store
copies per record with `LibraryMerge` even when nothing is pending.
- Test: store `changes()` returns an older copy than the catalog holds → catalog keeps newer.

**1f. Staging is never cleared on a guess.** `cleanStaging` (~:669) deletes a staged
original for a key the catalog doesn't know only if `store.originalState(...).isStored`
(needs the item: take it from the outbox entry or a sidecar written at staging time; if
unknown, keep the file). 
- Test: keep, skip `save()`, rebuild the library from disk, `cleanStaging` → staged file
  still there while the store reports it not stored.

**Nits in this step:** replace the `Task.yield()` spin in `keep` (~:241) with a per-key
continuation wait; persist `sharedPreviewsDue` in the catalog save.

## Step 2: Migration and app library glue (AppLibrary.swift)

**2a. Library keeps aren't "Photos keepers to move".** `LibraryMigration.pending` (~:500)
skips keys where `model.saved[key] == key` (library ids) or `library.item(key) != nil`.
Also mark the key migrated when `AppKeepDestination.keep` lands in the library.
- Check on device: banner gone after keeping new frames with the library on.

**2b. No Photos fallback for library ids.** `AppKeepDestination.remove` (~:323): when
`id == key` (a library keeper), never call `photos.remove`; if the library isn't open yet,
open/wait for it, else return false. On success remove the key from `model.keptElsewhere`.

**2c. keptElsewhere vs in-flight keep.** In `toggleSelection`'s kept-elsewhere branch
(CullingModel+Picks.swift ~:43), ignore keys that are in the keep queue's in-flight/pending
set or `book.isWaiting`.

## Step 3: Drive change feed (DriveStore.swift)

**3a. Page token only after a full pass.** In `fetchChanges` (~:461) keep the start/snapshot
token in a local; assign `state.pageToken` only after records are fetched and duplicates
settled (where it's set today at ~:489).
- Test (FakeDrive): first `changes()` with `client.changes` failing → next `changes()`
  still reports every keeper.

**3b. Mirror drops only after success.** `forget` (~:540) and preview forgets (~:562),
and the drops at ~:632, ~:669: record drops in `Pass` and apply them to the mirror after the
pass succeeds, together with the token. (Mirror files and token are then consistent up to
`saveState()`; if killed before saving, the replayed change still finds the mirror entry.)
- Test: trash change + `fetchRecords` failure → next `changes()` reports the key removed.
  Relaunch-before-`saveState` variant with a new DriveStore on the same directory.

**3c. One folder setup.** `ensureFolders` (~:240) shares a single in-flight `Task`.
- Test: concurrent `claim` + `changes()` on an empty FakeDrive → one "Lightsmith Library".

## Step 4: Folder store (FolderStore.swift)

**4a. Never delete after a failed copy.** `mergeLocations` (~:456) and `tidyOriginals`
(~:497): `do { try fs.copy } catch { log; continue }` and remove the source only after the
copy succeeded (destination exists, right size). Use a coordinated read on the source so an
iCloud placeholder downloads.
- Test: LibraryFileSystem fake whose `copy` throws → source still there.

**4b. Unreadable folders aren't deleted.** `readFolder` distinguishes "no item.json yet"
from "read/write failed"; on failure the location stays live (keep the old index entry,
report nothing for it).
- Test: fake fs failing `read` for one folder → not in `removed`, index entry kept.

**4c. Item copies count.** `isRelevant` (~:260) uses `LibraryFolder.isItemFile`.
- Test: only "item (1).json" added → conflict merged and copy removed.

**4d. Merge keeps the loser on failure.** `mergeLocations` (~:432–462): if any variant or
item write failed, don't remove the loser folder (it's merged next pass).

**4e. claim checks the key.** `claim` (~:87) looks up `index[key]` first; claims without a
folder live outside the index (as MemoryStore does) so `changes()` can't purge them.

**4f. Write to a deleted keeper.** FolderStore `write` of a variant writes `item.json` when
it's missing (same rule as Drive and MemoryStore: writing brings the keeper back). State
this rule in LibraryStore.swift's `write` doc.

## Step 5: Protocol contract and shared tests

- LibraryStore.swift docs: write-after-remove revives; `putOriginal` with a different size
  never overwrites (pick: keep the first, report `.differs`/error) and make all three stores
  do that; whether own writes echo back from `changes()` (say they may; engine must
  tolerate); cursor advances in memory and survives relaunch only after `saveState()` so
  changes can repeat; `originalURL` is nil when the file is missing (fix FolderStore ~:149).
- `StoreContractTests`: one suite run against MemoryStore, FolderStore (temp dir) and
  DriveStore (FakeDrive): write after remove, claim of an existing key, putOriginal size
  mismatch, repeated changes after relaunch without saveState, remove then changes.

## Step 6: Drive app side (AppLibrary.swift, BackgroundUploads.swift, DriveAuth.swift)

- **Ordered handover:** run `enterBackground`/`enterForeground` through one serial task
  chain; `backgroundTransfer` returns nil unless uploads are paused; on a background launch
  start paused when `session.allTasks` is non-empty.
- **Sign-out:** cancel the pump and background tasks; delete the Drive sync directory and
  catalog (`Application Support/Library/Drive`, Drive state, mirror, upload list) so a
  different account starts clean.
- **Refresh vs sign-out:** DriveAuth keeps a sign-out generation; a refresh result from an
  older generation is dropped.
- **Small:** log `URLError.code` only (no URLs) in DriveStore (~:440, ~:954); map
  `quotaExceeded` to storage full only when the message/domain says storage, else rate
  limit; delete orphaned `Uploads/*.part` at launch when no task references them; stream the
  background body with a file copy rather than `readToEnd`; one in-flight download per
  original (share the Task).

## Not in scope

The revision check stays check-then-write (accepted design). `VisionGate.limit` and
`Shot.thumbnailImage` nits from the culling review. Culling-model tests via
`MemoryCullingStore` (`keep(id:key:prefetchNext:)` paths, `knownMerges`/`grouper`
persistence) can follow separately.

## Delivery

One commit per step on `claude/library-integration`, pushed; build, install, and tell the
owner what to check on the phone after steps 2 and 6.
