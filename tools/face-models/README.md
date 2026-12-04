# Face models

Core ML conversions of MediaPipe models, for the editor's face parts (`FaceParts`):

| Model in the kit | From | Size | What it gives |
|---|---|---|---|
| `FaceLandmarks.mlpackage` | Face Landmarker, `face_landmarks_detector.tflite` (Face Mesh V2) | 2.9 MB | 478 points per face: outline, eyes, iris, brows, lips |
| `FaceBlendshapes.mlpackage` | Face Landmarker, `face_blendshapes.tflite` | 1.0 MB | 52 expression scores (blinks, smile, gaze), for best-shot ranking |
| `HairSegmenter.mlpackage` | Hair Segmenter, `hair_segmenter.tflite` | 1.1 MB | hair probability round a head |
| `FaceAccessories.mlpackage` | Selfie Multiclass Segmenter, `selfie_multiclass_256x256.tflite` | 8.1 MB | its "others" class round a face: glasses, hats, a mug or microphone at the mouth |

**License:** the MediaPipe models are released under the Apache License 2.0 (their model cards:
"Model Card MediaPipe Face Mesh V2", "Model Card - Hair Segmentation", "Model Card - Multiclass
Segmentation", in Google's `mediapipe-assets` storage). Keep this notice with the app's acknowledgements.

MediaPipe's face *detector* isn't converted: Vision finds faces (including small faces in groups,
which MediaPipe's short-range detector misses), and the landmark model runs on Vision's crops.

## Converting

```sh
python3.12 -m venv .venv && .venv/bin/pip install -r requirements.txt
.venv/bin/python convert.py --check crop1.png,crop2.png
```

Downloads the models into `.cache/`, writes the four `.mlpackage`s into the kit's Resources and
regenerates `Editor/FaceMeshTopology.swift`. `--check` compares each converted model with the
original on face crops (a face filling ~60 % of the crop): landmarks should agree within ~0.1 px
of 256, hair and accessories on all but ~0.1–0.4 % of pixels (Dec 4: accessories 0.01–0.2 %, also checked on the middle half of each crop, the app's framing).

- The accessories model takes −1…1 (the image input's scale and bias) and gives logits; the
  wrapper keeps the softmax of class 5 ("others"), so the Core ML model has one output.
- Landmarks, blendshapes and accessories go TFLite → ONNX (tf2onnx) → PyTorch (onnx2torch) → Core ML.
- The hair model uses MediaPipe's own pooling-with-indices and unpooling ops, which no converter
  handles, so `rebuild_hair.py` rebuilds it in PyTorch from the `.tflite` file's weights and layer
  options (unpooling becomes: put each value back where the pre-pool tensor held its block's max).
