# Auto

Written Dec 1, 2026. An **Auto** that sets the editor's own sliders for a photo (Exposure,
Highlights, Shadows, white balance, Vibrance) so it opens looking finished, with every value
still visible and adjustable.

**The goal** is auto adjustment as good as the iPhone camera's: aware of what's in the frame,
with the masked regions (people, sky, greenery, …) each enhanced on their own. Read
`docs/FILM-PLAN.md` first: Auto works on top of the film engine.

## Status (Dec 1, end of day)

Done and on the phone: A0 (harness), A1/A1b/A1c (Exposure from the subject meter with the skin
cap; Highlights and Shadows from the subject's dark end), A2 (the Auto button), A3 (Local follows
strength, edit version 12), A4 first pass (white balance), A5 first pass (the region recipe on the masks found). **In progress: A8, scene rules** ("Scene rules", below): steps 2
to 4 done (the rules in code, tested against the owner's labelled edits with `SceneRuleTests`,
most came out zero; the classifier in the app: ViT-B-32-256 DataComp, MIT, not MobileCLIP2,
whose weights are research-only; sun and beach raise the skin cap to 90). Next: the owner
tries it on the phone; their bad-light batch to test night and the content rules.
Ground truth: 23 of the owner's Neutral edits (`samples/edits/`, plus DSCF3478 in `samples/`).

Plan revised Dec 1 after the owner's first 17 edits on Neutral and their notes on them
("What the owner's edits say", below): Auto now covers the masks, faces and straightening
too, from a recipe the edits show is consistent, and solves on Neutral only.

**How to pick this up**: the Mac tools are `AutoSheetTests` (contact sheets and error vs the
owner, `build/auto-sheets/index.html`), `MeterDataTests` and `AutoFitDataTests` (per-photo data
into `build/auto-data/` for fitting offline in Python), `AppleAutoTests`, and the probes
(`SkinLumaProbeTests`, `FaceLightProbeTests`, `EyeWhiteProbeTests`); all need
`LIGHTSMITH_SAMPLES=1`. Run them with `tools/auto-tests.sh <filter>`: an optimised build (debug
is ~6× slower: 157 s → 24 s for 23 scenes) and, in `AutoSheetTests` and `SceneRuleTests`,
photos side by side (`AutoReference.eachPhoto`). On 31 samples: sheets 82 s → 35 s, scene rules
~9 s. The face and subject models then queue for the Neural Engine and GPU, so more
parallelism doesn't help; a cache of each photo's measurements would be the next step. New edits come from the app: Settings › Developer › Export edits for
Auto, then `xcrun devicectl device copy from … --source Documents/AutoExport` into
`samples/edits/`. Light labels: `tools/scene-light/labels.txt` (per photo) and `faces.txt`
(per face); MobileCLIP spike: `tools/scene-light/probe.py` (venv in that folder,
`requirements.txt`). Build for the phone into `build/release` and check the bundle has `Stocks`
before installing.

## Decisions

| Topic | Decision |
| --- | --- |
| What Auto is | A **solver that writes slider values**, not a render step. The sliders show what Auto chose; touching one just changes that value. Nothing new to save: an Auto edit is an ordinary edit, so no `EditSettings` version bump and nothing changes for an app that opens it. |
| Where | **One Auto button** for the whole photo (owner), which sets the groups together because they interact (white balance moves luminance; exposure moves what Highlights has to recover). No per-group Auto. |
| Undo | Auto is one undoable step; tapping it again re-solves from the current stock (useful after changing stock). Reset still clears to the unedited start. |
| New edits | **A tap for now** (owner). New edits open as now (stock constant + DR stops). Auto on open and for unedited saves (`SaveQueue`) is decided later, on how good it gets. |
| Mood | **Keep it** (owner): candlelight, firelight, sunset and blue hour keep their colour of light (golden and dusk even a little warmer, as the owner's edits are); Auto removes casts that are mistakes, not ones that are the scene. **Indoor lamps are corrected 70 % of the way** (owner, Dec 1): some tungsten tonality stays. |
| Portraits | White balance by **the owner's method**: set by eye, then put skin on the vectorscope's skin-tone line (below). |
| Stocks | Auto **solves on Neutral** and the same values go on any stock. The goal (owner): a neutral edit on Neutral, then a stylised stock, should need no more slider changes; the stock just does its job. Where a stock makes you want to correct it, the stock is retuned, not Auto (A7). The owner counters a stock's contrast rather than going with it. |
| Scope | Beyond the global sliders: **masks, faces and straightening** (owner's notes), each from the recipe the owner's edits show (A4, A5). |
| Conservative | Every correction has a **dead band** (leave alone what's already in range) and a **cap**. Auto should rarely make a good photo worse; under-correcting is the safe failure. |
| Intent | Low-key and high-key scenes (stage, night, snow, backlit silhouettes) are kept as they are, not pulled to mid-grey. |
| Locality | Pushing Highlights or Shadows further should **raise its local share** with it (owner). Becomes core slider behaviour, not just Auto's: the Local sliders get hidden and the share follows the slider (A3). |

## What the owner's edits say

17 Neutral edits made on the film engine (Dec 1, `samples/edits/`, exported with Developer ›
Export edits for Auto), and the owner's notes on making them.

| Control | The owner's edits | Note |
| --- | --- | --- |
| Exposure | Median **+0.49 EV** over the start; −0.63 to **+1.80**; 14 of 17 brighter | "Sometimes more than 1.25 stops." The start runs about half a stop dark for the owner's taste. |
| Exposure on people | DSCF4489 (girl by the fire): **−0.63** | "Keep her skin at or below 80 luma rather than expose the fire correctly." Skin is a ceiling on exposure. |
| Highlights | Median **−0.19**, all 17 lowered; up to −0.56 | "Bright sunny days need stronger highlight and shadow adjustments." |
| Shadows | Median **+0.20**; up to +0.57 | Same. Even on Neutral the owner softens both ends a little. |
| Local share | Default on most; raised with the strongest pushes (Shadows 0.43 → local 0.44; Highlights −0.47 → 0.55) | "When pushing further, it helps to also increase the locality." |
| Vibrance | +0.04 to +0.08 | "Neutral lacks colour. I settled on 6 vibrance." |
| White balance | Left as shot on 8; on the rest **warmer**, by 100–750 K; tint rarely moved | "A lot of the white balance was good." |
| Faces (8 portraits) | Skin smoothing **0.20**, Eyes **0.29**, Teeth **0.36**, Lips **0.05**, Skin Warmth **+0.07** (medians; tight spread) | "People should get a standard set." |
| Subject (10) | Exposure **+0.09**, Clarity **+0.04**, Contrast +0.03 | "Brighten and clarify the subject." |
| Sky (6) | Contrast **+0.16**, Saturation **+0.11**, Dehaze **+0.05**; once Exposure −0.52 | "Sky needs contrast, dehaze, saturation." |
| Mountains (4) | Dehaze **+0.08** | "Mountains need dehaze." |
| Straighten | 4 of 17 (−3.3° to +4.3°); 5 cropped | "Straightening is useful." |

## Inputs it already has

- **Linear decode** (`EditRenderer.decodeLinear`) and `EditAnalysis` (1500 px decode, 512 px base
  layer, `blackStops`), measured with the edit's white balance and exposure.
- **The stock's CPU model**: `FilmStock.render(linear:exposure:contrast:)`, the reference for the
  GPU path. Lets Auto predict the output for candidate settings without rendering images.
- **Metadata**: DR mode (0 / 1 / 2 stops), ISO, as-shot temperature and tint (`Source`), the
  camera's WhiteBalance mode (`FujiMakerNote` 0x1002: auto, daylight, shade, incandescent…).
- **Faces** (`Faces`, Vision) cheaply; people and scene masks (`EditMasks`) are slower, found only
  in the Masks tool today.
- **White-balance solver**: `EditRenderer.neutralWhiteBalance` turns "make this colour neutral"
  into temperature and tint (Broyden on the decode). Auto WB only has to find the colour.

## How each part works

All measured on a small linear decode (~256 px long edge, same white balance and exposure as the
edit), predicted through the stock per pixel on the CPU. A few hundred thousand stock lookups per
solve: well under a second. Order: white balance → exposure → highlights/shadows → vibrance, then
one more exposure/highlights/shadows pass because they interact.

### White balance

#### Revised Dec 1 from the owner's 33 edits (supersedes the steps below where they differ)

What the owner did, by the light they labelled (mireds: + is warmer):

| Light | Edits | What the owner did |
| --- | --- | --- |
| Sun | 11 | As shot (7) or a nudge warmer, +2 to +8. The camera's Auto WB is right in sun. |
| Shade | 3 | **+19 to +21 every time**: the camera leaves open shade blue. |
| Overcast | 6 | Landscapes as shot (4); the two graduate portraits +26 and +44 (skin). |
| Golden, dusk | 5 | As shot or **warmer still**, +9 to +18: the mood is enhanced, not just kept. |
| Indoor | 8 | **Toward neutral, past the camera**: stage −70 and −29, tungsten −6 to −21. |
| Tint | | Mostly 0; +2 to +5 (magenta) indoors; two larger (+12, +15). |

The skin-tone line holds (`SkinHueProbeTests`, 18 portraits): as shot, the skin's yellow edge
sits at 124° ± 7.8°; in the owner's edits at **127° ± 4.4°**, bulk (median) at **117°**. Shade
portraits move toward yellow, indoor and stage ones back from it: both converge. Exceptions
are mood: the sunset portrait (DSCF2828, 116°) and the firelight (DSCF4489, 111°).

What changes in the plan:
1. **The camera's Auto WB is the estimate**, not grey-edge and bright neutrals: on these
   edits it was right wherever the owner left it, and every correction follows the light
   (shade, golden, indoor) or the skin. The classical estimators become a **safety net** for
   presets the camera got wrong (WB mode from the maker note not Auto: Daylight under lamps),
   which general users will hit and the owner's set doesn't have; test them on frames shot
   that way.
2. **Portraits: solve for the skin's edge at ~127°** (the owner's median, a few degrees over
   the 123° line), bulk near 117°, the smallest temperature/tint move that gets there. Faces
   weighted as the skin cap is; mixed complexions share one line.
3. **Per-light lean** on top, from the classifier (Vision-checked): golden and dusk +10, sun +4,
   overcast 0 (landscapes), shade none since Dec 6 (was +20; see below) — each tested against the
   owner's edits like A8's rules.
   Skin rules revised Dec 6 (`whiteBalance`): edge red of the band → toward the line by at most
   16°, chroma held (floor 8), temperature and tint solved together; edge yellow of the band →
   temperature alone (cooler only); chroma outside 8–18 → temperature alone, then tint holds the
   edge in the band. Shade's +20 lean removed (owner, Dec 6: the skin makes the difference).
   On the 33 edits (`WhiteBalanceTests`): temperature error 6.4 mireds, tint 2.21 (as shot 9.3 /
   2.36; with shade's +20 kept, 5.8 / 2.01; a temperature-only skin solve with a fixed 0.46
   tint-per-mired ratio, tried first, 6.9 / 2.29 with shade at +10). Without the lean DSCF4840
   reaches the line mostly by tint: +4 mireds, tint −18 (owner +21, −8). The 16° cap changes nothing on the 33; on DSCF3757 (owner 5600 K, Tint
   slider −6) Auto gives 5841 K / −7 with it, 5921 K / −18 without. Tried and dropped: frame
   estimates (bright neutrals 18.0 mireds / 7.13 tint, grey-edge 39.3 / 25.2, against as shot
   10.7 / 2.36); holding chroma whenever the edge moves (tint 3.53).
   Dec 10, blind pairs (`WhiteBalancePairsTests`, `build/wb-results/`; pick the one you'd keep,
   sides shuffled, repeats swapped): against the camera, the owner chose the same way on 12 of
   13 repeats at 15 mireds / 6 tint, 1 of 6 at 8 mireds; Auto preferred to the camera 12 to 5 on
   the samples and 10 to 4 on 21 photos Auto wasn't fitted on. Against Auto (68 photos), Auto ±15
   mireds kept 22 of 30, repeats 3 of 10 the same, right side chosen 54 of 81. The skin rules'
   tint halved against full: 6 to 8, 1 "looks the same", both repeats flipped; halved against
   the camera 13 to 2. Owner, Dec 10: the skin rules' tint toward green is 80 % of what they
   solve for, at most 12 (`AutoTuning.skinGreenShare`, `skinGreenCap`); the chroma rule left
   as it is. On the 33 edits: tint error 2.20 → 2.01, temperature 6.5 mireds unchanged, skin
   edge 2.1° → 2.2° (DSCF4840: tint −18 → −12, owner −8).
   Dec 20, the skin split (a prototype, removed): the global white balance followed the light
   only, and pale skin's warmth, or a cast the frame's neutral pixels disputed, went on Skin's
   Temperature and Tint. Blind pairs (`WhiteBalancePairsTests`): Auto as it was beat it 12 to 4
   (3 of 4 repeats the same); the owner's own white balance beat it (Auto, on most of those
   photos) 18 to 6, 6 "looks the same", every repeat with a choice the same. Where Auto beat the
   owner: DSCF6313 (+44), 6405, 4489, 4431, 1945, 3646. The session is now `owner`, the owner's
   white balance against Auto's.
   Dec 20, skin yellow of the band: temperature and tint together, by the least visible move
   that puts the edge on the line (15 mireds weighing as 6 tint, the pairs' threshold), cooler
   and more magenta only, magenta at most 12 (`AutoTuning.skinMagentaCap`), where it was
   temperature alone. On the 33 edits: temperature error 6.6 → 5.6 mireds (with skin 8.3 →
   6.7, indoor 9.5 → 5.2), tint 1.96 → 1.60, skin edge 2.1° → 2.2°. DSCF3339 had no move
   (owner tint +12): now −6 mireds, +12. Tried first: holding the skin's chroma as the red side
   does (tint up to +29, DSCF0831 and 3657 warmed); without the magenta cap (DSCF3339 −32, +29).
4. **Keep the mood for natural low light and fire**: golden, dusk and fire skip or soften the
   skin solve. **Indoor goes 70 % of the way** (owner, Dec 1: "I might have overdone it a bit;
   tone back my correction by 30 % so we keep some of that tungsten tonality"): Auto makes 70 %
   of the move the skin solve asks for (in mireds and tint, from as shot), and the indoor
   target for testing is 70 % of the owner's own correction, not all of it.

#### Built (Dec 1, first pass; `WhiteBalanceTests`)

Auto now decodes as shot and sets temperature (tint stays as shot):
1. **The light's lean** (scene rules' `warmth`, mireds, blended by the classifier): sun +3, shade
   +20, golden +9, dusk +5; overcast and indoor 0.
2. **Skin only for gross casts**: where the skin's edge is more than **6°** off 127°, secant steps
   from there put it on 127°, scaled by the light (indoor 70 %, golden 50 %, dusk and fire 0).
   A full skin solve (dead band 2°) did worse than the camera (9.3 → 10.8 mireds; portraits
   13.9 → 16.4): the owner moves tint with temperature on portraits (the graduates +15 and +6
   magenta), so with temperature alone their own edges scatter 109–141°; the line's ±4.4° is
   worth ±15 mireds, more than the camera's error. Near the line the lean does better.
   (A bracketing solve over ±150 mireds failed first: far from as shot skin leaves the
   red–yellow band and the hue stops being monotonic; the secant stays local.)

Result on the owner's 33 (indoor against 70 % of their correction): temperature error **9.3 →
7.5 mireds** (as shot → Auto); portraits 13.9 → 10.0; skin edge within 2.8° of the owner's. By
light: shade 15.7 → 10.0, golden 9.0 → 5.2, indoor 13.4 → 9.7, overcast 13.2 → 11.5; sun 2.1 →
3.3 (the classifier's misreads). Exposure unchanged (0.29 EV) on the as-shot decode. After the
Dec 2 review fixes (a trial step that doesn't bring the skin nearer its edge is no longer kept;
dusk and fire get no tint hold): 7.7 mireds, portraits 10.2, skin edge within 2.2°.
**Tint** (owner, Dec 1: "I add tint to offset the warmth when I'm trying to add some life to
the skin tone and keep it on the tone line"): when the light's lean warms, the edge may move to
the line but not past it; tint takes back the rest (`holdSkinWithTint`). Rarely needed so far (two
photos, +1): Auto's leans are small. The missing piece is the **life** itself: the owner warms
pale, low-chroma skin a lot (graduates, overcast, skin chroma 6–8: +44 and +26 mireds, with +6
and +15 magenta to hold the line), while Auto, from the light alone, gives them ~+9. Skin chroma
(`SkinHueProbeTests`) partly converges in the owner's edits (rich indoor skin brought down,
24.8 → 17.9; pale outdoor skin up, 6.0 → 10.4). Dec 6: that rule is in (the skin rules under
"Per-light lean" above: chroma below 8 warmed by temperature, tint holding the edge in its
band). Next: the preset safety net; owner review on the phone.

#### The original plan (Dec 1, before the edits)

The camera's as-shot white balance is the starting point; Auto moves it only when it's confident
the camera got it wrong. The owner kept as-shot on about half their edits and otherwise warmed
it (100–750 K, never cooler): Auto's scene estimate leans the same way.

1. **Estimate the light's colour** in linear camera RGB with two classical estimators, each
   ignoring clipped pixels (any channel over 95 % of white) and near-black ones:
   - **Grey-edge** (1st order, p = 6): mean gradient colour. Robust on textured scenes.
   - **Bright neutrals**: the brightest few percent of low-chroma pixels.
   Where they agree, use the mean; where they don't, confidence drops.
2. **Exclude what isn't neutral** when it's known: faces (skin pulls grey-world warm), and later
   sky and greenery from the scene masks if they've been found.
3. **Constrain to the daylight/tungsten locus**: project the estimate onto the Planckian locus
   (tint near 0); large off-locus tints (fluorescent green, LED magenta) are allowed only with
   high confidence.
4. **Keep the mood** (decided): move from as-shot toward the estimate by a share that depends
   on colour temperature: full correction near daylight, keep about a third of a warm cast
   below ~3500 K (tungsten interiors and candlelight look wrong fully neutral), keep sunset and
   blue hour (warm sky + low light) mostly as shot. The shares are starting points for the
   owner's review on the new frame set. A dead band of ~150 K / 5 tint: inside it, keep
   as-shot.
5. Camera WB mode a hint: if the photographer set a preset (not Auto), trust it more (wider dead
   band).

#### Portraits: the skin-tone line

How the owner does it by hand: white balance by eye first (steps 1–5 are that), then on the
vectorscope (`Scopes`: Rec.709 CbCr of the displayed picture, skin-tone line at 123° from +Cb)
put the people's skin on the line: **the edge of the skin pixels on the yellow side (the left
of the line as the scope is drawn) on or just over the line, the bulk just to the red side (the
right).** Auto does the same, measured where the owner looks: on the output through the stock,
so the stock's own lean is included.

1. **Which pixels are skin**: the face models' skin (`FaceParts`, cheeks and forehead), widened
   to heads and necks as `EditMasks` does, not the hue-based skin mask used without faces:
   that one picks pixels *because* they're near the line, which would make the measurement
   circular. Only faces big enough to measure (as for closed eyes, ~75 px); excluding
   highlights (L* > 90), deep shadow, and the eyes, brows and lips.
2. **Measure hue angles** of those pixels in CbCr, weighted by chroma (near-neutral pixels have
   a meaningless angle). Take the edge as a high percentile toward yellow (~95th) and the bulk
   as the median.
3. **Target**: edge at 123° to ~126° (on or just over), median a few degrees to the red side.
   The exact offsets come from the owner's portraits (their edits put numbers on "just").
4. **Solve** temperature and tint: hue on the skin is one constraint, so take the smallest move
   from the scene estimate (steps 1–5) that meets it, in mireds and tint. Temperature mostly
   moves skin along yellow–blue, tint along magenta–green; both rotate its hue.
5. **Several people**: the largest faces dominate; if their hues disagree by a lot (different
   light on each), weight to the main subject and move less. Skin of every complexion sits
   near the same line (that's why it works), so it isn't adjusted per person.
6. **Keep the mood still applies**: under tungsten or at sunset, skin isn't forced onto the
   line; the correction toward it is shared as in step 4.
7. **Interaction with masks**: Skin Warmth / Hue in the Masks tool stay for the owner; Auto
   moves the global white balance only (per-region skin is A6).

Gate: on the owner's portraits, Auto's skin edge and median within a few degrees of the
owner's, and temperature/tint closer to the owner's than the scene estimate alone.

**Later, if the classical estimators aren't good enough**: a small learned illuminant estimator
(FFCC-style, trained on public datasets such as NUS/Cube+ and the owner's own corrected
photos). Not first: it needs X-T1 sensor calibration and a training set.

### Exposure

The unedited start (stock constant + DR stops) already matches the camera JPEG's brightness to
±0.15 EV on most frames, so Auto Exposure is a **correction**, not a meter.

- **What to meter**: a weighted mean of output L* (through the stock): faces count most (as
  the camera does in face detection), then a centre-weighted, saliency-weighted mean of the
  rest. Large clipped areas and the sky (when known) count less.
- **Target**: L* ~50 for the metered area, with a **dead band** of about ±0.3 EV. Tuned on the
  owner's edits, which run about half a stop brighter than the start.
- **Skin ceiling** (owner): the bright end of the face skin (95th percentile of the face
  models' skin, widened to heads and necks; Rec.709 luma of the output, 0–100 as the waveform
  shows it) is held under a ceiling that depends on the light. When that conflicts with the
  rest of the frame (a fire, a window behind), the skin wins: DSCF4489 is the test.

  | Light | Ceiling (light skin) | From |
  | --- | --- | --- |
  | Bright, contrasty sun | **none**: a blown skin highlight is fine without HDR | owner; DSCF0765 (beach) faces reach 93–99 |
  | Golden hour | 80 | owner; DSCF2828 at 82 |
  | Shade | 80 or a touch lower | owner; DSCF4489 (fire) 81, DSCF4840 80–81 |
  | Indoor | 70–80 (a band: a floor too) | owner; not yet measured (DSCF4431's main face isn't found) |

  In sun the ceiling is lifted, not turned into a target: the owner still left DSCF4887 (pool)
  and DSCF0659's lighter-skinned child at 80–81. Measured by `SkinLumaProbeTests` (writes
  `build/auto-data/skin-luma.json`): wherever the light isn't harsh sun, the owner's p95
  lands at **75–82** on light skin, remarkably consistent.

  **The light** is classified from what's cheap: scene brightness from EXIF (EV100 =
  log2(N²/t) − log2(ISO/100), less the DR stops the camera held back), the scene's range in
  stops, and the as-shot colour temperature (golden hour reads warm). EV alone overlaps: the
  sunny beach (DSCF0765) works out at EV 10.4 and open shade (DSCF4840) at 11.0, so the range is
  what separates them.

  **Complexion**: 80 is for light skin. Darker skin sits lower and shouldn't be pushed up to it
  (the mixed-race child: about 70 by the owner's eye, 54 measured in DSCF0659's sun and shade).
  Auto applies the ceiling to the **lightest face** in the frame and never raises exposure to
  bring a face up to it; per-person adjustment of each face is the per-person mask's job later.
  Faces the models miss (DSCF0934, the kid climbing, face turned away) set no ceiling.
- **Keep intent**: classify the frame as low-key, normal or high-key from its histogram shape
  (how much of the frame is near black or near white, and how much of the mid-tones is
  empty). Low-key and high-key frames get a shifted target and a smaller cap.
- **Cap**: ±2.5 EV from the start (±1 for low/high-key): the owner went to +1.80.
- **Measured on the lens-corrected decode** (Dec 21, `EditSettings.measuring`): Auto, the
  masks and the analysis decode with the lens's vignetting corrected when Lensfun has a profile
  (Detail › Lens, at its default), `ReferenceDecode.version` 2, `MeasurementKey` 5. Auto sheet
  (`AutoSheetTests`), 65 samples, uncorrected → corrected: Auto exposure lower on almost all,
  median −0.06, mean −0.09, most −0.42 (DSCF8243), −0.37 (DSCF1660), −0.28 (DSCF4489). On the
  33 edits: exposure error 0.30 → 0.34; owner minus Auto mean +0.12 → +0.21, median +0.04 →
  +0.22; error with the mean bias taken out 0.30 → 0.31; Auto more than 0.15 darker than the
  owner on 13 → 17. Temperature 7.01 → 6.63 mireds, tint 1.60 → 1.58, highlights 10.35 →
  10.22, shadows 9.43 → 9.39. The owner's edits were made on uncorrected renders (Vignetting
  didn't exist), so their Exposure includes some lift for dark corners.
- **The iPhone's brightness as the reference** (Dec 21, owner's pick). `AppleLookProbeTests`
  (Auto's variants in `IPhoneBrightness`), medians of output luma p50 / face p95, iPhone 46
  photos against Auto on 65 samples (different scenes): all 49.0 / 68.8 against Auto 46.7 /
  72.9; shade 45.8 / 72.8 against 39.5 / 72.9; sun 57.2 / 61.5 against 54.3 / 71.8; indoor
  46.8 / 65.4 against 49.0 / 72.8. Exposure offsets by light (sun +0.20, shade +0.40, indoor
  −0.15, in `sceneRules`) took all to 49.8, sun 56.2, indoor 47.5, shade 39.4: 12 of Auto's 16
  shade photos are portraits held by the skin cap (faces 72–75), and the iPhone's shade
  portraits keep faces there too (72.8) with the frame 10 luma brighter (47.2 against 36.8).
  Shade Shadows +0.20: 40.4; skin cap 80: 41.4 (faces 77.3). Shadows' local part reads a base
  layer smoothed over 2 % of the long edge, knee 2 stops under mid-grey: it can't lift an area
  whole. The background pull (`AutoBackground`) is off for now (owner, Dec 21).
- **The iPhone's tone on the still life** (`IPhoneGainMapProbeTests`, `tools/gain-map.py`; the
  iPhone's picture registered onto the X-T1's linear light, strong edges left out). One global
  curve explains 82 % of the iPhone's output (sd 2.54 stops; left sd 1.08), Auto's 100 % (left
  0.04: its Shadows +0.24 and Highlights −0.28 did almost nothing local here). What's left of
  the iPhone's, by scale: 48 % under 0.5 % of the long edge (registration, sharpening), 33 %
  0.5–5 %, 5 % over 5 % (sd 0.13 stops at 5–10 %, 0.09 at 10–20 %); smoothed at 5 %, p5 −0.61,
  p95 +0.12 stops. Whole objects move: the dark monitor lifted, the dark bookcase and the low
  left wall darker. Its curve against Auto's (each at its own exposure, stops from mid-grey):
  scene −3 → −3.4 / −2.6, −1 → −0.45 / −0.10, 0 → +0.68 / +0.94, +1 → +1.94 / +1.71: steeper
  through the mid-tones, whites higher, deep shadows held up (−4.7 at most, Auto −6.2). An
  evenly lit room: it doesn't test shade portraits.
  As a bilateral grid (`tools/gain-grid.py`: a gain per tile × bin of scene brightness,
  trilinear, held smooth; scored on held-out 48 px blocks; pixels off their neighbourhood by
  0.4 stops or the curve by 2 left out, the screens and parallax: 1 % had been past ±4 stops,
  the wall's own spread 0.03). Left after the curve: sd 0.42 stops, 0.30 at object scale (1 %).
  Object scale explained, plain smooth map (1 bin) against 4 bins: 4 tiles 22 → 58 %, 8 tiles
  35 → 66 %, 16 tiles 57 → 76 %, 32 tiles 75 → 82 % (best; 8 and 16 bins no better). The gain's
  slope with scene brightness p5 −0.38, p50 +0.02, p95 +0.43 stops per stop; over the frame p5
  −0.76, p95 +0.26 stops: here mostly dark things taken darker as wholes (the desk's underside,
  the bookcase, the photo's frame), the wall's right side a little lighter. Part of what the
  bins take may be colour rendering (an object's luma differing between the two pipelines).
- **Area statistics** (`tools/area-stats.py` on `AppleLookProbeTests`' pictures, saved with
  LIGHTSMITH_LOOK_SAVE=1): each picture's area map (8 tiles × 4 bins of its own brightness),
  stops from mid-grey, medians. All: iPhone (46) area p5 / p50 / p95 −3.80 / +0.20 / +1.48,
  range 5.20, detail sd 0.55, face over frame +1.15; Auto (69) −2.90 / +0.10 / +1.52, range
  4.22, detail 0.50, face +1.52; owner (33) −4.17 / +0.23 / +1.59, range 5.33, detail 0.51,
  face +1.42. Shade: iPhone −4.08 / +0.00 / +1.30, range 5.18, face +1.40; Auto −3.07 / −0.41
  / +1.48, range 4.20, face +2.14; owner −4.17 / −0.20 / +1.54, range 5.41, face +2.13. Sun
  range 4.84 / 3.71 / 4.23, indoor 5.62 / 5.16 / 6.13 (iPhone / Auto / owner). The owner
  against Auto on the same 33 photos: dark areas (p5) −0.65 (lower on 73 %), p50 −0.13, p95
  +0.11, range +0.72 (wider on 88 %), detail +0.03, face over frame +0.18 (19).
  What lifts Auto's dark areas: Shadows at 0, all p5 −2.81 → −3.40, range 4.22 → 4.64 (shade
  4.20 → 4.67, sun 3.71 → 4.18, indoor 5.15 → 5.72); without the region recipes −2.78, 4.17.
- **Area tone, a prototype** (`AreaTone`, `EditSettings.areaDarks`, not saved, not in the
  editor): a bilateral grid (8 tiles × 4 bins) of the light, each pixel's bin picked by the
  analysis' base layer, cells under the middle area by more than 1 stop taken down by a slope
  solved per photo so the dark areas (area p5) reach `targetDepth` under the middle as the
  stock shows them (its curve with the edit's black offset, Intensity and Contrast). Tried:
  a fixed slope 0.4 (all p5 −3.76, shade −3.65, indoor −5.30 past both references); the
  target judged in light (indoor −6.33: the stock's toe and black offset deepen dark areas);
  through the stock at 4.0 (all range 5.61, indoor 6.61: the stage reads its 256 px light
  0.4–1.1 stops shallower than the picture shows). At 3.4, with Auto's Shadows at 0, area
  range all 5.27 (iPhone 5.20, owner 5.33), shade 5.46 (5.18, 5.41), sun 4.61 (4.84, 4.23),
  indoor 5.84 (5.62, 6.13); all p5 −3.88 (−3.80, −4.17); detail 0.49 (Auto 0.50); sun's
  area p50 +0.77 → +0.50. Pairs: `WhiteBalancePairsTests` session `iphone`.
  Blind pairs, desktop (answers kept in `build/auto-data/pairs-answers/`). Round 1, area tone
  against Auto: 25 to 18 (p 0.36), 2 the owner marked as outliers; dark areas moved ¼–1.2
  stops 19–8, over 1.2 stops 4–5 (Auto kept on DSCF1168, 0659, 2828, 3099, 2440); repeats 6
  of 8. Owner: the contrast coming back is good, but on the Subject, people above all, dark
  clothes (a dark green sweater) went too dark to see detail and a brunette's hair lost its
  definition. Round 2, the Subject and people held back 75 % (`areaHold`) with Auto's Shadows
  on them (`areaSubjectShadows`): against Auto 24 to 9 (p 0.014), 2 skipped; against round 1's
  area tone on photos with people 5 to 10 (p 0.30); repeats 5 of 8 (3 of the 4 held-against-
  area the same twice). Owner after round 2: hold 40 %, no Shadows on the held area.
- **Bright areas** (Dec 21, finished pictures, medians, stops; iPhone / Auto / owner): bright
  areas over the middle area (area p95 − p50) 1.25 / 1.25 / 1.38; pixel whites over the bright
  areas (p99 − area p95) 0.84 / 0.69 / 0.72 (shade 1.03 / 0.72 / 0.73); detail inside bright
  areas (sd of pixel − area where the area is a stop over the middle) 0.34 / 0.31 / 0.36;
  p99.5 +2.39 / +2.26 / +2.46; mean share of the frame within 0.03 stop of white 0.34 % /
  2.02 % / 1.93 %.
- **Area tone's bright side** (Dec 21, `AreaTone.whites`): in bright areas each pixel's rise
  over its own area (the guide) stretched, one-sided. With the dark side at the 40 % hold
  (`auto-area`, whites 0.69, near white 1.99 %): stretch 0.35, whites 0.70 (near white 2.06 %);
  and Auto's Highlights halved, 0.71 (2.45 %); stretch 1.2, 0.74 (2.26 %), shade 0.75. The
  stock's shoulder takes the lift: the iPhone's whites sit higher with fewer pixels at white.
  The top of the picture (pixel p90 / p95 / p98 / p99 / p99.5 / p99.9, medians): iPhone
  +1.83 / +2.03 / +2.23 / +2.32 / +2.39 / +2.46, `auto-area` +1.69 / +1.93 / +2.09 / +2.17 /
  +2.26 / +2.45, owner +1.90 / +2.12 / +2.29 / +2.40 / +2.46 / +2.47. Over each picture's
  middle area instead (p95 / p99 / p99.5; the middle area itself from mid-grey): iPhone +1.74 /
  +2.07 / +2.14 (+0.20), `auto-area` +1.87 / +2.16 / +2.19 (+0.11), Highlights halved +1.90 /
  +2.15 / +2.19 (+0.16), owner +1.95 / +2.12 / +2.16 (+0.23): the gap above is the middle's
  level (exposure), not the top's. Pictures with over 2 % of the frame at white: iPhone 1 of
  46, `auto-area` 13 of 69 (Highlights halved 18), owner 7 of 33.
- **Area tone's bright side, as a ceiling** (Dec 21, replaces the stretch; `AreaTone.headroom`):
  in the dark side's zones, areas over a stop above the middle area that the picture shows
  within `headroom` of white come down as wholes to it, never under a stop over the middle.
  Auto's 13 pictures over 2 % at white: about 8 with bright areas far over the middle (1.3–2.8
  stops), 5 bright throughout (middle +0.9 to +1.7, bright areas 0.4–0.9 over it), left as
  Exposure's. With the dark side (`auto-contrast` against `auto-area`): headroom 0.6, pictures
  over 2 % at white 5 (mean 0.89 %), bright areas over the middle 1.17, range 5.10, detail in
  bright areas 0.30, p99 over the middle +2.07, 35 photos' bright areas moved; headroom 0.35:
  6 (0.96 %), 1.24, 5.19, 0.31, +2.10, 29 moved. Left over 2 %: DSC_0089, DSCF0267, 0203,
  2440, 2428 and one more (mostly bright throughout).
  Blind pairs, desktop, headroom 0.35, on the 29 photos whose bright areas it moved (answers in
  `build/auto-data/pairs-answers/iphone-bright-*`): both sides against the dark side alone 15
  to 12 (p 0.70), 2 skipped; repeats 5 of 8 (dark side alone twice on DSCF3099, 4431, 0272;
  both sides twice on DSCF0575, 9228767335). On the 13 photos over 2 % at white: both sides on
  DSCF7376, 3213, 2828, 2440, 2428, DSC_0089; the dark side alone on DSCF3099, 9535 (the two
  whose bright areas came down most, 0.40), 0003, 2065, 4431. By Auto's scene light (every
  answer, repeats included): shade, the dark side alone 10 to 4 (1 the same); overcast 2 to 0;
  sun 3 to 1 for both sides, golden 5 to 1, indoor 5 to 2, dusk 1 to 0. Owner: on DSCF3099 the
  sky came in grey; on DSCF9535 (sun, snow) perhaps the snow went dull.
- **Smart Contrast in the app** (Dec 21, owner: both sliders, Auto by the light): Darks
  (`smartDarks`) and Lights (`smartLights`) in Light (edit version 37), the hold fixed at 40 %
  on Darks only (`AreaTone.holdShare`), the grid measured from the analysis' decode
  (`EditAnalysis.areaLevels`). Auto: Darks 1 with Shadows 0; Lights 1 less 1 × the shade and
  overcast confidence (`Offsets.smartLights`). Finished pictures (`IPhoneBrightness`; iPhone /
  Auto before (`auto-old`) / Auto / owner, medians): area p5 −3.80 / −2.81 / −3.79 / −4.17,
  range 5.20 / 4.22 / 5.19 / 5.33 (shade 5.18 / 4.20 / 5.29 / 5.41, sun 4.84 / 3.71 / 4.48 /
  4.23, indoor 5.62 / 5.15 / 5.90 / 6.13), middle area +0.20 / +0.22 / +0.09 / +0.23 (shade
  0.00 / −0.32 / −0.53 / −0.20, sun +0.77 / +0.77 / +0.49 / +1.22); pictures over 2 % at white
  1 of 46 / 13 of 69 / 7 of 69 / 7 of 33 (Darks alone 13, Lights in every light 6), bright
  areas over the middle 1.25 / 1.25 / 1.25 / 1.38, p99 over the middle +2.07 / +2.07 / +2.15 /
  +2.12. Still over 2 % with Auto: DSC_0089 (golden), DSCF0267 and 0203 (sun, bright
  throughout), DSCF3099 and 4431 (shade), DSCF2440 and 2428 (indoor).
- **Detail inside dark areas** (Dec 21; sd of pixel − its area, stops, where the area is over
  a stop under the middle; medians, iPhone / Auto before / Auto with Darks / owner): 0.62 /
  0.44 / 0.46 / 0.51; within a stop of the middle 0.41 / 0.39 / 0.39 / 0.40. Darks gives a
  dark area one gain, so its texture keeps its ratios in light, and the stock's toe narrows
  it in the picture as the area goes down.
- **Shadows and Highlights on the areas** (Dec 21, owner: Darks and Lights folded into them,
  with a slider for the share): on new edits (`EditSettings.areaTone`, version 37) their
  regional share (`shadowsLocal`, `highlightsLocal`, shown as Shadows · Area and Highlights ·
  Area, following the strength ramp until moved) acts on the area grid (`AreaTone`) instead of
  the 2 % base layer; the tone curve keeps the rest. Shadows on the areas: negative deepens
  (Darks; the Subject and people held 40 %), positive lifts dark areas as wholes (0.75 per stop
  past the knee at full, at most 2.5 stops, fading out toward the photo's black by the pixel's
  own light). Highlights on the areas: negative brings bright areas under white (Lights),
  positive raises areas over a stop above the middle (0.5 per stop at full, never past 0.35
  stop under white). Auto on new edits: Shadows −(`autoDarks`), all on the areas; Highlights
  its fit, the share by the ramp. Darks and Lights (smartDarks, smartLights) removed.
- **Show Tone Map** (Dec 21, Mac, Light › Tones eye): Change (how far each pixel moves, blue
  darker, orange brighter; both parts, the area grid's, or the tone curve's) and Areas (each
  pixel at its area's shown brightness, the dark and bright zones tinted). At full Shadows −
  the middle area moves about 0.09 stop (the soft knee's tail).
- **What Contrast could do** (Dec 21, `AreaToneProbeTests.testSpreadByContrast`,
  build/auto-data/contrast-probe.json; the samples at Auto's exposure, Shadows and Highlights
  0, Contrast −1…1 through the stock's curve). The probe's spread (area p95 − p5 shown)
  matches the rendered pictures' (old Auto): correlation 0.90, 0.11 stop wider.
  - Spread, quantiles 10/25/50/75/90: the samples' light 1.81 / 2.68 / 3.56 / 4.52 / 5.85;
    their pictures at Contrast 0 2.14 / 3.25 / 4.40 / 5.10 / 6.76; old Auto 2.24 / 3.17 / 4.22
    / 5.49 / 6.87; iPhone 3.36 / 4.36 / 5.20 / 6.33 / 7.24; owner 2.24 / 3.42 / 5.33 / 6.84 /
    8.52.
  - Where the spread sits (medians, picture stops from the middle area): iPhone dark −3.90,
    bright +1.25; old Auto −2.76, +1.25. The iPhone's wider spread is all on the dark side.
  - The iPhone's spread against the samples' light, by quantile: 0.99 × light + 1.66.
    Contrast solved per photo to that: median 0.44 (quartiles 0.26, 0.77), 15 of 69 past 1,
    8 under 0. At it the dark side goes −2.53 → −2.86, the bright +1.60 → +2.02: the stock's
    toe takes most of what Contrast adds below the middle, its upper half little of it.
  - Not pairs: the iPhone's scenes are assumed to spread as the samples' do.
- **Our sliders fitted to the iPhone on the still life** (Dec 21, `StillLifeSliderFitTests`,
  build/gain-map/fit-result.json and fit-*.png; target: the iPhone's output per ¼ stop of scene
  light, medians away from edges, 33 bins, weighted by pixels; coordinate descent from Auto's
  exposure). RMS from the iPhone's curve, stops: Auto 0.31; Exposure alone 0.29 (−0.10);
  + Contrast 0.23 (+0.18); + Highlights 0.21 (Contrast +0.10, Highlights +1.00, at its end);
  + Shadows 0.18 (Contrast −0.08, Highlights +0.90, Shadows −0.28); Exposure, Highlights,
  Shadows, Whites, Blacks without Contrast 0.13 (−0.32, +0.45, −0.20, +0.48, +0.05); all six
  0.14 (−0.27, Contrast +0.30, +0.73, +0.18, +0.20, +0.08); all six with Shadows and Highlights
  on the areas 0.14 (Contrast +0.40). A superset scoring worse than its subset: the search
  stops in different places on a flat surface, many settings about as near. Every fit with
  Highlights has it positive (+0.45 to +1.00; Auto's −0.28). What the best leaves, per bin:
  ±0.1–0.2 from −4.5 to +1.35 scene stops, alternating bin to bin (single objects); the
  mid-tones (−0.9 to +0.1) 0.13–0.21 too bright; the deepest (under −5.4, 4 % of the pixels)
  held up 0.3–0.5 where the iPhone goes on down to −7.6 from mid-grey (the floor about −7.0).
- **Push and recover** (Dec 22, the owner's technique: Contrast until the ends start to crush,
  then lift blacks and recover highlights; their 32 training edits are on Neutral with Contrast
  left out on purpose, so they don't show it). `Targets.pushRecover`, `AutoTuning.pushCap` etc.,
  trials at 512 px on the edit's stock; crushed = within 2 luma of the stock's own black or
  white. Tried on the 69 samples (`AreaToneProbeTests.testPushNotes`):
  - Both ends to 1 % crushed, then each back to 0.2 %: at Contrast 0 many frames already have
    1–25 % there (night 84 %), so Contrast went to the cap where one end was far over and
    Shadows +0.60 / Highlights −0.70 (the ends of Auto's ranges) on most.
  - Either end 1 % more than at Contrast 0; blacks back to where they were, whites to where
    they were or 1 %: Shadows at its end on 16 (it barely moves the deepest blacks), Highlights
    on 20 (blown skies).
  - With 0.3 % slack and, out of reach, as little as gets within it of the most the slider can:
    Contrast q10/25/50/75/90 +0.06 / +0.10 / +0.23 / +0.43 / +0.63 (4 at the 0.8 cap), Shadows
    0 / 0 / +0.07 / +0.19 / +0.27 (none at the end), Highlights −0.61 / −0.37 / −0.22 / 0 / 0
    (1). Blind pairs against Auto: `WhiteBalancePairsTests` session `push`.
  - The push lifts faces after exposure's skin cap (exposure first): on the 45 samples with
    faces, the lightest skin on the edit's stock moved median +0.6 luma (q10 −2.8, q90 +2.9),
    faces over 75 13 → 19; most where Contrast was high and nothing recovered (DSCF0659 85.6 →
    90.6, DSCF5563 73.6 → 78.3, DSCF8111 81.6 → 85.5, DSCF7924 73.6 → 77.3).
  - Each person held on their own instead (owner, Dec 22; `AutoPeople.swift`): with push and
    recover, exposure no longer comes down for the lightest face; after the region recipe, each
    face whose skin (95th) is over the cap gets its person's Person Exposure (−1.5 at full,
    solved) to the cap, then Skin's Highlights the shine. A face no person mask places falls
    back to the frame's exposure for it alone (none on the samples). Holds on 42 faces in 30
    photos, −0.03 to −1.50 (DSCF3466 at full, face 100; 9228767335 −1.31, 97; DSCF4489 −1.34,
    98).
  - Blind pairs (Dec 22): the owner stopped at pair 6 of 43 (DSCF0659), today's Auto on the
    right "so much better that it's not worth continuing". Pairs 1–6 had push and recover on
    the left in 5. DSCF0659: Contrast +0.66, the lightest skin 92.6 → 98.9 before its person's
    hold (−0.83), Shadows +0.27, Highlights −0.19.
    What the owner saw: the exposure difference between the people and the scene, and the
    contrast overcooked.
  - Blind pairs, second run (Dec 22): per-person hold removed (the face cap as today), the push
    unchanged. 35 photos, 43 answers: today's Auto 20, push 13, same 1, skip 1 (first answers).
    8 repeats: 7 kept their answer, 1 went push → same. By the push's Contrast: up to +0.30,
    Auto 9, push 6, same 1; +0.30 to +0.55, push 7, Auto 3, skip 1; over +0.55, Auto 9, push 1
    (DSCF0240). With people Auto 16, push 11; without, Auto 4, push 2.
  - Cap set to 0.5 (Dec 22): 15 of 69 samples came down to it; median Contrast stayed +0.23.
- **Recover, then stretch** (Dec 22, the owner: on edits with Highlights and Shadows pulled way
  back, a little Contrast to stretch the picture back; `Targets.stretch`):
  - Still life (`StillLifeSliderFitTests`, `LIGHTSMITH_STRETCH=1`): Auto Highlights −0.28,
    Shadows 0, p10–p90 spread 75.0 → 73.0 luma. Contrast giving back half of it +0.06, error
    against the iPhone 0.264 stops; all of it +0.13, 0.239 (Auto 0.309). With all of it the
    dark side from −4.5 to −2.5 stops is within ~0.1 of the iPhone; the iPhone stays 0.2–0.3
    darker just under mid-grey, 0.2–0.25 brighter in the brights, and lifts the deepest blacks
    (−7.4 against −7.75).
  - Measured from the samples' p10–p90 spread it failed: on dark frames (DSCF2120, DSCF3478)
    Contrast narrows p10–p90, on wide ones (DSCF4840) +0.5 gave back 3 luma. So Contrast is a
    ramp on the sliders: share × (Highlights down + Shadows up), cap 0.5. Share 0.5: median
    +0.12, quartiles +0.11/+0.15, max +0.27. Share 1.0 (in the pairs): about double.
  - Blind pairs (Dec 22), share 1.0 against today's Auto: 35 photos, 43 answers. First answers
    stretch 19, Auto 15, skip 1 (all answers 23–19). 8 repeats: 6 kept their answer, 2 flipped
    (DSCF3099 stretch → Auto, DSCF3213 Auto → stretch). By Contrast: under +0.30, stretch 15,
    Auto 10; +0.30 to +0.33, stretch 4, Auto 2 (+ DSCF2099 skipped at +0.50); +0.36 and over,
    Auto 3 of 3 (DSCF0831, DSCF4840, DSCF2120). With people stretch 15, Auto 13; without 4–2.
    Answers in `build/auto-data/pairs-answers/`.

### Highlights and shadows

Solved in the stock's output, after Exposure:

- **Highlights**: if more than ~0.5 % of the frame (on the base layer, so a specular glint
  doesn't count) sits in the stock's shoulder (output L* > ~96, or within a stop of the stock's
  clip), lower Highlights until the 99.5th percentile of the base layer reaches L* ~94. Never
  raised by Auto.
- **Shadows**: if a meaningful area (> ~10 % of the frame) sits between protected black and
  L* ~20, raise Shadows until that band's median reaches L* ~25. Frames with a clear black
  (low-key, stage) are left alone, as Black protection already respects them.
- **Effective ISO** limits Shadows: high-ISO and DR400 frames (`NoiseTuning`'s effective ISO)
  get less lift, so Auto doesn't uncover noise the owner then has to fix.
- Exposure is re-solved once after, as lifting shadows and lowering highlights move the metered
  mean.
- **Sunny days push harder** (owner): the scene's range (base layer's 99.5th to 2nd
  percentile, in stops) drives how far each goes, so a wide-range sunny frame gets more than a
  soft one. With targets set in the output, that mostly falls out; tuned on the owner's edits.
- **Local share** follows each slider's strength (A3), so Auto sets only the two sliders.
- Caps: Highlights −70, Shadows +60. Whites, Blacks, Contrast are **not** touched: the stock
  owns contrast; changing it would fight the stock the owner picked.

### Saturation (Vibrance)

Auto uses **Vibrance** (protects already-saturated colour), not Saturation.

- **0 since Dec 2** (was +6: owner, "Neutral lacks colour"). New edits open on Classic at
  70 % Intensity, which carries the colour; films have their own; Neutral stays the plain base
  (A7). The scene rules' Vibrance offsets still apply. The owner's +6 on Neutral edits isn't
  counted as Auto's error (`AutoReference.neutralVibrance`).
- **No C\* rule** (revised Dec 1): every one of the owner's recent edits is at +6, flat light
  included (Auto's error 1.7). The overcast, haze and garish adjustment waits for edits that ask
  for it.
- Solved on Neutral, like everything else (A7 keeps the stocks from needing their own).

### Faces, subject and scene masks

The owner's edits apply nearly the same recipe wherever the region is found (table above), so
Auto starts from that recipe and scales it, rather than solving each from scratch:

| Region | Auto sets (owner's median) | Scaled by |
| --- | --- | --- |
| Faces | Skin 0.20, Eyes 0.29, Teeth 0.36, Lips 0.05; Skin Warmth +0.07 | Face size (small faces less, as for closed eyes) |
| Subject | Exposure +0.09, Clarity +0.04, Contrast +0.03 | How dark the subject sits against the frame (brighten more when darker) |
| Sky | Contrast +0.16, Saturation +0.11, Dehaze +0.05; Exposure down when bright | Haze and how close to clipping it is |
| Mountains | Dehaze +0.08 | Haze (the dark-channel map) |
| Greenery | Saturation small, if dull | C* |

Detail by region (Texture, edge-aware Clarity, Sharpening per mask, held back by ISO) is
built (Dec 2, edit version 13; `docs/NOISE-PLAN.md`, "Revised plan: detail by region"); its
recipe joins this table from the owner's edits with the new sliders.

Needs masks found when Auto runs (today only when the Masks tool opens): Auto finds them, a
few seconds on the phone, behind a progress state. Global first, then regions, since the
regions are judged on the globally corrected picture.

### Straightening

Vision's horizon detection (`VNDetectHorizonRequest`) on the preview; apply when it's
confident and the angle is within ±5° (the owner's were −3.3° to +4.3°), else leave it. The
editor's crop for straighten stays as it is. Later: vertical lines (buildings) as a second
cue.

### Bad light (the real gap)

The owner's edits so far are of photos in decent light; that's where they shoot. The gap
between the X-T1 and an iPhone is **bad light**: harsh midday sun on faces, backlit people
against a bright sky, half-sun/half-shade faces. There the iPhone makes a usable photo and the
camera's RAF is often a throwaway. Making something useful of bad light is the point of Auto.

What the iPhone does there, and the single-RAF equivalent:

| iPhone | Keepers, from one RAF |
| --- | --- |
| Never lets a face blow; lifts the face's shadow side (a virtual fill light, local tone mapping on the face) | Strong, more local Shadows/Highlights (A3's coupling); People exposure; a **face fill** tool if those aren't enough (new) |
| Sky and subject toned apart | Sky mask pulled down, subject lifted (A5) |
| Several frames merged for range | One frame: the RAF's ~2 stops of headroom (more at DR400); Keepers' bracket merge when the photographer bracketed |

So in bad light Auto goes much further than the owner's good-light averages (−0.2 / +0.2):
the Highlights/Shadows solve scales with the scene's range, and the skin ceiling's "sun may
blow" relaxation applies only to good sunny scenes, never to rescuing a face.

**Data needed**: 10–15 bad-light throwaways, edited by the owner as far toward usable as
Keepers allows, with a note where the tools ran out ("wanted to lift just the shadow side of
her face"). Those notes decide the next tools.

### Light classification (spikes, Dec 1)

- **Scene light**: MobileCLIP2-S2, zero-shot on the whole frame (`tools/scene-light/probe.py`,
  the owner's labels in `labels.txt`): **21 of 26**; S0 18–19. Misses are mixed light (the
  beach at a low sun with people in each other's shade; the pool, a sunny day with the kids in
  shade). Crops around the faces did worse (4 of 8 vs 6 of 8): the model needs the context.
  ~0.8 s per photo on the Mac's CPU (S2); not yet converted to Core ML.
- **Content**: Vision's classifier gives fire, snow, indoor, pool, beach reliably (no light).
- **Sun on a face** (`FaceLightProbeTests`, the owner's labels in `faces.txt`): only the shadow
  side's blueness separates it (sun leaves shadows to the blue sky): **30 of 34** at ≥ +0.19.
  Lit-to-shadow ratio, edge hardness and face-vs-scene don't beat chance (soft directional
  light, like the grandma in the cart or the girl by the fire, is as directional as sun). Fails
  on front-lit faces (no shadow side) and mixed light. All 9 sunlit faces are from two photos:
  not to be trusted yet.
- **Rule until there's more**: the skin ceiling holds unless the scene reads as sun *and* the
  face shows sun-type blueness; unsure means the ceiling holds (a sunlit face a touch dark is
  the safe failure).

### Scene rules (A8)

The meter and the dark-end lines are one person's good-light averages; they don't know dusk
from noon. Scene rules add the conventions a photographer applies by light and content, on top
of what Auto already computes. Owner approved the approach Dec 1; the numbers below are the
starting point for their review.

**How they apply**

- Each rule is an **offset** to Auto's result (Exposure in EV, Highlights/Shadows/Contrast/
  Vibrance in slider points ×100, white balance in kelvin from as-shot), not a replacement.
- **Confidence is the multiplier**: MobileCLIP gives a probability per light class; the applied
  offset is Σ p(class) × offset(class). 60 % golden hour and 30 % shade gets 0.6 of golden
  hour's offsets plus 0.3 of shade's: no hard switches, no jumps at the boundaries. Content
  flags (Vision's labels, the scene model) scale the same way by their confidence.
- **Light and content stack** (sun + snow, golden hour + backlit); the sum is held to Auto's
  caps.
- **Every rule earns its place**: tested against the owner's edits on the Mac (their light
  labels in `tools/scene-light/labels.txt` give the classes without the model, so the rules
  and the classifier are tested apart). A rule that doesn't reduce the error is shrunk or
  dropped. The big risk is **double counting**: the meter was fitted on these edits and already
  absorbs some of this (it pushes the owner's dim indoor frames about a stop), so an indoor
  +0.3 on top may overshoot.
- One table in code (`AutoTuning`), so tuning on the phone is changing numbers.

**By light** (one class per photo, blended by probability):

| Light | Exposure | Highlights | Shadows | Contrast | White balance | Colour | Notes |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Bright sun | 0 to −0.2 | −15 | +10 | 0 to −5 | as shot, slightly warm | Vibrance 0 (already saturated) | Owner: sunny days need more. Skin may pass 80 on the sunlit side (lifts the skin cap; with the face's sun-type blueness, see "Light classification") |
| Open shade | +0.2 | — | — | +5 to +10 (flat light) | warm +200 to +400 K (shade is blue) | Vibrance +5 | The owner only ever warmed, by 100–750 K |
| Overcast | +0.2 to +0.3 | −10 (bright sky) | — | +10 | warm +200 K | Vibrance +10, a little Dehaze | Grey days read dull and flat |
| Golden hour | 0 to −0.1 | −10 (sun, glare) | small (keep shape) | — | keep the warmth | Vibrance 0 to +5 | Skin at or under 80; mood kept |
| Dusk / blue hour | −0.5 | — | −10 (let it go dark) | — | keep it blue, don't warm | Vibrance +5 (blues) | Owner's suggestion: mood over detail |
| Night | −0.7 to −1 | −20 (lamps) | 0, blacks stay black | — | keep mixed light | — | Meters drag night toward grey |
| Indoor, lamps | +0.3 (check double counting) | — | +10 | +5 | remove about ⅔ of the warm cast | Vibrance 0 (skin) | Indoor skin band 70–80 |
| Indoor, window light | expose for the face | −20 (window) | +10 | — | as shot | — | The train (DSCF3478): face lit hard, skin allowed brighter |

**By content** (flags, stacked on the light):

| Scene | Exposure | Highlights | Shadows | Other |
| --- | --- | --- | --- | --- |
| Snow / beach (high key) | +0.5 to +1 | −15 (keep snow texture) | — | snow neutral white, not blue |
| Fog / mist | +0.3 (airy) | — | 0 | no Dehaze, no Contrast: keep it soft |
| Backlit subject | (the meter handles it) | −25 | +15 | local share up (A3 does this). Not built: no classifier gives it |
| Firelight / candles | −0.3 | — | 0 | keep all the warmth |
| Stage / concert | −0.3, blacks kept | −20 (spotlights) | 0 | keep coloured lights |

**Steps**

1. **Owner review** of the two tables (especially the colour and white balance columns).
2. **The rules in code** (`AutoTuning.sceneRules`), applied in `AutoAdjust.Scene.solve` after the
   meter and the dark-end lines, then the caps; the skin cap stays last.
3. **Test on the Mac**, rule by rule, with the owner's light labels standing in for the model:
   mean error per slider with and without each rule, on the 23 edits (more: the owner's
   bad-light and landscape batches when they come). Keep, shrink or drop.
4. **The classifier in the app** (done Dec 1; "Results of step 4" below): MobileCLIP2-S2's image encoder to Core ML (the seven text
   prompts' embeddings baked in as constants, so only the image half ships; S0 if S2 is too
   big or slow: a third the size but it called golden hour "shade"). Content flags from Vision's
   classifier (snow, fire, beach, indoor, stage) and the scene model (sky, fog). Then the same
   test with the model's probabilities instead of the labels: the gap is the classifier's cost.
5. **Sun on faces** comes with it: the scene reads as sun and the face shows sun-type blueness →
   that face's skin may pass 80 (the beach, the river boys, DSCF3339).
6. On the phone; the log line names the classes and their weights ("golden 0.62, shade 0.30:
   exposure −0.06, highlights −7…").

**Results of step 3** (Dec 1; 18 of the owner's edits carry light labels: sun 7, shade 3,
golden 3, overcast 2, indoor 2, dusk 1, night 0). The plan's table as written made every slider
worse: exposure 0.30 → 0.32 EV, Highlights 9.6 → 14.7, Shadows 9.0 → 10.6, Vibrance 2.6 → 5.0.
The double counting was real: the meter and the dark-end lines were fitted on these edits and
already carry most of it. Per light, what the owner's edits still ask of Auto (owner − Auto) and
what was kept:

| Light | Asks (exposure; H, S, Vibrance ×100) | Kept |
| --- | --- | --- |
| Sun | +0.09; +4, +5, −4 | nothing. Sun's deep shadows already get more Highlights and Shadows from the dark-end lines; the owner's "sunny days need more" is that |
| Shade | −0.02; +7, −8, −1 | nothing |
| Overcast | +0.36; −7, −14, −3 | ~~exposure +0.25~~ → **Shadows −0.10, exposure 0** (Dec 2): the +0.25 came from two no-subject frames (the meter's weak spot); on all six overcast photos the owner lifted shadows less than Auto (−4 to −20). Overcast shadows error 11.8 → 3.7; all 33: shadows 9.0 → 7.7, exposure 0.25 unchanged |
| Golden hour | +0.50; −3, −5, 0 | nothing (the +0.50 is the beach alone, +1.38: sun on faces, step 5) |
| Dusk | −0.35; +1, −1, −6 | exposure −0.40 (one photo) |
| Indoor | +0.20; +4, −3, 0 | nothing (the train +0.76, window light on the face; the dinner −0.36) |

Vibrance never moved with the light (the owner sits at +4 to +8 throughout), so no rule sets it.
With the kept rules: exposure 0.30 → 0.29, the rest unchanged. Night and the content rules
(fog, fire, stage) keep the table's values with nothing to test them against:
these good-light edits have none of them. They wait for the owner's bad-light batch.

**Results of step 4** (Dec 1).

- **Licence**: MobileCLIP2's weights are apple-amlr (research use only), so they can't ship.
  Shippable models through the same labels test (26 photos; `probe.py` with each model's own
  logit scale): ViT-B-32-256 DataComp (MIT) 20, ViT-B-32 LAION-2B (MIT) 20, ViT-B-16 SigLIP2
  (Apache) 20, ViT-B-32 SigLIP2 17, ViT-B-32 DataComp-XL 16, ViT-B-16 DataComp-XL 15;
  MobileCLIP2-S2 was 21. **ViT-B-32-256 DataComp** went in: 29 ms on the Mac's CPU.
- **The model** (`tools/scene-light/convert.py` → `Resources/SceneLight.mlpackage`): the image
  encoder with the seven classes' prompt embeddings baked in as its last layer; out come the
  seven probabilities, class names in its metadata. 8-bit weights, 84 MB: the same pick as
  PyTorch on all 31 sheets, probabilities within 0.07. 6-bit (64 MB) moved probabilities by up
  to 0.39 and 4-bit (42 MB) broke it; since the probabilities are the rules' multipliers, 8-bit.
- **In Auto** (`SceneClassifier`): the light from the photo as it opens (the centre square),
  content from Vision's classifier (snow, beach, haze → fog, fire/fireplace/candle, concert/
  performance/nightclub → stage), its confidence ramped from 0.3. `Scene.classes` holds them;
  the log names them ("scene: sun 0.98: … skin cap +10").
- **The classifier's cost**: its pick is one of the owner's on 12 of the 18 edits. With the
  rules, exposure 0.32 EV against 0.30 with no rules, 0.29 with the owner's labels. The misses
  that cost: the still lake (overcast) read as dusk 0.93, the dock at golden hour as shade.
- **Snow, tested after all**: Vision flagged the two snow edits (0.85, 0.73) and the owner took
  both a little darker; the plan's +0.75 cost 0.6 EV each. No snow rule: the meter's bright end
  already handles high key. (Still classified, for the log.)
- **Sun and beach raise the skin cap to 90** (owner, Dec 1: blown skin in bright contrasty sun
  is fine). The owner's sunny faces sit at p95 90–99 (the beach, DSCF3339, the train's window
  side), except the summit kid looking into the sun (81), which it now overshoots by 0.47 EV.
  The beach gains 0.2 EV with the classifier's sun 0.36 (Vision doesn't see beach there);
  the train, read as sun 0.84, gains 0.57. Net with the classifier: 0.32 → 0.31.

**The second batch (Dec 1, 10 more edits, 33 in all; out of sample for every fit):**
- **Exposure held**: 0.30 EV on the new ten before any change (0.35 on the first 23).
- **Sun misread**: the classifier called the café, both graduates and the pool sun (0.88–0.98);
  the owner labelled them overcast and shade. Prompts couldn't fix it (30 → 32 of 41 at best,
  same false alarms), nor could an adapter trained on the labels (held out: 28–29 of 41).
  Vision could: every sun false alarm lacked an outdoor label and every photo in sun had one
  ("blue_sky" appears on no overcast, shade or indoor photo). Now CLIP's sun counts only as far
  as Vision sees outdoors, and where Vision sees an interior or a performance the outdoor
  lights give way to indoor (`SceneClassifier.combine`); the stage with the medal now reads
  indoor. Picks 21 → 23 of 33. The uniformed group still reads golden: Vision sees nothing there.
- **The skin cap follows the faces' spread**: with several faces, the cap on the lightest rises
  by half the spread between the lightest and darkest skin (held at 90): where complexions mix,
  the owner exposes for the group. 0.33 → 0.28 EV on all 33, 0.41 → 0.24 on the ten with
  several faces. The summit kids (one face in shadow) lose 0.4 EV.
- **The sun rule stays**: with the labels it helps the sun photos (0.32 → 0.28); with the
  classifier it's neutral (0.28 vs 0.29 without).
- **Highlights and Shadows refitted on 33**: the newer edits pull highlights harder (median
  −0.31 vs −0.21) and lift shadows less (0.11 vs 0.23).
- **Totals** (sheets, all 33): exposure 0.33 → **0.29** EV (0.24 with the labels), Highlights
  10.5, Shadows 9.1. New ten: exposure 0.15, Highlights 13.5 (still the weak spot).

White balance rules need A4's white balance first (Auto keeps the edit's white balance today);
until then the white balance column is recorded but not applied.

### Skin and window highlights (Dec 4)

The owner's asks (Dec 4): bring back glare and direct sun on skin without flattening the face
(DSCF0003, the mug: the nose past 80 on Auto while the rest of the face sat well), on Auto too
and on the beach (DSCF0765); and bring blown windows back in interiors (DSCF3478, the train),
where Windows' Exposure ran out at −2 and its mask missed panes.

- **Skin Highlights** (People › Skin, `skinHighlights`; on arms and hands too, owner's pick):
  a soft shoulder on the light before the stock from where the stock renders luma 68, measured
  half from each pixel and half from its region (the base layer), so hot spots come down and
  texture and the face's shape stay (`FilmLight.maskedTone`, `FilmTuning.skinHighlights`).
  DSCF0003 at −100: skin's 99th percentile 87 → 79, median and 90th unchanged.
- **Windows**: Exposure −4…+2 (Sky too), a Highlights slider, tone blended in stops so a
  darkened view has no bright rim where the mask fades (edits from 15 and earlier keep blending
  in light: `linearMaskBlend`). The mask adds every bright pixel where the model leans window
  (0.08–0.25 after a 2-cell widening; guide luma 0.55–0.80), widened softly over the pane's
  out-of-focus rim (`WindowMask`). DSCF3478: the narrow pane and the far row now in, the white
  cap and sunlit wood out (with guide luma from 0.30 both came in).
- **Auto** (`AutoHighlights.swift`), after the region recipe, in Auto's picture with its masks:
  Skin Highlights bring the faces' skin (the face models', not the Skin mask, which took in
  DSCF6405's white dress) 99.5th percentile to 79 + 3 + half the cap's raise (sun, beach, mixed
  complexions; 80 + half the raise since Dec 6, when the cap went to 75), keeping 80 % of the strength that takes (owner, Dec 4: the full amount was a
  little strong); Windows blown at their 90th percentile (> 95) come down to 88 by Exposure −3 and
  Highlights −80 per unit strength. Auto's other values are unchanged on the 33 edits.

### Sky pulled until its detail is back (Dec 8)

The owner's ask (Dec 8): meter the sky on its own and bring it to a baseline that depends on
the light. Built first as a land meter and a sky target for each light, both off; then
checked against 50 of the owner's Neutral edits exported from the Keepers library (Dec 8,
`samples/auto-export-2026-12-08`), 22 of them landscapes with a sky.

First version, measured on those 22:

- Land meter (the meter read again without the sky's cells, Auto solved again from it):
  exposure error against the owner 0.53 EV mean, against 0.39 for Auto today. It lifts the
  land, typically by about 8 luma (DSCF0058: 31 → 43; owner 30); the owner's land is mostly
  within a few luma of Auto's today.
- The owner's sky median by light: dusk 42–95, sun 41–88, golden 67 and 89, overcast 72–77,
  shade 64 and 100. A target for each light doesn't fit; the target version's sky median was
  further from the owner's (about 9 luma mean) than Auto today (about 7).

The owner's account (Dec 8): they pull the sky until the waveform shows nearly all the detail
back from pure white; every picture is different; broad daylight isn't the problem, the edges
of the day are.

What's built now (`AutoSky.swift`, `AutoSkyTuning.enabled` false), in the region stage after
the recipe:

- **When**: a landscape (sky ≥ 10 %, no portrait faces, ≥ 25 % land, snow ≤ 0.5) whose sky
  meters at least 3 stops over its land (`AutoSky.Reading.gap`: the meter on the sky's cells
  against the meter without them).
- **How far**: the sky's pixels at luma ≥ 97 in Auto's picture that are under 97 with Sky
  Exposure at the floor (−1.25) can come back; Sky Exposure is solved so the 90th percentile
  of those is just under 97. Under 2 % of the sky recoverable: left alone. The land meter is
  gone; the land reading stays for the gap.

Measured on the 22 (Sky Exposure: Auto pulled / owner):

- Gap under 3 stops (13 photos): untouched; the owner's pulls there are −0.28 at most.
- Gap of 3 or more (9): DSCF0382 −1.14 / −1.12, DSCF0546 −1.15 / −1.13, DSCF0934 −0.47 /
  −0.52, DSCF0286 −0.73 / −0.88, DSCF0058 −0.76 / −1.04, DSCF5724 −1.25 / −1.15, DSCF3617
  −0.59 / −0.28, DSCF1030 −0.38 / −0.85, DSCF3099 −1.25 / −0.03. Mean error 0.29 EV, against
  0.73 for the recipe alone.
- DSCF1030: the owner also lifted the exposure 0.58 EV over Auto's, so their sky ends where
  Auto's was (median 71 / 72). DSCF3099: the owner left a small sky (12 %) white. DSCF5724:
  the owner's exposure is 1.65 EV under Auto's; Auto's sky stays at 100 at the floor.
- Pulled by hand on the glacier: past about −1.5 on the Sky mask, a pink rim shows along the
  right-hand ridgeline, and the recovered clouds turn magenta as they're pulled down.

Horizon guard (Dec 8): the owner found the pull looked wrong where what's under the sky is
also bright: the red car at sunset (`samples/edit-backup-2026-12-02/DSCF3621`, edited on
Ektar, so not in the Neutral export). Sky 5.0 stops over the land; the haze over the far
ridges is land, nearly as bright as the sky. Pulled −1.08, the sky along the horizon went
under the haze with a dark seam at the join; the owner's Sky Exposure is −0.25.

- A guard over the whole land (its 90th percentile, 47 here) didn't catch it: the land is
  mostly the road and the car.
- Now: along the horizon (sky and land within 3 % of the long edge of each other,
  `AutoSky.horizon`), the sky's median is kept 5 luma over the land's 75th percentile there,
  and a sky already there isn't pulled. DSCF3621: −0.36. With the land's 90th percentile
  instead, DSCF0382 was held at −0.81 (owner −1.12); at the 75th it isn't held. None of the
  other 22 is held.
- Measured on the owner's own edits, the horizon sky sits under the horizon land's 90th
  percentile on several pulled photos (DSCF0546, the glacier's bracket: 77 against 99, snow;
  DSCF0058: 76 against 91).
- Review (Dec 9): a Sky mask whose soft edge is wider than the band leaves no horizon, and
  the sky went unguarded. Now the band widens to 9 %, and with no horizon even so the sky
  isn't pulled; none of the 23 lost theirs. The white that can come back is now what falls
  under 96 at the floor, the solve's target (was under 97, which sent a sky whose white
  stopped between the two to the floor): DSCF0382 −1.14 → −1.09 (owner −1.12), DSCF0546
  −1.15 → −1.09 (−1.13), DSCF5724 −1.25 → −1.21 (−1.15), DSCF3099 −1.25 → −1.22 (−0.03);
  the rest unchanged.
- `RegionTests.testRecipeAgainstTheOwner` (33 older sample edits) is over its bar with the
  pull on: 45.6 per photo against 45.0 (90.0 / 2); 42.8 with it off. DSCF3099 alone: the sky
  pulled where the owner left it (error 31 → 147); DSCF0934 improves (58 → 34).

The pull is on in the editor (`AutoSkyTuning.enabled`) since the owner checked the sheet.

### Background pulled behind people in shade (Dec 9)

The owner's case: people in shade before a sunny background (DSCF4840, the UTV). Exposing for
the people pushes the background up the stock's shoulder. The owner brings it back with the
Background's Exposure, Highlights to finish; Highlights alone was the wrong lead (at −100 on
the first shoulder the sunny grass moved 89 → 87 luma; Exposure −1.0 in all, 89 → 81, read
better). The Background mask gained Highlights (edit version 19), kept gentle for hand edits.

- Metering (`BackgroundMeterDataTests`, 48 sample photos with a Subject): the background's
  mean over the Subject's misses DSCF4840 (+0.87, mid-pack: the shaded UTV beside the people
  is background too). Its bright part, the 75th-percentile cells, finds it: +2.76.
- Over +2.5 stops: 8 photos. Out by rule: snow (DSCF9535 0.82, DSCF0203 0.73; the owner: a
  snowy background is meant to be bright) and no face found (DSCF0203, DSCF0934, DSCF3377).
  DSCF1700 sits just under, at +2.49.
- The owner's pulls (by hand, Dec 9), Background Exposure / Highlights: DSCF4840 −1.0 / −26,
  DSCF3213 −0.7 / −22, DSCF0267 −0.8 / −30 (all three at +2.75 to +2.79), DSCF3628, a lit room
  behind, −0.4 / −20 (at +2.97). The amount follows the light, not the gap.
- DSCF0267 at −0.8: a white rim along her arm, the Subject mask reaching a pixel or two past
  the skin. Background Choke +0.08 closes it; +0.15 draws a dark line on the skin.
- `AutoBackground` (on since Dec 9, when the owner checked the sheet; `AutoBackgroundTuning.enabled`): portraits, not snow, at +2.5 or
  over, eased in from +2.25: −0.85 / −26 in daylight, toward −0.4 / −20 with Auto's indoor
  reading, Choke +0.08. On the owner's four: −0.85 / −26 (three), −0.47 / −21 (DSCF3628). It
  also reaches DSCF1700 (−0.81, the sky behind a boy on a climbing frame) and DSCF0575 (−0.30,
  the owner's own −0.17). Eased in from +2.0 it had reached DSCF0575 at −0.57, DSCF3657 at
  −0.24 and DSCF3286; narrowed to +2.25 on the owner's word, Dec 9.

## Testing

- **Contact sheets**: an `AutoSheetTests` like `StockSheetTests`: every sample as opened, and
  with Auto, side by side with the camera JPEG, into `build/auto-sheets/`. This is the main way
  to review it.
- **More frames**: nine samples aren't enough for white balance. Needed: tungsten interiors,
  shade, mixed light, sunset, snow/high-key, stage/low-key, backlit faces, overcast landscape.
  The five high-contrast frames outside the repo help; the owner's card has more.
- **The owner's own edits as ground truth**: edits saved to Photos carry their settings
  (adjustment data). For each, compare Auto's values with the owner's (exposure in EV,
  temperature in mireds, Highlights and Shadows in slider units). The best measure available
  of "what the owner would have done".
- **Gates**: (1) Auto never moves a sample by more than its caps; (2) on frames the owner
  rates as already good, Auto stays in the dead bands; (3) on the owner's edits, Auto's mean
  error is smaller than the unedited start's for each slider; (4) owner review of the sheets.
- Unit tests for each estimator on synthetic patches (a grey card under 3000 K must solve to
  ~3000 K; a uniform mid-grey frame sets Exposure to ~0).

## Milestones

Each ends with a gate, as in the film plan.

- **A0. Harness — done Dec 1.**
  - `AutoAdjust` (`Editor/AutoAdjust.swift`): `solve(source, settings:) → Result` (settings,
    the `Values` Auto sets, notes on each decision). Returns the opening values for now. Caps in
    `AutoTuning`; `Values.limited` enforces them (Gate 1).
  - The owner's edits (`Tests/…/AutoReference.swift`): beside a RAF in `samples/` or
    `samples/edits/`, either `<name>.AAE` (Photos' sidecar: on the Mac, File › Export › Export
    Unmodified Original; on the phone, Share › Save to Files with Options › All Photos Data) or
    `<name>.json` (the `EditSettings` JSON).
  - `AutoSheetTests` (`LIGHTSMITH_SAMPLES=1 swift test --filter AutoSheetTests`, ~6 s for the
    nine samples): `build/auto-sheets/index.html` with camera JPEG, opened, Auto, and where the
    owner edited the frame their edit and Auto on their stock; `index.json` with every value;
    mean error per value against the owner's edits (opened → auto), also printed.
  - `AutoAdjustTests` (CI): values round-trip through settings, caps, reading an AAE.
- **A1. Exposure, Highlights, Shadows — done Dec 1** (`AutoAdjust.Scene`). The photo is
  decoded once (1500 px, for the analysis and the face models' skin) and shrunk to 512 px;
  each trial goes through the real renderer (`approximate` for exposure, then `finish` on
  Neutral with nothing else applied) and is measured as the waveform shows it.
  - **Highlights −0.19, Shadows +0.20**: the owner's style. They set about these on nearly every
    good-light photo, clipped or not; no measurement predicted their amounts better than the
    median (Shadows against the dark end: 11.2 vs 11.4 error). The extra for harsh light has to
    come from the bad-light photos.
  - **Exposure with a face**: the lightest face's skin (95th percentile) to **79**. Within
    0.04–0.17 EV of the owner on 6 of 8 portraits. Faces centred in the outer 8 % of the frame
    don't count (DSCF4431's only faces are cut off at its edges).
  - **Exposure without one**: halfway between +0.5 (the owner's usual push) and the exposure
    that puts the bright end at 95. A single brightness target for the frame failed (the
    owner's pictures range from 18 to 70: tunnel, snow, grassland differ in key).
  - **Gate met** (`AutoSheetTests`, in-sample: the five constants are medians of the same 17
    edits): exposure error **0.24 EV** vs 0.45 for the owner's average push and 0.66 opened;
    Highlights 12, Shadows 11 (from 24 and 23).
  - **Known miss**: DSCF0765 (beach, low sun on the faces), −1.51 vs the owner's −0.11: skin
    in sun should be a ceiling, not a target. Needs the scene's light (MobileCLIP) and the
    face's (blueness): the cautious rule under "Light classification".
  - **Speed** (Mac, after the Dec 1 cleanup): ~1.4 s per photo without faces, 2–3 s with,
    9.8 s for the beach's nine faces. The decode and the 512 px trial copy are held as bitmaps
    (the shared context caches nothing, so every trial was decoding the RAW again), the analysis
    and face models run side by side, and regula falsi takes a handful of trials where
    bisection took eleven. What's left is mostly the decode, the analysis and the face models
    (per face). `solve(faces:)` takes the Masks tool's faces when it has found them. Not yet
    timed on the phone: A2's first check.
  - White balance is kept as the edit has it until A4 (the sheets' temperature error of 0 is
    that, not a result).
- **A1b. Subject meter — Dec 1** (replaces "lightest face to 79", which pushed darker skin up
  to 79 and pulled frames down for window-lit faces). Exposure = undo the camera's exposure
  compensation (EXIF; the owner shoots −2/3 to protect highlights: a capture choice, not a look),
  then a correction from Vision's subject on a 96-cell grid of the linear decode (stops from
  mid-grey, compensation undone): **+0.711 − 0.170 × its mean − 0.405 × its own bright end**
  (95th percentile of its cells' brightest pixels, **held at or under +3**: the top of the fitted
  range); the centre without a subject. Refitted on 23 edits with the guard: 0.38 EV
  leave-one-out. The guard came from DSCF3099 (forest and river, overcast, no subject): sky and
  specks through the trees read +3.7, past anything fitted, and the correction extrapolated to
  −0.79 (owner +0.55; −0.46 with the guard). No-subject photos are the weak spot (7 of 23:
  every rule tried, constant, mean only, sky removed, other percentiles, landed within noise):
  needs ~10 more landscape edits (under trees, mist, overcast) before a rule of their own. Then the
  lightest face's skin is **capped** at 79 (never pushed up to it: complexion-safe).
  Lowered to **75** on Dec 6 (owner: Auto comes in too bright). On the edits (`AutoSheetTests`):
  exposure error 0.30 EV at 75, 0.29 at 79; highlights 10.5 / 10.4, shadows 9.3 / 9.0.
  Sun's and beach's +10 moved off this cap onto Skin's Highlights' target (owner, Dec 6: the
  light's allowance is for highlights, not the faces' exposure): the target is 80 + the light's
  raise + half the mixed-complexion raise, at most 90. Exposure error on the edits unchanged
  (0.30 EV; highlights 10.5, shadows 9.3); DSCF0659 +0.62 → +0.37 EV, DSCF1700 (no edit) −0.06 →
  −0.53.
  - Found by testing (`MeterDataTests`, offline): a full re-meter to one target, any weighting
    (average, centre, subject ×3/9/30, faces, sky down), did worse than +0.5 EV on every photo
    (0.79–1.02 vs 0.48): the X-T1's own 256-zone matrix meter already set the exposure, and the
    owner corrects it, so Auto predicts the correction. The subject's own bright end beat the
    frame's (sky, lamps); weighting the surround in, or a backlight term, didn't help.
  - How much compensation to undo can't be learnt from one person (they dial −2/3 in sun, 0
    indoors): undoing it all is the design choice. The +0.825 is the owner's taste (about 3/4
    stop over the camera's meter) and needs other people's edits before it's general.
  - Error on 22 edits: 0.35 EV leave-one-out, 0.28 without the two faces in strong light (beach,
    train window), which the cap pulls down until sun/window light on faces is detected. Was
    0.36 in-sample with the face rule, whose new-photo misses were the darker-skinned faces
    (DSCF3657 +2.49 vs +0.94; now +1.32).
  - Eye whites as the meter were tried first: found on 3 of 27 faces (small faces, people
    looking down), unusable.
- **A1c. Highlights and Shadows from the subject's dark end — Dec 1.** Measured in stops on
  the linear decode (not display brightness, where the stock's curve hid it), the owner's
  Highlights and Shadows move together and track how dark the subject's shadows sit (5th
  percentile of its cells, the whole frame without a subject; correlation ±0.65) and the scene's
  range (±0.53). Highlights = −0.032 + 0.063 × dark end, Shadows = +0.041 − 0.058 × dark end
  (dark end at Auto's exposure; −1.5 → −0.13 / +0.13, −4 → −0.28 / +0.27, −8.6 → −0.57 / +0.54).
  Leave-one-out: Highlights 10.1, Shadows 9.5 (slider ×100) vs 12.9 and 11.7 for the constant
  style; in-sample 8.6 / 9.1. A second measurement added nothing. Bad light is the real test:
  the line may need the fuller "scene range vs the stock's latitude" calculation there.
- **A2. The button — done Dec 1** (1–2 s on the phone): Auto in the Light tool's header; one undo step; re-solve on re-tap. Early,
  so every later milestone is judged on the phone. Gate: owner use.
- **A3. Locality follows strength — done Dec 1** (edit version 12). Shadows · Local and
  Highlights · Local are computed from their slider (`FilmTuning.shadowsLocal(for:)`): the
  default (20 % / 40 %) up to a push of 0.15, then +0.8 (Shadows) or +0.5 (Highlights) per
  unit of slider, capped at 80 %. Fitted to the owner's hand-set shares: Shadows lie on one
  line (rms 0.03); Highlights follow their recent edits (DSCF3099 48 % vs their 50 %, the beach
  56 % vs 55 %; early edits left it at 40 % even at −0.56). The sliders are gone from the Light
  tool; new edits don't store a share. Edits from version 11 and earlier keep theirs (the
  defaults when absent) and render as before; version 11 apps leave version 12 edits alone.
  Owner to tune the slopes on the phone.
- **A8. Scene rules** ("Scene rules", above): light and content offsets, weighted by the
  classifier's confidence, each tested against the owner's edits; MobileCLIP in the app; sun on
  faces. In progress: the rules are in `AutoTuning.sceneRules` and tested (most are zero, see
  "Results of step 3" and "of step 4"); the classifier feeds them on the phone. Gate: each kept rule lowers the error on the owner's edits; owner review on
  the phone.
- **A4. Colour** (revised Dec 1, "White balance" above): Vibrance stays +6. White balance from
  the camera's: the skin's edge to ~127° on portraits, a per-light lean (shade, golden, dusk,
  sun), indoor corrected 70 % of the way (some tungsten kept), golden/dusk/fire keep their warmth; classical estimators only as a
  safety net for presets. Gate: on the owner's portraits, skin edge within a few degrees of
  theirs; temperature error (mireds) below as-shot's 10.7 on all 33; frames shot on a preset.
- **A5. Regions and faces — first pass Dec 1** (`AutoRegions.swift`, `RegionTests`). Auto finds
  the editor's masks (`EditMasks`, alongside its own solve; the Masks tool then reuses them) and
  sets the owner's recipe (medians of 31 edits) where the masks say it belongs. Which regions
  follow where the owner used them, which the masks predict almost exactly:
  - **Faces** (Face Enhance skin 0.30 and blemishes 0.30 (owner's pick, Dec 17; skin was 0.21), eyes 0.30, teeth 0.38, lips 0.06, hair 0.30 (owner's pick, Dec 2); Skin warmth +0.08,
    saturation +0.04): on all 20 photos with faces found, none without. Face size (0.06–0.25 of
    the width) made no difference, so no scaling.
  - **Background** −0.13 EV, Clarity −0.07 with faces: the owner's newer portraits (7). The
    older ones (11) lifted the subject instead (+0.09 EV, Clarity +0.05, Contrast +0.03); that
    choice is most of the error left. Without faces, the subject is lifted (small, distant
    people: 3 of 4).
  - **Sky** and **mountains** (Dehaze +0.08) only without faces (never touched in a portrait)
    and when they fill enough: sky ≥ 10 % (9 of 10), mountains ≥ 20 % (4 of 5).
  - **Sky by its colour and haze** (owner, Dec 2: "warm sky gets warmer, blue gets bluer;
    contrast up and hazy gets dehaze"), measured in Auto's own picture once the masks are in
    (`Scene.colour`; the masks' fixed decode is darker and read DSCF0934's washed sky as deep
    blue). Contrast +0.15 and Saturation +0.10 always. Warmth 0.005 per unit of L*a*b* along
    orange–blue beyond ±8, held to ±0.12 (dusk sky +0.11, owner +0.13; clear blue −0.06 to
    −0.10; grey 0). Dehaze +0.03 on a clear or grey sky up to +0.14 on a pale, washed blue
    (chroma 28 → 12; DSCF0934 and DSCF0240 +0.14, the owner's most was +0.14 on 0934). Error
    unchanged (41.7): the owner rarely moved sky warmth, so bluer blues are the owner's new
    call, not their edits'.
  - Gate: region error (each slider ×100, summed per photo) **91 → 41** on 33 edits.
  - **Washed-out sky** (owner, Dec 2: "a little exposure drop"): exposure down to −0.30 × haze
    × brightness (L* 85 → 95) in Auto's picture. DSCF0934 (L* 93, haze 1) −0.24 (owner −0.52),
    DSCF0240 −0.06, the rest 0. Region error 41.7 → 41.2.
  - **Landscapes pop a little more** (owner, Dec 2): with no faces and sky ≥ 10 %, overall
    Dehaze +0.08 (the owner added it on 6 of their 10, +0.04 to +0.29) and Saturation +0.05
    (the owner's ask; their edits used Vibrance). The gate now counts global Dehaze and
    Saturation too: 95.0 → 46.3. The edit's own Dehaze and Saturation are kept.
  - A face cut off at the frame's edge (one the exposure solve doesn't count) still gets Face
    Enhance but doesn't make the photo a portrait (DSCF4431: subject lifted, as the owner did):
    46.3 → 45.3.
  - **Detail** (owner's recipe, Dec 2; Texture/Clarity/Sharpening ×100). Portrait: whole
    frame 0/0/0, subject 6/3/6 (stopping at skin, left to Face Enhance; was 8, which showed
    forehead pores at 100 %), background −8/−6/0 (with its −0.13 EV). Not a portrait:
    whole frame 8/2/0 (where the edit has none of its own). Every photo, each region found, as
    offsets on the whole frame's: sky −25/3/−5 (the sky now shows Clarity; negative Texture evens out its colour mottling too), mountains 0/2/5,
    greenery 3/0/0 (review: sky −5 netted +3 under a landscape's +8; Sharpening on greenery
    went crunchy on Apple's RAW sharpening); mild guesses for the rest: ground 3/2/3, buildings 3/3/5, walls −3/0/0,
    flowers 3/0/3, water 0/0/3, vehicles 0/2/5, animals 5/2/5. Hair 30 on faces. Only through
    sliders each region shows (`testDetailOnlyThroughShownSliders`). `RegionTests` no longer
    judges detail against the owner's earlier edits (the recipe is theirs now): 38.4 per photo,
    setting nothing 90.0, on the values it still judges.
  - **Fewer region masks (Dec 9, owner).** Ground, water, animals and walls dropped from the
    detail recipe: still found, but Auto adds no mask for them. Greenery's Texture went too; it
    only takes back the whole frame's Sharpening (twigs stay unsharpened), so a portrait or a
    photo with a person as Subject, with no whole-frame Sharpening, gets no greenery mask.
  - **Land sharpened (Dec 9).** The owner's own landscapes (9 of the 50 exported Neutral edits)
    sharpen everything but the sky with an inverted Sky layer: Sharpening +6 to +14 (median
    +8), Texture +5 to +11 (median +9), the whole frame left at 0; a few mountains more (net
    Sharpening +9 to +16, Clarity to +12). None on the photos whose Subject is a person
    (DSCF0203, DSCF0934: a small person in a landscape). Auto now: whole frame 8/2/8 when the
    Subject isn't a person, the sky's and greenery's Sharpening net of it (sky −5, greenery 0,
    as before). The Subject is a person when 25 % of it is in the Person mask: on the 33
    sample edits, Subjects with people run 72–100 %.
  - Not yet: the rest of the recipe judged on the corrected picture (only the sky is); greenery,
    ground, buildings (one or two edits each).
- **A6. Straighten**: horizon detection. Gate: the owner's four straightened frames within
  0.5°, and no change on the rest.
- **A7. Stock urge and retune — first pass Dec 2, awaiting owner review.** The A1 solver across
  every stock × sample measures the correction each stock makes you want (Highlights and
  Shadows needed to bring its ends back to Neutral's); retune the stocks where it's large
  (mid-tone punch kept, toe and shoulder nearer Neutral's), and decide whether Neutral itself
  carries Auto's +6 vibrance (no: below). Gate revised by the owner (Dec 2): stocks keep their character,
  some softer and some harder than Neutral (which is purposely balanced); a residual urge of
  about ±20 is fine, the old crush was not.
  - `StockUrgeTests` (`tools/auto-tests.sh StockUrgeTests`, 41 photos, ~100 s): Auto on
    Neutral, then per stock the Highlights and Shadows (×100, on top of Auto's) that bring the
    mean luma of Neutral's bright band (90th–97th percentile) and dark band (3rd–13th) back;
    in from clipped white and protected black, where the sliders act. Also the mid-tones'
    luma shift and punch (the 35th–45th to 55th–65th percentile spread vs Neutral's). `build/auto-data/stock-urge.json`.
    The sliders are gentle (a full Shadows moves its band ~10 L, Highlights ~15), so ±10 is
    1–1.5 L at the ends.
  - Before: the films crushed shadows (Shadows urge +50 to +75 on the slides, Ektar, Superia,
    C200; +30 to +40 on Gold, Pro 400H; Portras +4 to +14) and slides ran hot highlights
    (−17 to −29).
  - Retune: `ends` (`tools/film-stocks/filmstocks/ends.py`), a tone curve on the light before
    the film (as pre-flashing film lifts its shadows): light lands higher on the film's curve,
    so the film renders it with its own colour at that brightness. A first try moved the
    film's output instead and carried the toe's channel split up into view (Kodachrome's red
    shadows; owner). The toe blends in from 1 to 3 stops below mid-grey, set per stock so it
    still wants about +10 Shadows; Velvia also gets its shoulder. After (median urge H / S):
    C200 −11 / +14, Ektachrome −1 / +13, Ektar −20 / +10, Gold −2 / +9, Kodachrome −16 / +32,
    Portra 160 +9 / +11, Portra 400 +6 / +10, Portra 800 +20 / +4, Pro 400H −3 / +9,
    Provia −25 / +10, Superia −12 / +14, UltraMax −2 / +10, Velvia −30 / +46 (from −29 / +74;
    more toe and its table misses deep saturated colours). Punch kept: 1.03–1.23 of
    Neutral's. Exposure offsets re-measured for Ektachrome, Ektar, Superia, Velvia.
  - Classic left as it is (H +57 / S −18: softer by design).
  - Kodachrome (owner): lab saturation 0.5 → 0.3 and its greys' red-magenta tint balanced out
    (lab lean; K64 had strong reds in red subjects, not a red tint); deeper blacks than the
    rest (its reputation): toe 0.7 at this stage.
  - **Defaults (owner, Dec 2): the default isn't the base, it's a tasteful default.** New
    edits (and Reset, Before, unedited saves) open on **Classic at 70 % Intensity**
    (`StockLibrary.defaultID`, `defaultAmount`; Intensity is kept when the stock is changed, so
    every stock is first seen at 70 %). **Neutral is the base** Intensity and imported tables
    fade toward, what an edit saved without a stock means, and what Auto solves on. Auto's +6
    Vibrance dropped (above). **Half the contrast back**: every `ends` setting halved (each
    toe's light move is half what it was); Ektachrome's offset 0.89 → 1.00; Velvia baked at 56³
    (its steep toe needs the finer table at this lift).
  - Urge now (median H / S at 100 % → at 70 %): C200 −16 / +41 → −5 / +32, Ektachrome
    −14 / +35 → −5 / +30, Ektar −19 / +61 → −10 / +43, Gold −1 / +29 → +3 / +26, Kodachrome
    −25 / +61 → −12 / +49, Portra 160 +9 / +11 → +8 / +7, Portra 400 +7 / +13 → +7 / +8,
    Portra 800 +20 / +5 → +17 / +6, Pro 400H −4 / +24 → +3 / +22, Provia −25 / +31 → −14 / +28,
    Superia −19 / +49 → −8 / +40, UltraMax −2 / +21 → +4 / +20, Velvia −34 / +68 → −19 / +54,
    Classic +58 / −18 → +36 / −12. The 70 % mix softens the urge by less than 30 %.
  - Open: the owner's review on the phone (`build/stock-defaults.html`: Neutral, original,
    full lift, half lift at 70 %); the other slides' saturation since their shadows opened;
    Auto's ground truth (the developer export takes only Neutral edits, and new edits open on
    Classic).
- **Colour tools (tabled, owner, Dec 1)**: the editor lacks controls the owner missed while
  editing: reds came in too saturated with nothing to pull them back. Wanted, as editor tools
  first (Auto can set them later): **per-hue saturation/hue/luminance** (HSL: reds and oranges
  down without touching the rest); **split toning / colour grading** (warmth in the highlights,
  e.g. lamplight, with neutral shadows: tungsten mood without a cast on skin and whites); a
  **hue-selective neutralise** (greys and whites neutral, the amber glow kept). Until then
  indoor mood is the 70 % white balance, and with A5's masks "clean people, warm room"
  (Background warmth) goes on the sheet beside it for the owner to pick.
- **Later**: Auto on open and for unedited saves (if it's good enough); context deciding the
  recipe (portrait, landscape, interior); a learned WB estimator.

## Ground truth

17 Neutral edits in `samples/edits/` (Dec 1); more to come from the same export. Edits from
before the film engine, and unedited ones, don't count (`AutoReference`): ten such exports
are kept aside in `samples/edits-excluded/`.
