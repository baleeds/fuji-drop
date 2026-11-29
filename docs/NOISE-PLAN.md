# Noise reduction in the editor

Written Nov 29, 2026. Two tools under **Noise** in the editor: Apple's noise reduction tuned
per ISO for RAFs, and stacking a burst. Read `docs/HANDOFF.md` and `docs/HDR-PLAN.md` first.

## Status: built, CI-tested on synthetic data only

Nothing has been run on the phone or on real bursts yet. The ISO table is a first guess.

## 1. RAF noise reduction tuned per ISO

Apple's RAW engine uses the same settings for X-T1 RAFs at every ISO (spike check 5: luminance
NR 0, colour NR 0.5, sharpening 0.9), so luminance noise at ISO 3200 is left alone and then
sharpened.

- `NoiseTuning.start(iso:)` gives the starting values for each ISO. It uses Apple's values up to
  ISO 400, then more luminance and colour NR and less sharpening up to ISO 6400, interpolated
  in stops. **The rows are guesses.** Calibrate them with the rawprobe **Noise** step:
  `swift run -c release --package-path tools/rawprobe rawprobe <out> <RAF>...`. On the flattest
  mid-tone area and the busiest area, it compares Apple's default, the tuned values and a
  stronger setting at 100 %, and it prints a high-pass noise figure for each. Spike check 5
  in the Spike app runs it too. Change the rows in `NoiseTuning.rows` and bump
  `NoiseTuning.version`.
- In the editor: **Noise Reduction**, **Color Noise** and **Sharpening** sliders. A new edit
  starts from the tuned values, and double-tapping a slider's name resets it to the tuned
  value. Reset Sliders does the same.
- Stored as `EditSettings.noise`. `nil` means Apple's defaults, which covers version 1 edits.
- Noise only shows at 100 %. The 1500 px preview hardly changes, but the full-resolution
  render of the zoomed area does. The panel says to zoom in.
- DNG sources get no sliders: Core Image offers no NR for linear DNGs (`HDR-PLAN.md`).
- Not applied to the JPEG that `SaveQueue` saves for unedited RAFs. Do that once the table
  is calibrated, if wanted.

## 2. Burst stacking ("version 1")

**Stack Burst** in the Noise tab averages the frames shot with the edited photo. Where nothing
moved, noise falls by about √N: 5 frames is about ÷2.2, roughly one stop.

- **Finding the burst** (`BurstFinder`, `ImportModel.burst(around:)`): neighbours in the edited
  frame's moment, ≤ 3 s apart, the same scene (feature print), captured EV within 0.4 stop and
  the same exposure compensation. Brackets and merged frames are left out. It takes up to 5
  frames, nearest in time (`StackPipeline.maxFrames`, about 100 MB per decoded frame). The
  button only appears when the editor is opened from the moment viewer (camera session) on an
  X-Trans body.
- **Stacking** (`BurstStacker`, `StackPipeline`):
  - Shared with the HDR merge: the LibRaw decode, `HDRMerger.align` (Vision homography,
    bilinear warp while merging), `measuredGain`, the 8× block grid and `coverage`.
  - Differences from the merge:
    1. Equal weights wherever a frame agrees with the reference.
    2. Agreement is measured against each frame's own noise, not ½ stop: block differences
       divided by √level, with a robust spread (MAD). A block keeps full weight up to 3σ and
       none beyond 5σ, then the weights are grown by one block.
    3. A per-pixel check on 3×3 luminance averages, calibrated the same way. It catches small
       moving things and stops smearing where alignment is off by a pixel.
    4. A frame drops out wherever it disagrees with the reference about clipping.
    5. A frame measured more than ½ stop from the reference is left out entirely.
  - Then `ColorCleanup` and a 16-bit lossless-JPEG linear DNG through `LinearOutput`, the same
    as a single DNG save.
- **In the editor:**
  - The stack's DNG becomes the picture's source (`EditSettings.stack`).
  - Brightness is re-matched to the camera JPEG, and white balance carries over as an offset
    from each file's as-shot value.
  - The Photos original stays the RAF. The saved HEIC is the stacked render.
  - **Use Single Frame** switches back and restores the noise sliders. Before (press and hold)
    always shows the single RAF at Apple's defaults.
- **Cache:** `Caches/Stacks` (a `MergeCache`, 8 kept), keyed by the frames' keys plus the
  reference. A summary line ("5 frames, noise ÷ 2.2") is saved next to the DNG. If the cache
  is cleared, reopening the edit falls back to the single frame and says so; stack again from
  the viewer.

### Known limits of version 1

- **Alignment:** one global homography plus bilinear resampling. With handheld parallax or lens
  distortion, the per-pixel check rejects misaligned frames in detailed areas. Detail stays
  sharp, but those areas get less noise reduction. Version 2: per-tile sub-pixel refinement
  and a sharper resampler.
- **Memory:** every frame stays in memory, which is why there's a 5-frame cap. Version 2:
  add frames to a running sum one at a time.
- **Moving subjects** are taken from the reference alone, so they keep its noise.

## To check on the phone

1. Release build. Open an ISO 1600+ shot from a burst in the editor. Under Noise, zoom to 100 %
   and compare the tuned sliders with Before.
2. Stack Burst. Note the time; the log has a "Stack DSCF…:" line for each step. Check for
   ghosts on anything that moved, sharpness on static detail, and memory (no kill).
3. Save, then check Photos shows the stacked HEIC and that Revert brings back the RAF.
4. Reopen the edit: it should open stacked, from the cache.
5. Real-file test on the Mac:
   `FUJIDROP_TEST_BURST=<ref.RAF>,<raf>,… FUJIDROP_TEST_OUT=<dir> swift test -c release --filter StackPipelineTests`
