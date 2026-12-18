# Person split spike

Per-person Portrait adjustments need a person mask for each face. Today there is one person mask
for everyone (`PeopleMask`) and one mask per face part across all faces (`FaceParts`). This spike
splits the person mask between the faces, on group photos, to choose how the app should do it
before it's built in Swift. The plan it feeds is `docs/PER-PERSON-PLAN.md`.

Nothing in the apps uses it. Linux has no Vision, so open models stand in for Apple's (listed in
`prototype.py`'s docstring). The split itself, the part the app would own, is the same code
either way. Results on the stand-ins are a guide to the method, not to Vision's quality.

## What works (variant D)

Every person pixel goes to the **seed** it's nearest by a **geodesic path**: inside the people,
paying for crossing the picture's edges (Lab gradient), measured in that person's face widths,
and penalised well above a face. The seeds decide almost everything:

1. **Face outlines** alone (variant A) aren't enough. Where people touch, a body goes to whichever
   face is nearest, so shoulders and chests swap between neighbours in matching clothes
   (five-selfie, lima-selfie), and anyone whose face isn't found is given to a neighbour: the
   photographer facing away in tokyo-students, three of the four dancers in dancing, the man in
   navy in pride-friends.
2. **Skeletons** (variant B: Vision's body pose) add each person's limbs to their face's seed,
   matched by the skeleton's nose, eyes and ears falling inside the face. A skeleton with no face
   is a **faceless person**: their body belongs to no face, so only All adjusts it (the owner's
   choice). This fixes the dancers and the photographer. A pixel two skeletons claim (an arm
   across a chest) belongs to neither seed, so the geodesic decides it.
3. **Instance masks** (variant C: Vision's person instance mask, at most four people) clean up
   bodies in matching clothes, where the picture has no edge between people. An instance holding
   one seed gives its pixels to that seed; an instance holding no seed is another faceless
   person (event-candid: an out-of-focus man cut by the frame's edge, whose face and skeleton
   weren't found, was otherwise merged with the man beside him).
4. **Instances on crops** (variant D): Vision stops at four people, so the instance pass runs again
   on a crop round each face the whole frame's four don't hold, the crop `segmentEveryone`
   already uses. This mattered on hackathon-team (5 people): a patch of one woman's hair on her
   neighbour's chest went away.

The weights are a softmax of the distances (τ = 0.12 face widths), brought up from the 400 px grid
to the decode with a guided filter (Core Image has `CIGuidedFilter`) and multiplied by the person
mask, so a person's outline is the person mask's own.

## What doesn't (yet)

- **Pose mistakes carry through.** In pride-friends the pose model joined the man in navy's torso
  to the head of the man behind him (whose face is found), so the navy man's body goes to that
  face. Vision's pose may do better or worse; the plan has a per-person check (the overlay) and
  leaves a correction tool for later.
- **Arms reaching across** another person can go to the person behind (army-selfie: the woman's
  selfie arm to the man behind her) when the skeleton's wrist is missed.
- **Small faces.** In graduation every face is about 8 px at the decode, under `FaceParts`' 20 px
  minimum, so nobody gets a square: everyone is All only, which is right. In tokyo-students 41
  faces are found and 24 kept (`FaceParts.maxFaces`). The other 17 people are faceless, not
  merged into a neighbour, because their skeletons and crop instances seed them.
- **The stand-in person mask** (MediaPipe's selfie model) is coarser than Vision's and leaks onto
  backgrounds (army-selfie's netting, tokyo-students' paving). That's the stand-in's, not the
  split's.

## Measurements

Per photo (1500 px decode, CPU, NumPy): faces, skeletons and instances found, and for each
variant the share of the person mask going to faceless people and the split's time. "Sure", the
share of people pixels given ≥ 80 % to one face, is in `out/summary.json` but isn't accuracy: A
scores highest because it confidently gives every pixel to some face, often the wrong one. Judge
by the pictures.

| Photo | Faces | Skeletons | Instances | Faceless (B / D) | Split, D |
|---|---|---|---|---|---|
| five-selfie | 5 | 5 | 5 | 0 % / 0 % | 0.4 s |
| pride-friends | 6 | 13 | 12 | 46 % / 46 % | 0.9 s |
| army-selfie | 4 | 4 | 7 | 0 % / 0 % | 0.3 s |
| lima-selfie | 5 | 4 | 4 | 0 % / 0 % | 0.5 s |
| dancing | 1 | 4 | 4 | 44 % / 70 % | 0.3 s |
| hackathon-team | 5 | 5 | 5 | 0 % / 0 % | 0.5 s |
| graduation | 0 | 2 | 8 | 76 % / 76 % | 0.2 s |
| tokyo-students | 24 of 41 | 25 | 19 | 17 % / 17 % | 2.5 s |
| event-candid | 2 | 5 | 5 | 10 % / 54 % | 0.4 s |

The split's time is scikit-image's Dijkstra, once per seed on the 400 px grid, plus the guided
filter per face at full size. In Swift on the grid it should be well under the models' own cost:
one pose pass (it can share the person segmentation's request handler), one instance pass, and
one more per face the first four instances don't hold.

## Running

```sh
python3 -m venv .venv && .venv/bin/pip install -r requirements.txt
mkdir -p .cache && cd .cache
curl -LO https://storage.googleapis.com/mediapipe-models/face_landmarker/face_landmarker/float16/1/face_landmarker.task
curl -LO https://storage.googleapis.com/mediapipe-models/image_segmenter/selfie_multiclass_256x256/float32/latest/selfie_multiclass_256x256.tflite
curl -L -o yunet.onnx https://huggingface.co/opencv/face_detection_yunet/resolve/main/face_detection_yunet_2023mar.onnx
curl -L -o yolov8s-pose.onnx https://huggingface.co/Xenova/yolov8s-pose/resolve/main/onnx/model.onnx
curl -L -o yolov8m-seg.onnx https://huggingface.co/Kalray/yolov8m-seg/resolve/main/yolov8m-seg.optimized.onnx
cd .. && .venv/bin/python fetch.py && .venv/bin/python prototype.py   # or: prototype.py dancing.jpg
```

On Linux, MediaPipe needs `libegl1`. The YOLO models are Ultralytics' (AGPL-3.0), used here only
as local stand-ins; nothing from them ships. Writes `out/index.html` (pictures embedded) and each
variant's split and alternating-stops picture as JPEGs. The photos are from Wikimedia Commons;
their files and licences are in `samples.json` and on the page. `sheet.py` puts a few of `out/`'s
pictures side by side.
