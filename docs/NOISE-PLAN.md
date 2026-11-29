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

## 2. Burst stacking: replaced by Merge

Editor burst stacking (Stack Burst in the Noise tab, version 1) was removed on Nov 29, 2026.
Merge now averages bursts and brackets alike, before saving, into a merged DNG that saves to
Photos like any frame. See [STACK-PLAN.md](STACK-PLAN.md). Its parts live on in `FrameMerger`
(noise-calibrated block and per-pixel agreement tests, robust spread).

## To check on the phone

1. Release build. Open an ISO 1600+ RAF in the editor. Under Noise, zoom to 100 % and compare
   the tuned sliders with Before.
