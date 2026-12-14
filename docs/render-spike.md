# Spike: a faster editor render, for the iPhone and a 4K desktop

Started Dec 3, 2026. Question: what does the editor's render cost, stage by stage, on the
iPhone and on a Mac at near-fullscreen 4K, and where should a shared, faster render pipeline
spend its effort?

Context: the editing engine (`EditSettings`, the film finish, the analysis, masks and stocks)
is shared by the iPhone app and the coming desktop app. The desktop shows the main image at
near-fullscreen 4K (about 3600 px on the long edge).

## How it's measured

`RenderProfile` (LightsmithKit/Editor): one RAF, `samples/DSCF2065.RAF` (X-T1, 4896×3264).

- The decode is made at each size and held in a GPU texture (RGBA half float), as a screen
  renderer would hold it. Its time includes the decode.
- Each case runs the finish (`EditRenderer.finish`, as the editor's preview does: no masks)
  from that held decode, into an 8-bit Display P3 Metal texture, waiting for the GPU. Contrast
  is nudged by 0.001 each pass, so each is a change, as a slider's would be. Fastest of three,
  after one warm-up.
- "Into memory": the same finish read back into an RGBA8 bitmap (today's editor reads its
  picture back into memory and shows it in an image view).
- Feature settings: Highlights −0.4 / Shadows +0.3, Dehaze 0.2, Texture / Clarity / Sharpening
  0.3, Halation 0.4, Grain 0.3, Vignette −0.2, Straighten 2°, Classic stock. "All" is every one
  together.
- Mac: `LIGHTSMITH_PROFILE=1 swift test --filter RenderProfileTests`. iPhone: the Spike app
  launched with `-renderProfile`, with a RAF copied into its Documents; it writes
  `render-profile.txt` there.

## Results: Mac (M2 Max, Dec 3)

Analysis (decode at 1500 px and measure): 1195 ms.

| Long edge | MP | Decode into texture | Standard only | All features | All, into memory |
|---|---|---|---|---|---|
| 1500 | 1.5 | 206 ms (first: includes warm-up) | 11 ms | 24 ms | 19 ms |
| 1800 | 2.2 | 113 ms | 5 ms | 28 ms | 23 ms |
| 3600 | 8.6 | 176 ms | 7 ms | 115 ms | 99 ms |
| 4896 | 16.0 | 208 ms | 7 ms | 245 ms | 192 ms |

Each feature alone, to a texture:

| Feature | 1500 px | 3600 px |
|---|---|---|
| Standard, nothing else | 11 ms | 7 ms |
| another stock (Classic) | 4 ms | 7 ms |
| Highlights/Shadows | 9 ms | 17 ms |
| Dehaze | 8 ms | 19 ms |
| Texture | 9 ms | 26 ms |
| Clarity | 9 ms | 29 ms |
| Sharpening | 7 ms | 16 ms |
| Halation | 8 ms | 14 ms |
| Grain | 8 ms | 17 ms |
| Vignette | 9 ms | 8 ms |
| Straighten | 5 ms | 7 ms |

Observations (Mac only so far):

- The stock itself is cheap at every size (7 ms at 16 MP). The features are the cost.
- At 3600 px, each feature's cost over Standard alone is between about 1 ms (Vignette) and
  22 ms (Clarity). They add up: all together is 115 ms, near the sum.
- Reading the picture back into memory was no slower than rendering into a texture (the Mac's
  memory is shared by CPU and GPU).
- A full-resolution decode is about 200 ms.

## Results: iPhone 16 (iOS 27.2.1, Dec 3)

Two runs. The table is the second; the first was within a few ms except Clarity at 1500 px
(13 ms) and "all" at 3600 px (389 ms to a texture, 529 ms into memory). The screen went dark
during both runs; whether that touched any timing isn't known.

Analysis (decode at 1500 px and measure): 279 ms (first run 305 ms; a third launch 172 ms).

| Long edge | MP | Decode into texture | Standard only | All features | All, into memory |
|---|---|---|---|---|---|
| 1500 | 1.5 | 92 ms | 4 ms | 54 ms | 34 ms |
| 1800 | 2.2 | 101 ms | 4 ms | 80 ms | 52 ms |
| 3600 | 8.6 | 120 ms | 7 ms | 367 ms | 369 ms |
| 4896 | 16.0 | 199 ms (a third launch: 165 ms) | 13 ms | didn't finish | didn't finish |

**Full resolution with every feature didn't finish** in three launches: each time the app
was still running (no crash or memory kill logged) but never got past that step.

Each feature alone, to a texture:

| Feature | 1500 px | 3600 px |
|---|---|---|
| Standard, nothing else | 4 ms | 7 ms |
| another stock (Classic) | 4 ms | 8 ms |
| Highlights/Shadows | 10 ms | 39 ms |
| Dehaze | 11 ms | 39 ms |
| Texture | 12 ms | 83 ms |
| Clarity | 20 ms | 81 ms |
| Sharpening | 13 ms | 32 ms |
| Halation | 12 ms | 22 ms |
| Grain | 9 ms | 28 ms |
| Vignette | 5 ms | 8 ms |
| Straighten | 5 ms | 8 ms |

Observations (iPhone):

- At the editor's 1500 px preview, a full edit's finish is 54 ms to a texture and 34 ms into
  memory; the stock alone is 4 ms.
- At 3600 px, Texture (83 ms) and Clarity (81 ms) are each over ten times the stock alone.
  All features together: 367 ms.
- Into memory was faster than into a texture at 1500 and 1800 px with all features
  (34 vs 54 ms, 52 vs 80 ms).
- A full-resolution decode is 165–199 ms, close to the Mac's.

## Texture and Clarity (Dec 3)

### Where the time goes

- `CI_PRINT_TREE=4` on a 3600 px render with Texture (Mac): the stock's programs (colour
  curves, 3D colour tables) are computed as several full-size intermediates and evaluated twice,
  once for the detail bands' blurs and once in the final pass. The render was split into two
  overlapping tiles (`intermediatesLimit=256MB`).
- Building the finish (`EditRenderer.finish`, CPU) is about 3 ms at 3600 px with or without
  detail (Mac).
- Measurement note: probes that allocated a fresh 34 MB bitmap inside the timed section read
  tens of ms high at 3600 px. The numbers below and in the tables above don't.

### Options measured

- **hold**: the picture the bands read is made once per render
  (`insertingIntermediate(cache: false)`), not cached across renders. (A code comment records
  that *caching* it across renders swapped the picture and its Sharpening blur.)
- **step4**: Texture's and Clarity's guided-filter coefficients worked out at a reduced size,
  so the window radius is at least 4 reduced pixels, then enlarged bilinearly (fast guided
  filter, He & Sun 2015); the detail itself still comes from the full-size picture.
  Reductions at 3600 px: Texture ×2, Clarity ×9. At 1500 px: Texture none, Clarity ×3.
- **memoryTarget**: the Core Image context's public `.memoryTarget` (256 MB, 512 MB, 1 GB).

Setup: `RenderProfile.sweepDetail` (Mac: a temporary test; iPhone: Spike app `-detailSweep`).
GPU render into a reused texture, middle of five, Contrast nudged each pass. Texture /
Clarity / Sharpening 0.6 alone; all three at 0.3.

Mac (M2 Max), 3600 px:

| Case | today | hold | 1 GB | 1 GB + hold | 1 GB + hold + step4 |
|---|---|---|---|---|---|
| Sharpening | 17.7 | 6.4 | 9.5 | 5.7 | 5.3 |
| Texture | 19.3 | 10.8 | 17.7 | 12.9 | 7.9 |
| Clarity | 18.8 | 16.1 | 18.7 | 14.0 | 8.5 |
| all three | 41.5 | 37.4 | 32.5 | 26.0 | 19.4 |

(A first run of the same sweep, with an undocumented memory option in place of `.memoryTarget`,
read today's Texture 25.0, Clarity 27.8, all three 43.5 ms: run-to-run spread is several ms.)

iPhone 16, 3600 px (ms):

| Case | today | hold | hold + step4 | 256 MB + hold + step4 | 512 MB + … | 1 GB + … |
|---|---|---|---|---|---|---|
| Standard | 7.3 | 8.5 | 10.9 | 18.9 | 18.2 | 11.3 |
| Sharpening | 38.3 | 17.0 | 17.9 | 21.9 | 32.8 | 26.1 |
| Texture | 89.2 | 99.4 | 24.2 | 24.2 | 25.5 | 25.8 |
| Clarity | 85.7 | 83.0 | 21.2 | 22.4 | 23.3 | 35.9 |
| all three | 172.7 | 155.6 | 62.2 | 63.6 | 69.5 | 67.6 |

iPhone 16, 1500 px (ms): every case 2–17 ms under every option, with no consistent order
(e.g. all three: today 10.7, hold 5.6, hold + step4 11.7).

### Difference from today's picture (step4, Mac, 8-bit Display P3 levels)

| Case | 1500 px: mean / 99.9 % / max | 3600 px: mean / 99.9 % / max |
|---|---|---|
| Texture +0.6 | 0 / 0 / 0 | 0.29 / 2 / 6 |
| Texture −0.6 | 0 / 0 / 1 | 0.18 / 1 / 5 |
| Clarity +0.6 | 0.16 / 1 / 3 | 0.25 / 2 / 5 |

hold alone: at most 1 level from today. 100% crops at 3600 px with Texture or Clarity +0.8
(today beside hold + step4) showed no difference visible to the eye in the spike author's
look; not yet judged by the owner.

Tests: with hold and step4 both on, the suite passed except one exact-equality check of a
no-op (`testMaskDetailAddsToTheWholeFrames`), which differed by 0.0004 (half-float
rounding of the held picture); it now compares within 0.001.

Adopted Dec 3, 2026 (owner's go-ahead): the picture held once per render and `step4`
(`DetailTuning.guidedStep = 4`) are how the detail bands always run now; the switches and
`sweepDetail` were removed (in git history at 930c7fb).

## Highlights/Shadows and Dehaze (Dec 3)

Both read a small map from the analysis (512 px: the base layer, the dark channel) enlarged to
the picture by `EditRenderer.upsample`, Core Image's `CIEdgePreserveUpsampleFilter` guided by
the full-size picture. The masks use the same `upsample`.

Option: **cap** (`EditRenderer.upsampleLongEdge`, a spike switch, off): the guided upsample runs
on the guide shrunk (Lanczos) to at most the cap on its long edge, then enlarges bilinearly. At
or below the cap (×1.05) nothing changes.

Setup: `RenderProfile.compareUpsample` (Mac: a temporary test; iPhone: Spike app
`-compareUpsample`). GPU render time into a reused texture, middle of five, Contrast nudged.
Highlights −0.4 / Shadows +0.3; Dehaze ±0.4; "both": those and Dehaze 0.3. Difference from
today in 8-bit Display P3 levels as mean / 99.9 % / max.

Mac (M2 Max), 3600 px:

| Case | today | cap 2000 | cap 1500 | cap 1000 |
|---|---|---|---|---|
| Highlights/Shadows | 10.9 | 7.3 (0.01/1/5) | 7.9 (0.01/1/4) | 5.8 (0.02/1/5) |
| Dehaze + | 16.1 | 10.5 (0.01/1/5) | 10.4 (0.01/1/6) | 9.5 (0.03/2/9) |
| Dehaze − | 15.7 | 10.2 (0.00/1/3) | 10.0 (0.00/1/2) | 9.0 (0.02/1/4) |
| both | 23.9 | 21.2 (0.02/1/6) | 18.1 (0.01/1/8) | 17.6 (0.04/2/10) |

iPhone 16, 3600 px:

| Case | today | cap 2000 | cap 1500 | cap 1000 |
|---|---|---|---|---|
| Highlights/Shadows | 37.5 | 21.0 (0.01/1/5) | 26.4 (0.01/1/5) | 15.5 (0.02/1/5) |
| Dehaze + | 46.0 | 31.2 (0.01/1/5) | 27.0 (0.01/1/6) | 35.4 (0.03/2/8) |
| Dehaze − | 41.8 | 30.8 (0.00/1/3) | 34.0 (0.00/1/3) | 35.9 (0.02/1/4) |
| both | 74.0 | 55.1 (0.02/1/7) | 45.4 (0.01/1/8) | 46.4 (0.04/2/10) |

At 1500 px every case was 3–22 ms on the iPhone and 3–7 ms on the Mac under every option, with
no consistent order (caps of 1500 and 2000 leave a 1500 px picture unchanged; differences there
were at most 1 level).

## Exact and interactive renders (Dec 3)

Full resolution (4896 px, Mac), Highlights −0.8 / Shadows +0.7 / Dehaze +0.6, upsample cap
1500 against none: mean 0.080 levels, 99 % ≤ 1, 99.9 % ≤ 3, max 22. The amplified difference
lies in thin outlines along high-contrast edges (e.g. white trim on dark fabric); flat areas
barely change.

Changed Dec 3 (owner's go-ahead): the shortcuts apply only to **interactive** renders
(`EditRenderer.Quality`, `EditRenderer.interactive { }`), which the editor builds while a slider
drags; its picture cache keys by quality, so release renders the exact picture. Exact renders
(the still picture, the zoomed view, saves, exports) don't use the reduced-size guided filter
or the capped upsample. The interactive upsample cap is 1000 px; `DetailTuning.guidedStep` is
4. Holding the picture once per render applies to both (at most 1 level, half-float rounding).
`RenderProfile.compareInteractive` (Spike app: `-compareInteractive`) times exact against
interactive.

iPhone 16, exact against interactive (`-compareInteractive`, Dec 3; ms, difference from exact
as mean / 99.9 % / max levels). "all": Texture, Clarity, Sharpening 0.3, Highlights −0.4 /
Shadows +0.3, Dehaze 0.3, Halation 0.4, Grain 0.3, Vignette −0.2.

| Case | 1500 px exact | 1500 px interactive | 3600 px exact | 3600 px interactive |
|---|---|---|---|---|
| Texture + Clarity + Sharpening | 23.2 | 12.8 (0.08/1/2) | 165.2 | 68.6 (0.21/1/5) |
| Highlights/Shadows | 8.8 | 7.2 (0.02/1/3) | 37.7 | 13.5 (0.02/1/5) |
| Dehaze | 14.4 | 11.1 (0.03/2/7) | 42.2 | 23.0 (0.03/2/8) |
| all | 40.5 | 32.7 (0.12/3/7) | 443.1 | 151.2 (0.24/3/8) |

### One-pass Dehaze (Dec 3)

After the haze map's upsample, Dehaze is one Metal kernel (`dhApply`) in place of five Core
Image filters. Checked pixel by pixel against the formula, it matches within 0.002 linear; the
filter chain was up to ~3 levels off where removing haze (its colour curve; mean 0.2 levels);
adding haze matches the chain within 0.07 levels.

Mac (M2 Max), Dehaze alone from a held decode: 3600 px exact 12.9 → 9.5 ms, interactive
5.3 → 5.8 ms; 1500 px exact 4.8 → 3.1 ms.

iPhone 16, `-compareInteractive` rerun with the kernel (ms):

| Case | 1500 px exact | 1500 px interactive | 3600 px exact | 3600 px interactive |
|---|---|---|---|---|
| Texture + Clarity + Sharpening | 32.1 | 13.8 (0.08/1/2) | 156.6 | 63.0 (0.21/1/5) |
| Highlights/Shadows | 12.7 | 11.7 (0.02/1/3) | 42.3 | 14.1 (0.02/1/5) |
| Dehaze | 8.2 | 10.1 (0.03/1/8) | 34.0 | 19.5 (0.03/1/7) |
| all | 33.0 | 32.0 (0.11/1/7) | 435.1 | 136.0 (0.23/2/8) |

## Metal display prototype (Dec 3)

`Apps/Spike/RenderPrototype.swift` (Spike app: "Metal render prototype", or launch with
`-renderPrototype`). One photo (`DSCF2065.RAF`), Texture/Sharpening/Clarity 0.3, Highlights −0.4 /
Shadows +0.3, Dehaze 0.3, Halation 0.4, Grain 0.3, Vignette −0.2; a Clarity slider; pinch, pan,
double-tap to fit.

- Decodes held as rgba16Float textures at full, ½, ¼, ⅛ (load 0.8–1.4 s on the iPhone 16).
- Each frame: the visible part only; the nearest held size above what the screen needs,
  resampled (Lanczos) to exactly that; half that while a slider or gesture moves, with the
  interactive shortcuts; exact when it stops. Built and submitted on its own queue, at most two
  frames in flight. Interacting is driven by `@GestureState` (a cancelled gesture never called
  `onEnded`, which had left it stuck at half resolution).
- Its Core Image context is created on the frames' command queue, working format RGBAh, no
  intermediate cache, `memoryTarget` 1 GB (last two runs).

### Timing (iPhone 16)

| Run | Moving frames | Settled frames |
|---|---|---|
| First (main-thread rendering, sizes overshooting) | GPU 7–18 ms by size, CPU often 30–140 ms | up to 252 ms GPU at 4.1 MP |
| Off the main thread, exact screen pixels | GPU median 18 ms, CPU 12 ms | GPU 72 ms |
| Present after each frame finished | CPU 11 ms + GPU 5 ms (p50 14 ms, p90 21 ms) | 74 ms |
| Apple's pattern (WWDC20 10008), 1 GB | CPU 13.9 ms + 4.3 ms submit→presented (665 frames) | CPU 47 ms + 25 ms |

### Black frames

The owner saw black and dimmed frames while moving, in every version. Measured:

- **Core Image's output itself is black** (each frame's written pixels read back: mean 0.000
  against ~0.32). A screen recording matches: stretches of fully black frames.
- One session: 71 of 87 interactive frames rendered from the full-size held decode were black;
  1 of 44 from ½; none from ¼ or ⅛. With `memoryTarget` 1 GB: 3 of 133 black (no moving frames
  from the full size that session).
- Not reproduced off screen in isolation on the iPhone: the zoomed frame 20–40 times per
  variant (interactive shortcuts each off, zoom fixed or changing every frame, Lanczos or
  bilinear): 0 black; the fitted view with each feature removed in turn: 0 black.
- Reproduced off screen after zoomed renders while presenting to the layer: 3–5 of 40 at the
  fitted view, whether Core Image rendered into the drawable or into a private texture
  (measured before any copy).
- Never on the Mac (M2 Max), same frame logic.
- No command-buffer errors in any frame; with the console attached (`OS_ACTIVITY_DT_MODE`), no
  Core Image warnings (no "ROI function did not allow tiling" or memory messages) in 716 frames.
- Tried, black remained: a Core Image context on the frames' own queue; presenting only after
  each frame's work completed; no intermediate cached across renders (`insertingIntermediate
  (cache: false)` everywhere; reverted); rendering into a private texture and copying it into the
  drawable (also flipped the picture: Core Image writes bottom row first; reverted);
  `memoryTarget` 1 GB; Apple's WWDC20 pattern.
- None of the engine's own kernels use the sampler-object form affected by the iOS 27 Core Image
  regression Apple confirmed (forum thread 838728: `src.sample(src.coord())` returning 0).

### Research (Dec 3)

MetalPetal (MIT, iOS/macOS, Swift Package): last release and commit Feb 21, 2023; draws on
demand into an `MTKView`, encodes and presents in one command buffer, heap texture pool, flushes
caches on memory warnings; can take a `CIImage`, rendered through its own Core Image context;
half-float textures not mentioned. darktable and vkdt: a whole-image preview pipe plus a
visible-region pipe at display scale, cut-down processing while interacting. Apple (WWDC26 305):
for interactive RAW editing, `memoryTarget` 512 MB–1 GB, consider caching intermediates, the
Extended Virtual Addressing entitlement.
