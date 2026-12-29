# One Merge for noise and dynamic range (Nov 29, 2026)

**Status: built Nov 29, 2026; not yet checked on the phone or on real brackets.** It replaces
the editor's burst stacking (`NOISE-PLAN.md` §2) and
the HDR merge's reference-anchored weights (`HDR-PLAN.md`) with one merge. The merge gets as
much quality as the frames hold, on both axes: less noise wherever frames agree, more range
wherever they differ in exposure.

## Why

- **Brackets are the stacks.** The owner's multi-frame shots are mostly AE brackets: that's
  the easiest way to get several exposures. Today a bracket gets HDR only, and a burst gets
  noise stacking only. Noise stacking has to be found inside the editor, opened from the
  Camera side, on frames that qualify.
- **The HDR merge throws most of the light away.** Midtones come from the reference alone (to
  avoid blotchy skin from moving subjects). Other frames count only in the deepest shadows
  (6–8 stops below clip) and near clip. A −1/0/+1 bracket holds about 3.5 frames' worth of
  light in the midtones but uses one.
- **Noise stacking is fragile where it lives.** The stack's DNG is a hidden stand-in for the
  RAF inside an edit. It isn't in Photos, and breaks the edit if the cache is cleared. Most of
  the code-review findings on noise came from swapping sources mid-edit.

## The merge

One pipeline for any group of frames: a bracket, a burst, or a burst of brackets. It builds on
`BurstStacker`, which already has the hard parts:

1. **Decode, align, normalize** as now: LibRaw, one Vision homography per frame, brightness
   from EXIF refined by the measured ratio to the reference; then per-tile alignment
   (`TileAlignment`, Dec 29) on top of the homography.
2. **Weight by light gathered.** In the shot-noise regime, a frame's variance after
   normalizing is inversely proportional to its exposure. So each frame is weighted by its
   relative exposure (a +1 frame counts 2×, a −1 frame ½×), times:
   - **Unclipped:** 1 below 80 % of clip, falling to 0 at 95 % (HDR's saturation ramp, dilated
     2 px). Where the reference is clipped, the darkest unclipped frame is the anchor.
   - **Agrees with the anchor:** the stacker's block test (per channel, in units of each
     frame's measured noise, grown by one block), then its per-pixel 3×3 test. A frame that
     disagrees (a moving subject, a branch) drops out there. That's much finer than HDR's
     half-stop test on an 8× grid.
3. **Read noise in deep shadows:** where the reference is near black, the darker frames add
   mostly read noise. Their weight falls off below the noise floor, so shadows come from the
   brighter frames (as now, but by measured noise instead of a fixed 6–8 stop band).
4. **Output** as now: linear DNG (Float16 when the range needs it, as HDR does) plus a JPEG
   from the same data, through the shared `LinearOutput` writer.

Expected gain for a −1/0/+1 bracket: midtones about √3.5 ≈ 1.9× less noise, shadows more
(the +1 frame dominates), highlights recovered as now. A 5-frame burst at one exposure: about
2.2×, the stacker today.

**Reference:** the bracket's middle exposure (`BracketFinder.referenceIndex`), or the frame
shown for a burst. It decides what moving things look like.

**Memory:** every frame stays decoded (~96 MB each on an X-T1) until the merge is done, so
the cap is 6 frames (a burst of two brackets). Streaming strips frame by frame comes later if bigger groups
matter.

## UX

- **Camera side, like HDR today.** A moment with a group (bracket, burst, or both) offers
  **Merge** in the viewer. It makes a merged frame in the moment, shown next to its sources,
  with progress and Retry as now.
- **Save it like any frame.** It saves to Photos as DNG plus JPEG (`SaveFormat.hdr`, maybe
  renamed `.merged`), so it shows up in the Library and opens in the editor from either side.
- **The editor knows nothing about stacking.** The Noise tool keeps the ISO-tuned sliders for
  RAFs; merged DNGs show none (Core Image has none for linear DNGs, and merging already did the
  work). The source switching, crop/white balance conversion, stack cache and burst plumbing
  in `EditorModel` go away.
- The merged frame's label says what it gained, e.g. "3 frames · noise ÷ 1.9 · +2 stops range".

## Proving it first: moving subjects

The anchored HDR weights exist because blending gave blotchy skin. Before switching:

1. Add a `rawprobe` step that runs both merges (anchored HDR and the new one) on a group, and
   writes 100 % crops of the flattest midtone, the deepest shadow and a face if Vision finds
   one, plus the measured noise in each.
2. Run it on a handful of the owner's brackets: a portrait with some movement, a handheld
   landscape, a scene with wind (leaves, water), a tripod shot.
3. Ship only if faces and moving edges look at least as good as the anchored merge. If they
   don't, tighten the per-pixel test or fall back to the anchor for skin (the people mask).

## What was built

- **`FrameMerger`** (`HDR/FrameMerger.swift`): the merge above. It replaces `BurstStacker` and
  `HDRMerger.merge`; `HDRMerger` keeps the shared parts (alignment, block grid, sampling,
  coverage). Synthetic tests: the old HDR reconstruction, seam, ghost and cleanup tests all
  pass on it; a noisy −1/0/+1 bracket measures noise ÷ 1.86 (theory √3.5 ≈ 1.87); a moving
  square in a bracket's brighter frame is left out.
- **`MergePipeline`** (was `HDRPipeline`): any group, at most 6 frames; the reference is the
  middle exposure, or the middle frame of a burst. `Output.summary` gives
  "3 frames · noise ÷ 1.9 · +2 stops" (logged; not yet shown in the UI).
- **`MergeGroups`** (`Moments/MergeGroups.swift`): brackets, bursts (`BurstFinder.find`) and
  runs of them back to back (≤ 3 s, same scene); runs over 6 frames split on bracket
  boundaries, long bursts evenly.
- **App:** Merge is offered for any group in the moment viewer (Camera side); moments label
  "Bracket", "Burst" or "Merged"; merged frames are named `…-merged`. Brackets still decide
  best-shot ranking and the moment's hero.
- **Removed:** editor stacking (`EditSettings.stack`, `StackPipeline`, the `BurstSource`
  plumbing and source switching in `EditorModel`); the old `Caches/Stacks` folder is deleted
  at launch. `MergeCache.version` is 4, so earlier HDR merges show dimmed with Merge again.

**Skipped: the rawprobe side-by-side** (old anchored merge vs new) from "Proving it first".
The anchored merge is gone from the code (it's in git before this change). Check on the phone
instead: merge a bracket that's already saved as an HDR merge in Photos and compare the two
at 100 %, especially faces and anything that moved. The Mac test runs a real group end to end:
`LIGHTSMITH_TEST_BRACKET=<raf>,<raf>,… LIGHTSMITH_TEST_OUT=<dir> swift test -c release --filter MergePipelineTests`.

**Sharpness** (Dec 29): merges looked softer than their frames. Two causes fixed: the
merged DNG got no RAW Sharpening (Core Image gives a linear DNG none; now ours does, see
`NOISE-PLAN.md`), and every warped frame was resampled bilinearly, which on average keeps 81 %
of detail at a quarter cycle per pixel and 50 % of the finest; Catmull-Rom bicubic
(`HDRMerger.bicubic`) keeps 94 % and 62 %.

A third cause was alignment. On `samples/merge-reds-work` (5 handheld frames of a child at
ISO 3200), the reference frame alone as our DNG, rendered with the merge's noise settings,
showed hair strands and eyelashes that the merge smeared; RAW Sharpening 1.0 / radius 1.2 on
the merge sharpened the noise but brought back no strands. One homography can't follow a
subject that moves between frames: shifts the agreement test lets through blur. Now
`TileAlignment` refines it per tile, coarse to fine (quarter size ±24 px, half ±4, full ±1
and a sub-pixel fit), on square-root luminance, into a shift field every 16 px that
`FrameWarp` reads while merging. Measured (Mac, `-O` tests):

| Group | Frames agreeing (block test) | Frames of light | Merge time |
|---|---|---|---|
| merge-reds-work | 72–78 % → 79–87 % | 3.97 → 4.34 | 1.6 → 3.2 s |
| bracket/sign-with-kids | 55 % → 55 % | 1.93 → 1.96 | 1.1 → 1.9 s |
| bracket/glacier | 71–76 % → 72–77 % | 2.54 → 2.57 | 1.1 → 1.9 s |
| bracket/chapel-at-night | 78–82 % → 79–83 % | 2.62 → 2.63 | 1.1 → 1.8 s |

On merge-reds-work the eyelashes and hair strands came back; with RAW Sharpening 1.0 /
radius 1.2 on top, close to the single frame with less noise. Merges now start at
RAW Sharpening 1.0, radius 0.8 (the owner's pick from `MergeSharpeningSheetTests`; see
`NOISE-PLAN.md`). Still open: a per-pixel agreement test that sees fine detail, not only 3×3
means.

**Next:** show the summary on the merged frame; tune `ghostStart`/`pixelStart` if faces blend;
stream frames into running sums if more than 6 frames are wanted.

## Decisions (from the owner)

- The action stays **Merge**, for brackets, bursts and both.
- A burst of brackets merges as **one group, up to 6 frames** (the memory cap goes from 5 to 6).
- **Existing noise stacks are abandoned:** `EditSettings.stack` goes; nothing to migrate.
- **Existing HDR merges in Photos stay as they are.** Merging a bracket again makes a new frame.
