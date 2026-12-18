# Skin smoothing prototype

Today's Smooth Skin (`EditRenderer.smoothSkin`) against a version that leaves the face's shading
alone, on sample portraits. Nothing in the apps uses the new version yet: this is for judging by
eye before it's built in Swift.

## The idea

Today's Smooth Skin cuts any light or dark departure between pores (0.8 % of the face's width)
and 3.5 % of it, beyond 0.05 stops. The shading round a nose, under a cheekbone or along a smile
line sits at those sizes too, and stands out by more than 0.2 stops, so it gets the most cut:
the face flattens.

The proposed version:

1. **Works on colour, not light.** In stops, a skin pixel is about
   shading·(1,1,1) + melanin·M + haemoglobin·Hb. Shading is the same in every channel, so it
   drops out of the channels' departure from their mean. In that plane, haemoglobin (redness) and
   melanin (freckles, moles, tan) are two fixed directions, from the pigments' absorption in red,
   green and blue (`HB_OD`, `MEL_OD`; starting values, after Tsumura et al. 2003, "Image-based
   skin color and texture analysis/synthesis by extracting hemoglobin and melanin information in
   the skin"). Only haemoglobin is evened, toward the skin's own average round it (6 % of the
   face's width), and only at sizes above pores. The channels' mean, light and shading, is not
   touched.
2. **Heals blemishes, whatever their shape.** Patches clearly redder than the skin round them
   are filled in from the clean skin round them, with only pore-sized texture put back (a
   spot's head is coarser, so it stays out). A patch counts when it is:
   - redder than the skin round it (2 % of the face's width) by 0.1, and at its strongest by 5
     times that face's own spread of redness (so a blotchy face isn't healed all over);
   - small: 0.5 % to 5 % of the face's width at its longest, and not long and thin (a red
     crease). Acne marks are often oval, lumpy or merged, so roundness isn't asked for;
   - redder than it is browner (moles, freckles and stubble are melanin);
   - not much darker (0.75 stops) than the skin round it (hair, holes);
   - lit (above ~2 % grey, where colour is mostly noise), not across the light's own edges, not
     near the skin mask's edge, and not on the nose tip and wings.

   (A first version asked for round spots, by the Hessian's curvature. It missed most acne
   marks, which aren't round, and the light it was meant to protect barely shows in redness.)

Masks follow the app's: MediaPipe Face Landmarker (the Face Mesh the app converts) for the face
oval less eyes, brows and lips (carried up a quarter of the face's height to the hairline, as the
app widens skin to the head), and the selfie multiclass segmenter's "others" and hair classes
(the app's `FaceAccessories`, `sureAccessory`, `sureHair`) to take out glasses and hair. Close-ups
with no face found fall back to a colour skin mask.

## Dark and noisy pictures (`dark_test.py`, Dec 18)

The four everyday portraits darkened by 1–4 stops, clean and with simulated sensor noise, against
the same variant at normal exposure. Share of the blemishes still found / new false heals, mean of
the four:

| | Absolute constants (first version) | Relative to the bright skin | + noise gate (default) |
|---|---|---|---|
| Clean −2 / −4 | 92 % / 2 %, 53 % / 1 % | 100 % / 0 %, 100 % / 0 % | 100 % / 0 %, 100 % / 0 % |
| Base ISO −2 / −4 | 85 % / 4 %, 41 % / 1 % | 88 % / 2 %, 68 % / 11 % | 85 % / 2 %, 65 % / 6 % |
| High ISO −2 / −4 | 46 % / 5 %, 22 % / 11 % | 47 % / 15 %, 20 % / 44 % | 27 % / 7 %, 7 % / 3 % |

- The log toe and the dark floor have to be relative to the face's brightness, and both of them:
  then darkness alone changes nothing. Relative to the face's median fails on a face half in
  shadow (false heals up to 274 % at base ISO −2); its bright skin (85th percentile) holds.
- Noise is the larger problem and no brightness floor answers it. The noise gate (a patch must
  stand out by 4 times the local noise of redness) keeps false heals low at high ISO by finding
  fewer blemishes. Missing is the safer failure. Finding them in noisy pictures needs detection
  on denoised colour, not tried here.
- Neither change touches a clean picture at normal exposure: 94–98 % the same heal as before.

## Caveats

- "Today" is a NumPy port. Core Image's `CIEdgePreserveUpsampleFilter` is approximated by a
  joint bilateral upsample with the same sigmas, so it isn't pixel-identical, and its speckling
  on dark or freckled skin may be the port's rather than the app's. Check against the Mac before
  drawing conclusions from those details.
- The pigment directions are fixed, not fitted per face, and the thresholds are first guesses
  from seven photos.

## Running

```sh
python3 -m venv .venv && .venv/bin/pip install -r requirements.txt
mkdir -p .cache samples
curl -L -o .cache/face_landmarker.task https://storage.googleapis.com/mediapipe-models/face_landmarker/face_landmarker/float16/1/face_landmarker.task
curl -L -o .cache/selfie_multiclass_256x256.tflite https://storage.googleapis.com/mediapipe-models/image_segmenter/selfie_multiclass_256x256/float32/latest/selfie_multiclass_256x256.tflite
# Samples: each of samples.json's `commons` files, saved under its `file` name, e.g.
curl -L -o samples/redhead.jpg "https://commons.wikimedia.org/wiki/Special:FilePath/Woman_redhead_natural_portrait_1.jpg?width=1600"
.venv/bin/python prototype.py
```

On Linux, MediaPipe needs `libegl1`. Writes `out/index.html` (pictures embedded) and each crop
as a JPEG. The sample photos are from Wikimedia Commons; their authors and licences are in
`samples.json` and on the page.
