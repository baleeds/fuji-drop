# Spike: a faster editor render, for the iPhone and a 4K desktop

Started Dec 3, 2026. Question: what does the editor's render cost, stage by stage, on the
iPhone and on a Mac at near-fullscreen 4K, and where should a shared, faster render pipeline
spend its effort?

Context: the editing engine (`EditSettings`, the film finish, the analysis, masks and stocks)
is shared by the iPhone app and the coming desktop app. The desktop shows the main image at
near-fullscreen 4K (about 3600 px on the long edge).

## How it's measured

`RenderProfile` (FujiDropKit/Editor): one RAF, `samples/DSCF2065.RAF` (X-T1, 4896×3264).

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
- Mac: `FUJIDROP_PROFILE=1 swift test --filter RenderProfileTests`. iPhone: the Spike app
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
