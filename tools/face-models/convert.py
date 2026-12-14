"""Converts MediaPipe's face landmarker, hair segmenter and selfie multiclass segmenter (Apache 2.0)
to Core ML for LightsmithKit.

    python3.12 -m venv .venv && .venv/bin/pip install -r requirements.txt
    .venv/bin/python convert.py [--check face1.png,face2.png,…]

Writes FaceLandmarks, FaceBlendshapes, HairSegmenter and FaceAccessories .mlpackage into the kit's
Resources, and FaceMeshTopology.swift (which of the 478 points outline the eyes, lips, brows and
face) into Editor/. With --check, compares each converted model with the original on those face
crops.

- Face landmarks and blendshapes: TFLite → ONNX (tf2onnx) → PyTorch (onnx2torch) → Core ML.
- Accessories: the selfie multiclass segmenter (standard ops) by the same path as landmarks; only
  its "others" class (glasses, hats, things held at the face) is kept.
- Hair: MediaPipe's custom pooling ops don't convert, so `rebuild_hair.py` rebuilds the network
  in PyTorch from the .tflite file's own weights and layer options.
- MediaPipe's face detector isn't used: Vision finds faces (it finds small faces in groups,
  which MediaPipe's short-range detector misses).
"""
import argparse, io, os, sys, urllib.request, zipfile
import numpy as np, onnx, torch, coremltools as ct, tf2onnx  # noqa: F401
from onnx2torch import convert

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
KIT = os.path.join(HERE, "../../Packages/LightsmithKit/Sources/LightsmithKit")
CACHE = os.path.join(HERE, ".cache")
FACE_URL = "https://storage.googleapis.com/mediapipe-models/face_landmarker/face_landmarker/float16/latest/face_landmarker.task"
HAIR_URL = "https://storage.googleapis.com/mediapipe-models/image_segmenter/hair_segmenter/float32/latest/hair_segmenter.tflite"
ACCESSORIES_URL = "https://storage.googleapis.com/mediapipe-models/image_segmenter/selfie_multiclass_256x256/float32/latest/selfie_multiclass_256x256.tflite"
LICENSE = "MediaPipe (Google), Apache License 2.0"
BLENDSHAPES_GRAPH = "https://raw.githubusercontent.com/google-ai-edge/mediapipe/master/mediapipe/tasks/cc/vision/face_landmarker/face_blendshapes_graph.cc"


def fetch(url, name):
    os.makedirs(CACHE, exist_ok=True)
    path = os.path.join(CACHE, name)
    if not os.path.exists(path):
        urllib.request.urlretrieve(url, path)
    return path


def to_onnx(tflite_path):
    out = tflite_path.replace(".tflite", ".onnx")
    if not os.path.exists(out):
        os.system(f'"{sys.executable}" -m tf2onnx.convert --tflite "{tflite_path}" --output "{out}" --opset 17 > /dev/null 2>&1')
    m = onnx.load(out)
    for v in list(m.graph.input) + list(m.graph.output):
        if v.type.tensor_type.shape.dim and not v.type.tensor_type.shape.dim[0].dim_value:
            v.type.tensor_type.shape.dim[0].dim_value = 1
    return convert(m).eval()


def save(ml, name, description):
    ml.short_description = description
    ml.license = LICENSE
    ml.author = "Converted from MediaPipe by tools/face-models/convert.py"
    path = os.path.join(KIT, "Resources", f"{name}.mlpackage")
    ml.save(path)
    print("wrote", os.path.relpath(path, HERE))
    return ml


class Landmarks(torch.nn.Module):
    """RGB image (Core ML image input, 0…1) → 478×3 points in the 256-px crop, face score (logit)."""
    def __init__(s, n): super().__init__(); s.n = n
    def forward(s, x):
        out = s.n(x.permute(0, 2, 3, 1))
        return out[0].reshape(1, 478, 3), out[1].reshape(1, 1)


class Hair(torch.nn.Module):
    """RGB image (0…1) → hair probability, 512×512. The 4th input channel (last frame's mask, for
    video) is 0 for a still."""
    def __init__(s):
        super().__init__()
        from rebuild_hair import Hair as Rebuilt
        s.n = Rebuilt()
    def forward(s, x):
        z = s.n(torch.cat([x, torch.zeros_like(x[:, :1])], 1))
        return torch.softmax(z, 1)[:, 1:2]


class Accessories(torch.nn.Module):
    """RGB image (Core ML image input, −1…1) → the "others" probability (class 5 of background,
    hair, body skin, face skin, clothes, others), 256×256. The model gives logits."""
    def __init__(s, n): super().__init__(); s.n = n
    def forward(s, x):
        y = s.n(x.permute(0, 2, 3, 1))
        return torch.softmax(y, -1)[..., 5:6].permute(0, 3, 1, 2)


def topology():
    """The point indices of each outline, as Swift arrays (rings ordered round the outline)."""
    from mediapipe.tasks.python.vision import FaceLandmarksConnections as C

    def chains(conns):
        adj = {}
        for c in conns:
            adj.setdefault(c.start, []).append(c.end)
            adj.setdefault(c.end, []).append(c.start)
        seen, out = set(), []
        for s in adj:
            if s in seen:
                continue
            comp, stack = set(), [s]
            while stack:
                n = stack.pop()
                if n not in comp:
                    comp.add(n); stack += adj[n]
            start = next((n for n in comp if len(adj[n]) == 1), min(comp))
            chain, prev, cur = [start], None, start
            while True:
                nxt = [n for n in adj[cur] if n != prev and n not in chain]
                if not nxt:
                    break
                prev, cur = cur, nxt[0]
                chain.append(cur)
            seen |= comp
            out.append(chain)
        return out

    def points(conns): return sorted({c.start for c in conns} | {c.end for c in conns})
    # Outer lip ring holds the mouth corners 61 and 291; the upper brow lines hold 70 and 300.
    lips = chains(C.FACE_LANDMARKS_LIPS)
    entries = {
        "faceOval": max(chains(C.FACE_LANDMARKS_FACE_OVAL), key=len),
        "lipsOuter": next(c for c in lips if 61 in c), "lipsInner": next(c for c in lips if 61 not in c),
        "leftEye": max(chains(C.FACE_LANDMARKS_LEFT_EYE), key=len),
        "rightEye": max(chains(C.FACE_LANDMARKS_RIGHT_EYE), key=len),
        "leftIris": points(C.FACE_LANDMARKS_LEFT_IRIS), "rightIris": points(C.FACE_LANDMARKS_RIGHT_IRIS),
    }
    for side, conns in (("left", C.FACE_LANDMARKS_LEFT_EYEBROW), ("right", C.FACE_LANDMARKS_RIGHT_EYEBROW)):
        brow = chains(conns)
        entries[f"{side}BrowUpper"] = next(c for c in brow if 70 in c or 300 in c)
        entries[f"{side}BrowLower"] = next(c for c in brow if 70 not in c and 300 not in c)
    # The blendshape model's inputs: 146 of the 478 points, in MediaPipe's order
    # (face_blendshapes_graph.cc, kLandmarksSubsetIdxs), and its 52 outputs' names.
    src = urllib.request.urlopen(BLENDSHAPES_GRAPH).read().decode()
    def array(name):
        body = src[src.index(name):]
        return body[body.index("{") + 1:body.index("}")]
    import re
    entries["blendshapeInputs"] = [int(x) for x in re.findall(r"\d+", array("kLandmarksSubsetIdxs"))]
    blend_names = re.findall(r'"([A-Za-z_]+)"', array("kBlendshapeNames"))
    assert len(entries["blendshapeInputs"]) == 146 and len(blend_names) == 52
    lines = ["// Generated by tools/face-models/convert.py from MediaPipe's FaceLandmarksConnections.",
             "// Do not edit. Rings are ordered round the outline; \"left\" is the person's left.",
             "", "/// Which of the face landmarker's 478 points outline each feature.",
             "enum FaceMeshTopology {"]
    for k, v in entries.items():
        lines.append(f"    static let {k}: [Int] = [{', '.join(map(str, v))}]")
    lines.append(f"    static let blendshapeNames: [String] = [{', '.join(chr(34) + n + chr(34) for n in blend_names)}]")
    lines += ["}", ""]
    path = os.path.join(KIT, "Editor", "FaceMeshTopology.swift")
    open(path, "w").write("\n".join(lines))
    print("wrote", os.path.relpath(path, HERE))


def check(models, crops):
    """Converted vs original on real face crops (PNG paths), through the TFLite interpreter (faces)
    and MediaPipe's own segmenter (hair)."""
    import cv2, tensorflow as tf
    from PIL import Image
    from mediapipe import Image as MPImage, ImageFormat
    from mediapipe.tasks.python import vision, BaseOptions
    lm_tfl = tf.lite.Interpreter(model_path=models["landmarks"]); lm_tfl.allocate_tensors()
    seg = vision.ImageSegmenter.create_from_options(vision.ImageSegmenterOptions(
        base_options=BaseOptions(model_asset_path=models["hair"]), output_confidence_masks=True))
    acc = vision.ImageSegmenter.create_from_options(vision.ImageSegmenterOptions(
        base_options=BaseOptions(model_asset_path=models["accessories"]), output_confidence_masks=True))
    for path in crops:
        rgb = cv2.cvtColor(cv2.imread(path), cv2.COLOR_BGR2RGB)
        c256 = cv2.resize(rgb, (256, 256), interpolation=cv2.INTER_AREA)
        lm_tfl.set_tensor(lm_tfl.get_input_details()[0]["index"], c256[None].astype(np.float32) / 255); lm_tfl.invoke()
        ref = lm_tfl.get_tensor(lm_tfl.get_output_details()[0]["index"]).reshape(478, 3)
        got = models["landmarks_ml"].predict({"image": Image.fromarray(c256)})["landmarks"].reshape(478, 3)
        c512 = cv2.resize(rgb, (512, 512), interpolation=cv2.INTER_AREA)
        href = seg.segment(MPImage(image_format=ImageFormat.SRGB, data=np.ascontiguousarray(c512))).confidence_masks[-1].numpy_view().squeeze()
        hgot = models["hair_ml"].predict({"image": Image.fromarray(c512)})["hair"][0, 0]
        # Accessories on the whole crop and on its middle half (the app's framing: the hair crop's
        # middle 1.6 face sides); the worse of the two.
        h, w = rgb.shape[:2]
        mid = cv2.resize(rgb[h // 4:h // 4 + h // 2, w // 4:w // 4 + w // 2], (256, 256), interpolation=cv2.INTER_AREA)
        flips = []
        for img in (c256, mid):
            aref = acc.segment(MPImage(image_format=ImageFormat.SRGB, data=np.ascontiguousarray(img))).confidence_masks[5].numpy_view().squeeze()
            agot = models["accessories_ml"].predict({"image": Image.fromarray(img)})["accessories"][0, 0]
            flips.append(((aref > .5) != (agot > .5)).mean() * 100)
        print(f"{os.path.basename(path)}: landmarks max {np.abs(ref[:, :2] - got[:, :2]).max():.3f} px of 256; "
              f"hair pixels flipping at 0.5: {((href > .5) != (hgot > .5)).mean() * 100:.3f} %; "
              f"accessories: {max(flips):.3f} %")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--check", default="", help="comma-separated face crop PNGs to compare on")
    args = ap.parse_args()

    task = fetch(FACE_URL, "face_landmarker.task")
    with zipfile.ZipFile(task) as z:
        z.extractall(CACHE)
    lm_path = os.path.join(CACHE, "face_landmarks_detector.tflite")
    bs_path = os.path.join(CACHE, "face_blendshapes.tflite")
    hair_path = fetch(HAIR_URL, "hair_segmenter.tflite")
    acc_path = fetch(ACCESSORIES_URL, "selfie_multiclass_256x256.tflite")
    target = dict(minimum_deployment_target=ct.target.iOS17, compute_precision=ct.precision.FLOAT16)

    lm = torch.jit.trace(Landmarks(to_onnx(lm_path)).eval(), torch.rand(1, 3, 256, 256))
    lm_ml = save(ct.convert(lm, inputs=[ct.ImageType(name="image", shape=(1, 3, 256, 256), scale=1 / 255.0)],
                            outputs=[ct.TensorType(name="landmarks"), ct.TensorType(name="faceScore")], **target),
                 "FaceLandmarks", "Face Mesh V2: 478 points (x, y in crop pixels, z) from a 256×256 face crop.")

    bs = torch.jit.trace(to_onnx(bs_path), torch.rand(1, 146, 2))
    save(ct.convert(bs, inputs=[ct.TensorType(name="points", shape=(1, 146, 2))],
                    outputs=[ct.TensorType(name="blendshapes")], **target),
         "FaceBlendshapes", "52 expression scores (0…1) from 146 of the face landmarks, in 256-px crop units.")

    with torch.no_grad():
        hair = torch.jit.trace(Hair().eval(), torch.rand(1, 3, 512, 512))
    hair_ml = save(ct.convert(hair, inputs=[ct.ImageType(name="image", shape=(1, 3, 512, 512), scale=1 / 255.0)],
                              outputs=[ct.TensorType(name="hair")], **target),
                   "HairSegmenter", "Hair probability for a 512×512 crop around a head.")

    acc = torch.jit.trace(Accessories(to_onnx(acc_path)).eval(), torch.rand(1, 3, 256, 256))
    acc_ml = save(ct.convert(acc, inputs=[ct.ImageType(name="image", shape=(1, 3, 256, 256), scale=1 / 127.5, bias=[-1, -1, -1])],
                             outputs=[ct.TensorType(name="accessories")], **target),
                  "FaceAccessories", "What's worn or held at a face (glasses, hats, a mug), 256×256, from a crop round the face.")

    topology()
    if args.check:
        check(dict(landmarks=lm_path, hair=hair_path, accessories=acc_path, landmarks_ml=lm_ml, hair_ml=hair_ml,
                   accessories_ml=acc_ml), args.check.split(","))


if __name__ == "__main__":
    main()
