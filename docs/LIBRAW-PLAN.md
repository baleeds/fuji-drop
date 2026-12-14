# LibRaw decoding for X-Trans RAFs

Written Dec 14, 2026. The goal is to edit Fujifilm RAFs from LibRaw's X-Trans demosaic instead of Apple's
`CIRAWFilter`, to get Capture One's level of detail. Read `docs/NOISE-PLAN.md` (the noise
controls) and `docs/HDR-PLAN.md` (`XTransDecoder`, `DNGWriter`) first.

## Status: spike, on branch `claude/beautiful-pascal-2tgx6t`

The spike works on the Mac and the phone, behind a switch. It is not pushed. The owner's
verdict on DSCF2826 (Mac): "It looks as good" as Capture One. On the phone: "The results are
significantly better for my x-t1 files."

## Why

The owner uses Capture One over Lightroom for its X-Trans detail, and found Lightsmith's RAFs
smeary next to it (DSCF2826, dog fur, ISO 800).

Measured Dec 13 (renders adjusted to the same tone, high-pass RMS of brightness):
- Apple's demosaic paints fine fur even with all noise reduction and sharpening off. Its
  moiré reduction (default 0.7, which Lightsmith never set) and its colour noise reduction
  both smear brightness detail.
- LibRaw's Markesteijn decode kept 1.5–1.9× Apple's fine detail on DSCF2826's fur.
- 1-pass and 3-pass were within 2 % of each other. On the Mac, timed with `dcraw_emu` including
  the TIFF write, 1-pass took 5.3 s and 3-pass 10.8 s. **Chosen: 1-pass** (`user_qual = 2`).
- Nikon NEF (D5200, DSC_0424): LibRaw's extra high frequency is mostly noise (sky 1.75× against
  fur 1.4–1.6×). **Decided: X-Trans RAFs only; Bayer stays on Apple.**

## How the spike works

`LibRawBacking` (`Packages/LightsmithKit/Sources/LightsmithKit/Editor/LibRawBacking.swift`).

- **The backing.** Each RAF is converted once (`prepare`) into a linear DNG:
  - The decode is `XTransDecoder` (four parallel bands), followed by `ColorCleanup`.
  - It is written by `DNGWriter` with lossless JPEG compression: 46 MB against 98 MB
    uncompressed, with the same timing and an identical render.
  - It is cropped to Apple's own frame (`appleFrame`), so masks, crops and removals line up.
    The rule is to keep the maker's inset's right and bottom edges; the X-T1 frame is 18,16
    4896×3264. Measured to the pixel on landscape and portrait frames.
  - Its BaselineExposure is the RAF's own; the editor adds the DR stops itself.
- **Decoding.** `EditRenderer.rawFilter` decodes the backing in place of the RAF.
  - White balance is carried as a change from as-shot (mireds and tint units). The same light
    reads as different Kelvin and tint through the two colour paths: on an X-T4 frame,
    5051 K tint 2.3 against Apple's 5070 K tint 19.7, which turned 7335 green before the fix.
- **Colour matrices.** The backing carries a DCP's two colour and forward matrices
  (`DCPProfile`; `ProfileSource.dcpMatrices`), built into the code for the X-T1 and X-T4 from
  RawTherapee's profiles.
  - X-T1: within 3 % of Apple's colour at every white balance tried. LibRaw's single matrix was
    10 % redder 60 mired cooler.
  - X-T4: the profile overshoots, with R/G 0.83 at 60 mired cooler. **Open.**
  - Core Image appears to ignore a DCP's hue/saturation map.
- **Our detail step** (`detail`), on the sRGB-encoded picture, brightened first by the
  exposure still to come so strengths match the final photo:
  - **Noise Reduction:** a guided filter on brightness, 5×5, with ε = (0.02 × slider)².
  - **Color Noise:** a median plus a Gaussian of 6 × slider px, with brightness put back.
  - **RAW Sharpening:** an unsharp mask on brightness (amount 1.6 × slider), with Radius
    (default 0.8 px), Threshold (default 1 level, faded by smoothstep) and Halo Suppression
    (clamps to the 3×3 min/max). Stored in `EditSettings.Noise` (`radius`, `threshold`,
    `halo`, decoded if present).
  - The Noise Reduction and RAW Sharpening steps are skipped below half size, where the
    resampling removes them.
  - With the switch on but no backing yet, Apple's noise reduction, sharpening and moiré
    reduction are turned off and this step stands in (`LibRawBacking.ownsDetail`).
- **Sharpening map** (Mac): an eye beside RAW Sharpening shows mid grey plus 4 × what the
  sharpener adds. It still goes through the rest of the edit.
- **Cache.** Backings are stored in Caches/LibRawBacking, named by file name and size, so a
  RAF purged and downloaded again finds its backing.
  - Each backing's modification date is touched on use, at most hourly.
  - The cache is trimmed least-recently-used past 3 GB on the Mac and 1 GB on the phone.
  - Backings in an older format are deleted.
- **Export** (`LibraryExportRender.write` through `LibRawBacking.exporting`) uses the cached
  backing, or one made for the export in the temporary folder and deleted after.
- **Switches.**
  - Mac: Spike menu › Decode RAFs with LibRaw (⌃⌥L). The backing is made in the background,
    then the photo reopens on it. Radius, Threshold and Halo Suppression show for backed RAFs.
  - Phone: Settings › Spike › Decode RAFs with LibRaw. The backing is made on open, before
    the editor shows ("Decoding with LibRaw…"); its time and memory go to the log.

### Measured

| | Time | Memory |
|---|---|---|
| Mac, X-T1 backing | about 2–3 s | 685 MB peak while preparing, kept and reused by the process (not a leak) |
| Mac, X-T4 backing | 6.2 s | |
| Mac, editing a backed photo | | peak 435 MB, against 515 MB on Apple's decode |
| iPhone 16, X-T1 backing (DSCF3793) | 2.0 s | 391 → 945 MB (+554 MB); 2.4 GB left at the lowest |

Not yet measured: an X-T4 backing on the phone.

## Decided

- X-Trans RAFs only (above).
- Mac: compressed backings, capped, keyed by name and size.
- RAW Sharpening becomes the capture sharpener (Amount, Radius, Threshold, Halo Suppression).
  The Detail tool's Sharpening stays as the creative layer, with masks and Auto, unchanged.
- **The phone edits from the backing too (Dec 14).** It does not use LibRaw at export only. In
  the owner's words, the cost is worth it to see the photo in its real form before export: it
  "removes a whole class of 'why does this look different' bugs". Export still decodes with
  LibRaw: from the cached backing, or a temporary one.
- Order of the next steps (Dec 14): 1, then 2, then 3 below.

## Next

### 1. Our own colour matrices

- **Why:** the X-T1 matrices come from a profile copyrighted by its author, Maciej Dworak, with
  no licence on record, so they can't ship. The X-T4 profile (CC0) overshoots when cooled.
- **Approach:** fit each camera's two matrices (tungsten, daylight) to Apple's own colour.
  - Both decodes of the same RAF are at hand: LibRaw's camera RGB and Apple's output.
  - The fit makes the matrices ours, matches the colour edits were made in, and works for any
    X-Trans camera.
- **Measure it the way the X-T1 profile was checked:** R/G and B/G against Apple at as-shot and
  at ±60 mired, on the samples (DSCF2826, 7335 X-T4, others).
  - Then replace the built-in RawTherapee matrices and delete the file fallback
    (`profileDirectory`).

### 2. The decoder as a property of the photo

- The edit records the decoder it was made on, and export always uses it. Today export uses
  whatever the switch says.
- The switch and the Spike menu go away.
- **Proposed, not decided:**
  - New RAF edits start on LibRaw; existing edits stay on Apple until moved.
  - An edit-version bump for this.
- The per-ISO starting values (`NoiseTuning`) were tuned for Apple's noise reduction, so they
  need tuning again for ours.
  - On DSCF2826 the owner set the Detail tool's Sharpening from 17 to 0 and kept RAW
    Sharpening at 85.

### 3. Phone controls

Radius, Threshold, Halo Suppression and the sharpening map, as on the Mac.

### Later

- An XPC helper on the Mac for making backings, so a bad file can't take the app down.
- Measure an X-T4 backing on the phone.
- Optional: a blend spike, Apple's colour with LibRaw's detail.
