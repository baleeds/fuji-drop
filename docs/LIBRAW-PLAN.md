# LibRaw decoding for X-Trans RAFs

Written Dec 14, 2026. The goal is to edit Fujifilm RAFs from LibRaw's X-Trans demosaic instead of Apple's
`CIRAWFilter`, to get Capture One's level of detail. Read `docs/NOISE-PLAN.md` (the noise
controls) and `docs/HDR-PLAN.md` (`XTransDecoder`, `DNGWriter`) first.

## Status: spike, on branch `claude/beautiful-pascal-2tgx6t`

It works on the Mac and the phone: every X-Trans RAF decodes with LibRaw (step 2). It is not
pushed. The owner's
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
- **Colour matrices.** The backing carries our own colour and forward matrices
  (`DCPProfile.builtIn`), fitted to Core Image's colour (step 1, below), for the X-T1, X-E2, X-E1
  and X-T4. Other bodies get LibRaw's single (Adobe) matrix. Backings made with RawTherapee's
  matrices (format v3) are deleted.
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
  - On a RAF with no backing yet (or one LibRaw can't decode), Apple's noise reduction, sharpening and moiré
    reduction are turned off and this step stands in (`LibRawBacking.uses`).
- **Held light** (`EditRenderer.decodeLight` / `developed`): the engine and the zoomed render
  hold the file's decode before this step, so noise, sharpening and Exposure above the
  decoder's develop again in memory without reading the file. Measured on DSCF1737 at a 4000 px
  Mac preview: decode 130 ms, this step 52 ms; with the split, a sharpening drag 43 ms (exact,
  where a drag used to keep the old picture), Exposure 48 ms, white balance 164 ms (reads the
  file); developed and from-scratch pictures identical.
- **Sharpening map** (`SharpeningMap`, Mac and phone): one eye beside RAW Sharpening, Sharpening
  and a mask's Sharpening. Mid grey, lighter and darker by what all of it adds to the finished
  edit's brightness, boosted 10×. A render option (`RenderRequest.sharpeningMap`,
  `renderDetail`): nothing the engine holds is made from it. 133 ms at 4000 px on the Mac.
- **Cache.** Backings are stored in Caches/LibRawBacking, named by file name and size, so a
  RAF purged and downloaded again finds its backing.
  - Each backing's modification date is touched on use, at most hourly.
  - The cache is trimmed least-recently-used past 3 GB on the Mac and 1 GB on the phone.
  - Backings in an older format are deleted.
- **Export** (`LibraryExportRender.write` through `LibRawBacking.exporting`) uses the cached
  backing, or one made for the export in the temporary folder and deleted after.
- **Every X-Trans RAF decodes with LibRaw** (`LibRawBacking.uses`); other RAWs with Apple.
  Nothing is stored in the edit: every render (the editors, export, paste, Auto, previews) does
  the same.
  - Mac: the backing is made in the background on open; meanwhile Core Image's decode shows
    with our noise step, and the photo reopens on the backing when it's ready. Radius,
    Threshold and Halo Suppression show for RAFs.
  - Phone: the backing is made on open, before the editor shows ("Decoding with LibRaw…");
    time and memory go to the log.
  - Library previews of variants changed on another device don't make a backing: without a
    cached one they use Core Image's decode with our noise step.
  - Probes compare with Core Image's decode through `LibRawBacking.forcesApple` (tests only).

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
- **Every X-Trans RAF edit decodes with LibRaw, existing edits included (Dec 14).** The owner
  chose this over new edits only. Step 1's daylight-only matrices for the X-E1 and X-T4
  accepted "for now".
- **No way back to Apple (Dec 14).** A per-photo Decoder row (LibRaw | Apple) was built, then
  removed at the owner's question: with every edit on LibRaw, nothing needs Apple's decode. The
  edit stores no decoder. Dec 14's builds could save an edit on Apple as version 27; it opens
  as any other edit, the key ignored.

## Next

### 1. Our own colour matrices: done (Dec 14)

- **Why:** the X-T1 matrices came from a profile copyrighted by its author, Maciej Dworak, with no
  licence on record, so they couldn't ship. The X-T4 profile (CC0) overshot when cooled.
- **How** (`ColorMatrixFitProbeTests`, gated by `LIGHTSMITH_RAFS`): LibRaw's camera RGB (the
  backing's samples) and Core Image's linear decode of the same RAF, with its white balance set
  to each illuminant (Standard A, D65), averaged over 16 px blocks. A 3×3 fit of one to the
  other gives the illuminant's camera neutral, forward matrix and colour matrix. Blocks Core
  Image renders with a channel under 15 % of the brightest are left out (it clamps there).
- **Fits:**
  - X-T1: Standard A and D65, pooled over seven frames (daylight, shade, a night interior).
  - X-E2: the X-T1's matrices. Same sensor; its camera neutrals measured the same as the
    X-T1's at every temperature where they could be measured.
  - X-E1, X-T4: D65 only. Their Standard A fits failed: 15–25 % median error in the fit (against
    1.3 % and 2.9 % at D65), and the X-T4's camera neutral came out negative. A second matrix made from the D65 colour and a
    Standard A neutral extrapolated from grey blocks did no better than none. Only one X-T4
    RAF is on hand, a daylight portrait.
- **Measured** against Core Image through the editor's own path (the backing decoded with the
  edit's white balance carried as a change from as shot). Median per-block chroma error, %:

  | Frame | As shot | +60 mired | −60 mired | Tint +20 | 3000 K | 4500 K | 6500 K | 8000 K |
  |---|---|---|---|---|---|---|---|---|
  | X-T1 DSCF2826 | 0.5 | 0.6 | 0.7 | 0.6 | 1.8 | 0.7 | 0.6 | 0.6 |
  | X-T1 DSCF7134 | 0.4 | 0.3 | 1.1 | 0.5 | 3.9 | 0.8 | 0.4 | 0.3 |
  | X-T1 DSCF3734 | 3.8 | 3.2 | 4.8 | 3.7 | 7.2 | 4.2 | 3.3 | 3.2 |
  | X-T1 DSCF3828 (night) | 2.8 | 3.1 | 2.8 | 2.7 | 2.8 | 3.1 | 3.9 | 9.2 |
  | X-T1 DSCF1817 (not in the fit) | 2.0 | 1.6 | 2.1 | 2.0 | 1.7 | 2.0 | 1.7 | 1.6 |
  | X-E2 DSCF6313 (not in the fit) | 0.9 | 0.9 | 1.1 | 0.9 | 2.4 | 1.0 | 0.9 | 0.9 |
  | X-E2 DSCF6405 (not in the fit) | 0.2 | 0.3 | 0.6 | 0.2 | 3.3 | 0.8 | 0.2 | 0.2 |
  | X-E1 DSCF0003 | 1.0 | 3.0 | 4.9 | 2.4 | 24.0 | 3.7 | 1.8 | 2.6 |
  | X-E1 DSCF0575 | 2.7 | 3.4 | 4.8 | 3.7 | 6.8 | 2.8 | 3.6 | 5.6 |
  | X-T4 9228767335 | 4.3 | 6.5 | 6.2 | 4.3 | 14.4 | 5.0 | 6.6 | 7.1 |

  RawTherapee's matrices, for comparison: X-T1 DSCF2826 2.6 / 1.7 / 3.8 / 2.4 / 1.5 / 3.5 /
  2.8 / 1.7, DSCF7134 3.0 / 1.6 / 4.2 / 2.7 / 9.3 / 3.5 / 2.7 / 1.6, DSCF3734 7.5 / 9.3 /
  6.2 / 7.2 / 12.9 / 5.3 / 9.4 / 9.2; X-T4 5.4 / 7.2 / 23.8 / 6.8 / 73.0 / 10.6 / 6.6 / 8.0.
- Brightness (G) matches within 0.01 stops on the X-T1 and X-E2. The X-T4 is 0.15 stops darker
  and X-E1 DSCF0003 0.11 stops darker.
- **Merges and DNG saves carry the profile too (Dec 25).** `LinearOutput` had written LibRaw's
  single matrix, so their saturated reds rendered bluer and lighter than the RAF's. X-T1 burst
  (`samples/merge-reds-work`), mean sRGB of red pixels in the editor: RAF 102/23/13; merge
  107/25/28 before, 102/22/14 after. The merged data itself matched the reference frame. ΔE2000
  mean against the RAF: single-frame DNG save 2.3 → 0.9, merge 3.6 → 2.7.
- **Bodies (Dec 25):** the owner shoots only the X-T1, X-E2, X-E1 and X-T4; no fits for others.
- **Open:** the X-E1 and X-T4 at warm white balances (14–24 % at 3000 K). Warm-lit RAFs from
  those bodies would show whether a Standard A fit can work.

### 2. LibRaw for every RAF edit: built (Dec 14)

- Built as described under "Every X-Trans RAF decodes with LibRaw". The switches and the
  Spike menu are gone; the old phone switch's stored value is ignored.
- **Per-ISO starting values (`NoiseTuning.xT1`), picked by the owner on Dec 14** from the
  noise sheet (`NoiseSheetTests`, `build/noise-sheets/index.html`): one X-T1 frame per ISO at
  the owner's edit, 100 % patches (flat mid-tone, flat shadow, busiest), each control swept.
  Noise Reduction / Color Noise / RAW Sharpening:

  | ISO | 200 | 400 | 800 | 1600 | 3200 | 6400 |
  |---|---|---|---|---|---|---|
  | Picked | 15 / 50 / 50 | 15 / 50 / 50 | 30 / 50 / 50 | 45 / 75 / 50 | 60 / 75 / 50 | 75 / 85 / 50 (no sample: the trend carried on) |
  | Before (for Apple's) | 0 / 50 / 90 | 0 / 50 / 90 | 15 / 60 / 85 | 30 / 70 / 75 | 45 / 80 / 65 | 60 / 90 / 55 |

  - The sheet's first tile, Apple's decode at the old values, showed Apple's smearing at 2×:
    on DSCF2826 the muzzle's white fur is flat patches where LibRaw keeps strands and
    whiskers. The owner: "These crops show how severe the rendering was".
  - New edits start from these; saved edits keep their own values.
  - Earlier, on DSCF2826 the owner set the Detail tool's Sharpening from 17 to 0 and kept RAW
    Sharpening at 85.

### 3. Phone controls: built (Dec 14)

Radius, Threshold, Halo Suppression and the sharpening map, as on the Mac, for an edit on
LibRaw. The map is turned off when leaving Detail and Masks.

### Later

- An XPC helper on the Mac for making backings, so a bad file can't take the app down.
- Measure an X-T4 backing on the phone.
