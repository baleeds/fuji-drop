# Library first (Nov 29, 2026)

Keepers used to be one flow: plug the camera in, choose, save, and only then edit. The camera had
to stay plugged in for everything. Now the app opens on your **Library** (what you've kept), and
the camera's card is a second view of the same screens.

## Decisions (from the owner)

- The Library is **only photos saved by Keepers** that are still in Photos.
- **One browser, two modes**: days → moments → viewer, over your keepers (Library) or over
  the card (Camera). No modal import.
- A **Library | Camera** switch at the top of the days screen, shown while a camera session
  exists. Plugging the camera in shows a banner ("X-T1 connected · Show card"); a Connect
  button covers the first time (iOS permission) and cameras that don't show up by themselves.
- Saving carries on whichever side you're on; the SaveBar sits under both.
- A day is **one full-width photo per moment**, in both modes (a Photos-style grid was tried
  and dropped: the owner prefers the big feed). A moment with more than one photo shows a stack
  icon and count. In Camera mode the save circle sits on the photo.
- Library moments are **the moments you saw when you picked**: each keeper remembers its
  moment when selected/saved. Saves from before this change group by time (bursts only).
- Library photos show **your edits**, with a small edited icon.
- Library viewer actions: **Edit**, **Remove from Keepers** (stays in Photos; the frame shows
  as unsaved next time that card is plugged in), **Delete from Photos**. Share is a follow-up.
- Import's day list does **not** mark days already gone through.

## Mode differences

| | Library | Camera |
|---|---|---|
| Photos | Keepers still in Photos | Everything on the card |
| Images | Photos (edits show) | Camera previews |
| Circle | none | tap to save |
| Viewer | Edit, Remove, Delete | Compare, Merge, Faces, Edit once saved |
| Star / flaws / scores | hidden | as before |
| Reconnect overlay | none | as before; switch to Library still works |

## Data

- `saved.v1` (`Shot.key` → Photos asset id) stays the source of truth for what's kept.
- `keepers.v1` (`Shot.key` → name, capture date, moment key) is written when a frame is
  selected and when it saves. The moment key is the key of the moment's first frame.
- Photos deleted outside Keepers drop out of the Library; with full Photos access their records
  are cleared too (so they're unsaved on the card again). With limited access nothing is cleared.
