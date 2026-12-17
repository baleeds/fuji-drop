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
2. **Heals blemishes by shape.** Small round red bumps (haemoglobin maxima, 0.4–2 % of the
   face's width, both Hessian eigenvalues alike) are filled in from the clean skin round them,
   with fine texture put back. A spot is skipped when it is:
   - long rather than round (creases, a shadow's edge);
   - browner than it is redder (freckles, moles, stubble);
   - much darker than the skin round it (0.75 stops: hair, holes);
   - in deep shadow (below ~2 % grey, where colour is mostly noise), or where the light itself
     changes by half a stop across it (a shadow's edge, a patch of light);
   - near the skin mask's edge, or on the nose tip and wings (round, red, and the face's own).

Masks follow the app's: MediaPipe Face Landmarker (the Face Mesh the app converts) for the face
oval less eyes, brows and lips (carried up a quarter of the face's height to the hairline, as the
app widens skin to the head), and the selfie multiclass segmenter's "others" and hair classes
(the app's `FaceAccessories`, `sureAccessory`, `sureHair`) to take out glasses and hair. Close-ups
with no face found fall back to a colour skin mask.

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
