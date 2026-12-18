"""Spike: one person mask per face, for per-person Portrait adjustments.

The app has one person mask for everyone (`PeopleMask`, Vision's person segmentation run again
on crops round anyone missed) and one mask per face part across every face (`FaceParts`). This
splits the person mask between the faces, so each face's person can be adjusted alone.

Stand-ins for Apple's models (Linux has no Vision):
- faces: OpenCV's YuNet detector (Vision's `VNDetectFaceRectanglesRequest`), then MediaPipe's
  Face Landmarker on a crop round each face (the app's converted Face Mesh) for the outline;
- the person mask: MediaPipe's selfie multiclass segmenter, whole frame and again on a crop round
  each face, the larger value winning (the app's `segmentEveryone`);
- skeletons: YOLOv8s-pose (Vision's `VNDetectHumanBodyPoseRequest`, which finds several people);
- person instances: YOLOv8m-seg's people, the four largest (Vision's
  `VNGeneratePersonInstanceMaskRequest` gives at most four).

Variants, each a split of the same person mask. Every person pixel goes to the seed it's nearest
by a path inside the people that pays for crossing the picture's edges, measured in that seed's
face widths (a bigger face, nearer the camera, has a bigger body) and penalised well above a face:
- A `faces`: the seeds are the face outlines.
- B `+ skeletons`: each face's matched skeleton (its nose, eyes and ears inside the face) adds its
  limbs to the face's seed; a skeleton with no face is a faceless person (turned away, too small,
  past the 24 faces kept), whose body is no one's, so it's adjusted only by All. A pixel two
  seeds claim (an arm across a chest) belongs to neither.
- C `+ instances`: as B, and an instance mask holding one seed (and no other) gives its pixels to
  that seed; an instance holding no seed is a faceless person of its own (a face cut by the
  frame's edge, out of focus).
- D `+ crop instances`: as C, and the instance pass again on a crop round each face the whole
  frame's four instances don't hold, as `segmentEveryone` does for the person mask.

Writes out/index.html: per photo, the face strip as the Portrait tool would show it, each
variant's split as colours (white: faceless people), and each variant with odd faces' people up a
stop and even faces' down (seams show as light spilling onto a neighbour or a cut through a body).
"""
import base64, json, math, pathlib, sys, time

import cv2
import numpy as np
from skimage.graph import MCP_Geometric

HERE = pathlib.Path(__file__).parent
CACHE = HERE / ".cache"
OUT = HERE / "out"
LONG = 1500          # the app's fixed decode
GRID = 400           # the split is worked out on a grid this long
MIN_FACE = 20        # FaceParts.minFaceWidth
MAX_FACES = 24       # FaceParts.maxFaces
MAX_INSTANCES = 4    # VNGeneratePersonInstanceMaskRequest's limit


# MARK: Pictures

def load(path):
    bgr = cv2.imread(str(path))
    k = LONG / max(bgr.shape[:2])
    bgr = cv2.resize(bgr, (round(bgr.shape[1] * k), round(bgr.shape[0] * k)), interpolation=cv2.INTER_AREA)
    return cv2.cvtColor(bgr, cv2.COLOR_BGR2RGB)


def srgb_to_linear(v):
    return np.where(v <= 0.04045, v / 12.92, ((v + 0.055) / 1.055) ** 2.4)


def linear_to_srgb(v):
    v = np.clip(v, 0, 1)
    return np.where(v <= 0.0031308, v * 12.92, 1.055 * v ** (1 / 2.4) - 0.055)


# MARK: Faces

def detect_faces(rgb):
    h, w = rgb.shape[:2]
    det = cv2.FaceDetectorYN.create(str(CACHE / "yunet.onnx"), "", (w, h), 0.7, 0.3, 5000)
    _, found = det.detect(cv2.cvtColor(rgb, cv2.COLOR_RGB2BGR))
    faces = []
    for f in (found if found is not None else []):
        x, y, fw, fh = f[:4]
        if fw < MIN_FACE:
            continue
        faces.append({"box": (float(x), float(y), float(fw), float(fh)), "score": float(f[-1])})
    faces.sort(key=lambda f: -f["box"][2])
    return faces[:MAX_FACES]


_landmarker = None


def landmarker():
    global _landmarker
    if _landmarker is None:
        import mediapipe as mp
        from mediapipe.tasks import python as mpt
        from mediapipe.tasks.python import vision
        _landmarker = vision.FaceLandmarker.create_from_options(vision.FaceLandmarkerOptions(
            base_options=mpt.BaseOptions(model_asset_path=str(CACHE / "face_landmarker.task")),
            num_faces=1, min_face_detection_confidence=0.3))
    return _landmarker


OVAL = [10, 338, 297, 332, 284, 251, 389, 356, 454, 323, 361, 288, 397, 365, 379, 378, 400, 377, 152,
        148, 176, 149, 150, 136, 172, 58, 132, 93, 234, 127, 162, 21, 54, 103, 67, 109]


def outline(rgb, face):
    """The face's outline (landmarks on a crop round it, as the app's mesh), or an ellipse."""
    import mediapipe as mp
    h, w = rgb.shape[:2]
    x, y, fw, fh = face["box"]
    side = max(fw, fh) * 2.0
    cx, cy = x + fw / 2, y + fh / 2 - 0.05 * fh
    x0, y0 = int(max(cx - side / 2, 0)), int(max(cy - side / 2, 0))
    x1, y1 = int(min(cx + side / 2, w)), int(min(cy + side / 2, h))
    crop = np.ascontiguousarray(rgb[y0:y1, x0:x1])
    scale = 1.0
    if crop.shape[0] < 256:
        scale = 256 / crop.shape[0]
        crop = cv2.resize(crop, None, fx=scale, fy=scale, interpolation=cv2.INTER_CUBIC)
    res = landmarker().detect(mp.Image(image_format=mp.ImageFormat.SRGB, data=crop))
    if res.face_landmarks:
        pts = np.array([(p.x * crop.shape[1] / scale + x0, p.y * crop.shape[0] / scale + y0) for p in res.face_landmarks[0]])
        poly = pts[OVAL]
        # The landmarker found *a* face in the crop: keep it only if it's this one.
        c = poly.mean(0)
        if abs(c[0] - (x + fw / 2)) < fw * 0.5 and abs(c[1] - (y + fh / 2)) < fh * 0.5:
            return poly, True
    t = np.linspace(0, 2 * np.pi, 36, endpoint=False)
    return np.stack([x + fw / 2 + fw * 0.5 * np.cos(t), y + fh * 0.5 + fh * 0.6 * np.sin(t)], 1), False


def face_square(face, shape):
    """FaceBox.cropRect: a square 1.6× the face's longer side, kept in the picture."""
    h, w = shape[:2]
    x, y, fw, fh = face["bounds"]
    side = min(max(fw, fh) * 1.6, w, h)
    x0 = min(max(x + fw / 2 - side / 2, 0), w - side)
    y0 = min(max(y + fh / 2 - side / 2, 0), h - side)
    return int(x0), int(y0), int(side)


# MARK: The person mask (stand-in for segmentEveryone)

_segmenter = None


def segmenter():
    global _segmenter
    if _segmenter is None:
        from mediapipe.tasks import python as mpt
        from mediapipe.tasks.python import vision
        _segmenter = vision.ImageSegmenter.create_from_options(vision.ImageSegmenterOptions(
            base_options=mpt.BaseOptions(model_asset_path=str(CACHE / "selfie_multiclass_256x256.tflite")),
            output_confidence_masks=True))
    return _segmenter


def segment(rgb):
    import mediapipe as mp
    res = segmenter().segment(mp.Image(image_format=mp.ImageFormat.SRGB, data=np.ascontiguousarray(rgb)))
    bg = res.confidence_masks[0].numpy_view()
    return cv2.resize(1 - bg, (rgb.shape[1], rgb.shape[0]), interpolation=cv2.INTER_LINEAR)


def segment_everyone(rgb, faces):
    h, w = rgb.shape[:2]
    mask = segment(rgb)
    for f in faces:
        x, y, fw, fh = f["box"]
        r = (int(max(x + fw / 2 - fw * 3, 0)), int(max(y - fh * 1.5, 0)),
             int(min(x + fw / 2 + fw * 3, w)), int(min(y + fh * 8.5, h)))
        if r[2] - r[0] < 32 or r[3] - r[1] < 32:
            continue
        part = segment(rgb[r[1]:r[3], r[0]:r[2]])
        ch, cw = part.shape
        wy = np.ones(ch, np.float32)
        wx = np.ones(cw, np.float32)
        fy, fx = ch * 0.08, cw * 0.12
        if r[1] > 0: wy = np.minimum(wy, np.arange(ch) / fy)
        if r[3] < h: wy = np.minimum(wy, (ch - 1 - np.arange(ch)) / fy)
        if r[0] > 0: wx = np.minimum(wx, np.arange(cw) / fx)
        if r[2] < w: wx = np.minimum(wx, (cw - 1 - np.arange(cw)) / fx)
        weight = np.clip(np.minimum(wy[:, None], wx[None, :]), 0, 1)
        sub = mask[r[1]:r[3], r[0]:r[2]]
        mask[r[1]:r[3], r[0]:r[2]] = np.maximum(sub, part * weight)
    return np.clip(mask, 0, 1)


# MARK: Bodies and instances (stand-in for Vision's human rectangles and instance masks)

_sessions = {}


def session(name):
    import onnxruntime as ort
    if name not in _sessions:
        _sessions[name] = ort.InferenceSession(str(CACHE / name))
    return _sessions[name]


def letterbox(rgb):
    h, w = rgb.shape[:2]
    k = 640 / max(h, w)
    nh, nw = round(h * k), round(w * k)
    pad = np.full((640, 640, 3), 114, np.uint8)
    py, px = (640 - nh) // 2, (640 - nw) // 2
    pad[py:py + nh, px:px + nw] = cv2.resize(rgb, (nw, nh), interpolation=cv2.INTER_LINEAR)
    return pad.astype(np.float32).transpose(2, 0, 1)[None] / 255, k, px, py, nw, nh


SEG_MODEL = "yolov8m-seg.onnx"


def people_instances(rgb):
    """YOLOv8-seg's people: [{box x0,y0,x1,y1, score, mask HxW}], largest first."""
    s = session(SEG_MODEL)
    h, w = rgb.shape[:2]
    x, k, px, py, nw, nh = letterbox(rgb)
    o = dict(zip([v.name for v in s.get_outputs()], s.run(None, {"images": x})))
    proto = o["output1"][0]
    levels = []
    for i, stride in enumerate((8, 16, 32)):
        coef = o[f"/model.22/cv4.{i}/cv4.{i}.2/Conv_output_0"][0]
        if f"/model.22/cv2.{i}/cv2.{i}.2/Conv_output_0" in o:
            box = o[f"/model.22/cv2.{i}/cv2.{i}.2/Conv_output_0"][0]
            cls = o[f"/model.22/cv3.{i}/cv3.{i}.2/Conv_output_0"][0]
        else:
            fused = o[f"/model.22/Concat_{i + 1}_output_0"][0]
            box, cls = fused[:64], fused[64:]
        levels.append((box, cls, coef, stride))
    boxes, scores, coefs = [], [], []
    for box, cls, coef, stride in levels:
        g = box.shape[1]
        dfl = box.reshape(4, 16, g, g)
        dfl = np.exp(dfl - dfl.max(1, keepdims=True))
        dfl /= dfl.sum(1, keepdims=True)
        dist = (dfl * np.arange(16)[None, :, None, None]).sum(1)
        person = 1 / (1 + np.exp(-cls[0]))
        for yy, xx in zip(*np.nonzero(person > 0.35)):
            cx, cy = (xx + 0.5) * stride, (yy + 0.5) * stride
            l, t, r, bt = dist[:, yy, xx] * stride
            boxes.append((cx - l, cy - t, cx + r, cy + bt))
            scores.append(float(person[yy, xx]))
            coefs.append(coef[:, yy, xx])
    if not boxes:
        return []
    keep = cv2.dnn.NMSBoxes([(b[0], b[1], b[2] - b[0], b[3] - b[1]) for b in boxes], scores, 0.35, 0.5)
    found = []
    for i in np.array(keep).flatten():
        b = boxes[i]
        m = 1 / (1 + np.exp(-(coefs[i] @ proto.reshape(32, -1)).reshape(160, 160)))
        m = cv2.resize(m, (640, 640), interpolation=cv2.INTER_LINEAR)
        box_mask = np.zeros_like(m)
        box_mask[int(max(b[1], 0)):int(b[3]), int(max(b[0], 0)):int(b[2])] = 1
        m = cv2.resize((m * box_mask)[py:py + nh, px:px + nw], (w, h), interpolation=cv2.INTER_LINEAR)
        found.append({"box": ((b[0] - px) / k, (b[1] - py) / k, (b[2] - px) / k, (b[3] - py) / k),
                      "score": scores[i], "mask": m, "area": float(m.sum())})
    found.sort(key=lambda f: -f["area"])
    return found


def poses(rgb):
    """YOLOv8s-pose's people (stand-in for VNDetectHumanBodyPoseRequest): [{box, score, kps 17×3}],
    COCO keypoints in picture pixels."""
    s = session("yolov8s-pose.onnx")
    x, k, px, py, nw, nh = letterbox(rgb)
    out = s.run(None, {"images": x})[0][0]            # 56×8400
    keep_any = out[4] > 0.3
    cand = out[:, keep_any].T
    if len(cand) == 0:
        return []
    bx = [(c[0] - c[2] / 2, c[1] - c[3] / 2, c[2], c[3]) for c in cand]
    keep = cv2.dnn.NMSBoxes(bx, cand[:, 4].tolist(), 0.3, 0.5)
    found = []
    for i in np.array(keep).flatten():
        c = cand[i]
        kps = c[5:].reshape(17, 3).copy()
        kps[:, 0] = (kps[:, 0] - px) / k
        kps[:, 1] = (kps[:, 1] - py) / k
        b = bx[i]
        found.append({"box": ((b[0] - px) / k, (b[1] - py) / k, (b[0] + b[2] - px) / k, (b[1] + b[3] - py) / k),
                      "score": float(c[4]), "kps": kps})
    return found


# MARK: The split

def guided(I, p, r, eps):
    """He et al.'s guided filter (Core Image has CIGuidedFilter), grey guide."""
    box = lambda a: cv2.boxFilter(a, -1, (2 * r + 1, 2 * r + 1))
    mI, mp_ = box(I), box(p)
    a = (box(I * p) - mI * mp_) / (box(I * I) - mI * mI + eps)
    b = mp_ - a * mI
    return box(a) * I + box(b)


def crop_instances(rgb, faces, whole):
    """Instance masks for the faces the whole frame's (at most four) instances don't hold: the
    instance pass again on a crop round each such face (as segmentEveryone's crops), where
    they're one of a few. Masks are in the picture's coordinates, zero outside the crop."""
    h, w = rgb.shape[:2]
    held = []
    for f in faces:
        x, y, fw, fh = f["bounds"]
        cx, cy = int(x + fw / 2), int(y + fh / 2)
        held.append(any(inst["mask"][min(cy, h - 1), min(cx, w - 1)] > 0.5 for inst in whole[:MAX_INSTANCES]))
    extra = []
    for f, has in zip(faces, held):
        if has:
            continue
        x, y, fw, fh = f["bounds"]
        r = (int(max(x + fw / 2 - fw * 3, 0)), int(max(y - fh * 1.5, 0)), int(min(x + fw / 2 + fw * 3, w)), int(min(y + fh * 8.5, h)))
        if r[2] - r[0] < 32 or r[3] - r[1] < 32:
            continue
        for inst in people_instances(rgb[r[1]:r[3], r[0]:r[2]])[:MAX_INSTANCES]:
            m = np.zeros((h, w), np.float32)
            m[r[1]:r[3], r[0]:r[2]] = inst["mask"]
            extra.append({"mask": m, "score": inst["score"], "area": inst["area"]})
    return extra


HEAD = [0, 1, 2, 3, 4]
LIMBS = [(5, 6), (5, 7), (7, 9), (6, 8), (8, 10), (5, 11), (6, 12), (11, 12), (11, 13), (13, 15), (12, 14), (14, 16)]


def match_poses(faces, found):
    """Pairs each face with the skeleton whose head is in it. A skeleton's head keypoints
    (nose, eyes, ears) are what a face detector sees; two or more of them inside the face's box
    (widened by a third) is a match, the most first. Returns {face index: pose index}."""
    pairs = []
    for i, f in enumerate(faces):
        x, y, fw, fh = f["bounds"]
        x0, y0, x1, y1 = x - fw / 3, y - fh / 3, x + fw * 4 / 3, y + fh * 4 / 3
        for j, p in enumerate(found):
            k = p["kps"]
            inside = sum(1 for h in HEAD if k[h, 2] > 0.4 and x0 <= k[h, 0] <= x1 and y0 <= k[h, 1] <= y1)
            if inside >= 2:
                nose = k[0, :2] if k[0, 2] > 0.4 else k[HEAD][k[HEAD, 2] > 0.4][:, :2].mean(0)
                d = math.hypot(nose[0] - (x + fw / 2), nose[1] - (y + fh / 2)) / fw
                pairs.append((-inside, d, i, j))
    pairs.sort()
    match, used = {}, set()
    for _, _, i, j in pairs:
        if i in match or j in used:
            continue
        match[i] = j
        used.add(j)
    return match


def skeleton(mask, kps, k, thickness=1):
    """Draws a skeleton's limbs (both ends seen) onto `mask`, scaled by k."""
    for a, b in LIMBS:
        if kps[a, 2] > 0.35 and kps[b, 2] > 0.35:
            cv2.line(mask, tuple(np.round(kps[a, :2] * k).astype(int)), tuple(np.round(kps[b, :2] * k).astype(int)), 1, thickness)
    # The neck: shoulders' middle up toward the head.
    if kps[5, 2] > 0.35 and kps[6, 2] > 0.35:
        neck = (kps[5, :2] + kps[6, :2]) / 2
        seen = [h for h in HEAD if kps[h, 2] > 0.4]
        if seen:
            head = kps[seen, :2].mean(0)
            cv2.line(mask, tuple(np.round(neck * k).astype(int)), tuple(np.round(head * k).astype(int)), 1, thickness)


def split(rgb, person, faces, found=None, instances=None, tau=0.12):
    """Each face's share of the person mask, K×H×W (faces' order), and the people with no face
    (adjusted only by All).

    Seeds: each face's outline; with `found` skeletons, the matched skeleton's limbs join its
    face's seed, and a skeleton with no face is a faceless person of its own. Every person
    pixel goes to the seed it's nearest by a path inside the people that pays for crossing
    edges, measured in that person's face widths. With `instances` (at most four), a mask that
    holds one seed gives its pixels to that seed."""
    h, w = person.shape
    k = GRID / max(h, w)
    gh, gw = round(h * k), round(w * k)
    small = cv2.resize(rgb, (gw, gh), interpolation=cv2.INTER_AREA)
    p = cv2.resize(person, (gw, gh), interpolation=cv2.INTER_AREA)
    lab = cv2.cvtColor(cv2.GaussianBlur(small, (0, 0), 1.0), cv2.COLOR_RGB2LAB).astype(np.float32)
    grad = sum(np.hypot(cv2.Sobel(lab[..., c], cv2.CV_32F, 1, 0), cv2.Sobel(lab[..., c], cv2.CV_32F, 0, 1)) for c in range(3))
    grad /= (np.percentile(grad[p > 0.5], 90) + 1e-6) if (p > 0.5).any() else 1
    cost = 1 + 4 * np.clip(grad, 0, 3) + 30 * np.clip(0.5 - p, 0, 0.5)

    seeds = []
    for f in faces:
        m = np.zeros((gh, gw), np.uint8)
        cv2.fillPoly(m, [np.round(f["outline"] * k).astype(np.int32)], 1)
        x, y, fw, fh = f["bounds"]
        seeds.append({"mask": m, "scale": fw * k, "top": y * k})
    if found:
        match = match_poses(faces, found)
        for i, j in match.items():
            limbs = np.zeros((gh, gw), np.uint8)
            skeleton(limbs, found[j]["kps"], k)
            seeds[i]["mask"] |= limbs & (p > 0.3)
        for j, pose in enumerate(found):
            if j in match.values():
                continue
            kp = pose["kps"]
            limbs = np.zeros((gh, gw), np.uint8)
            skeleton(limbs, kp, k)
            limbs &= (p > 0.3)
            if limbs.sum() < 6:
                continue
            sh = np.hypot(*(kp[5, :2] - kp[6, :2])) if kp[5, 2] > 0.35 and kp[6, 2] > 0.35 else (pose["box"][2] - pose["box"][0]) / 2
            seeds.append({"mask": limbs, "scale": max(sh / 2.2, 8) * k, "top": pose["box"][1] * k})
        # A pixel two people's seeds claim (an arm across a chest) belongs to neither seed.
        if len(seeds) > 1:
            claims = np.sum([s["mask"] for s in seeds], 0)
            for s in seeds:
                s["mask"] = np.where(claims > 1, 0, s["mask"]).astype(np.uint8)

    owner = None
    if instances is not None:
        owner = np.full((gh, gw), -1, np.int32)
        strength = np.zeros((gh, gw), np.float32)
        for inst in instances:
            im = cv2.resize(inst["mask"], (gw, gh), interpolation=cv2.INTER_AREA)
            share = [float((im * s["mask"]).sum()) / max(s["mask"].sum(), 1) for s in seeds]
            if not share:
                continue
            ranked = np.argsort(share)[::-1]
            best = int(ranked[0])
            # An instance holding no seed at all is someone with no face or skeleton found (a
            # face cut by the frame's edge, out of focus): a faceless person of its own.
            covers = [float((im[s["mask"] > 0] > 0.5).mean()) if s["mask"].any() else 0 for s in seeds]
            if max(covers) < 0.05 and (im > 0.5).sum() > 0.01 * gh * gw:
                core = cv2.erode((im > 0.7).astype(np.uint8), np.ones((5, 5), np.uint8))
                if core.sum() >= 6:
                    seeds.append({"mask": core, "scale": math.sqrt((im > 0.5).sum()) / 4, "top": float(np.argwhere(im > 0.5)[:, 0].min())})
                    take = (im > 0.5) & (im > strength)
                    owner[take] = len(seeds) - 1
                    strength[take] = im[take]
                continue
            # One seed mostly inside, and no other one: an instance holding two people is no help.
            if share[best] < 0.5 or (len(ranked) > 1 and share[int(ranked[1])] > 0.3):
                continue
            take = (im > 0.5) & (im > strength)
            owner[take] = best
            strength[take] = im[take]

    ys = np.arange(gh)[:, None].astype(np.float32)
    dist = []
    for i, s in enumerate(seeds):
        starts = np.argwhere(s["mask"] > 0)
        if len(starts) == 0:
            dist.append(np.full((gh, gw), 1e9, np.float32)); continue
        d, _ = MCP_Geometric(cost).find_costs(starts.tolist())
        d = d.astype(np.float32) / max(s["scale"], 1)
        d += 3 * np.clip((s["top"] - 0.6 * s["scale"]) - ys, 0, None) / max(s["scale"], 1)
        if owner is not None:
            d = np.where((owner >= 0) & (owner != i), d + 5, d)
            d = np.where(owner == i, d * 0.3, d)
        dist.append(d)
    if not dist:
        return np.zeros((0, h, w), np.float32), None
    dist = np.stack(dist)
    wgt = np.exp(-(dist - dist.min(0, keepdims=True)) / tau)
    wgt /= wgt.sum(0, keepdims=True)

    grey = cv2.cvtColor(rgb, cv2.COLOR_RGB2GRAY).astype(np.float32) / 255
    def up(a):
        return np.clip(guided(grey, cv2.resize(a, (w, h), interpolation=cv2.INTER_LINEAR), 8, 1e-3), 0, 1)
    shares = np.stack([up(wgt[i]) for i in range(len(faces))]) if faces else np.zeros((0, h, w), np.float32)
    faceless = up(wgt[len(faces):].sum(0)) if len(seeds) > len(faces) else np.zeros((h, w), np.float32)
    total = shares.sum(0) + faceless
    shares /= np.maximum(total, 1)[None]
    faceless /= np.maximum(total, 1)
    return shares * person[None], (faceless * person if len(seeds) > len(faces) else None)


# MARK: Pictures for the page

PALETTE = np.array([(230, 25, 75), (60, 180, 75), (255, 225, 25), (0, 130, 200), (245, 130, 48),
                    (145, 30, 180), (70, 240, 240), (240, 50, 230), (210, 245, 60), (250, 190, 212),
                    (0, 128, 128), (220, 190, 255), (170, 110, 40), (255, 250, 200), (128, 0, 0),
                    (170, 255, 195), (128, 128, 0), (255, 215, 180), (0, 0, 128), (128, 128, 128)], np.float32)


def colours(rgb, masks, faceless, faces):
    base = rgb.astype(np.float32) * 0.35
    tint = np.zeros_like(base)
    for i, m in enumerate(masks):
        tint += m[..., None] * PALETTE[i % len(PALETTE)]
    if faceless is not None:
        tint += faceless[..., None] * np.array([255, 255, 255], np.float32)
    cover = np.clip(sum(masks) + (faceless if faceless is not None else 0), 0, 1)[..., None] if len(masks) else 0
    out = base * (1 - 0.6 * cover) + tint * 0.6 + rgb * 0.0
    out = np.clip(out + base * 0, 0, 255).astype(np.uint8)
    for i, f in enumerate(faces):
        x, y, fw, fh = f["bounds"]
        c = tuple(int(v) for v in PALETTE[i % len(PALETTE)])
        cv2.rectangle(out, (int(x), int(y)), (int(x + fw), int(y + fh)), c, 2)
        cv2.putText(out, str(i + 1), (int(x), int(y) - 4), cv2.FONT_HERSHEY_SIMPLEX, 0.8, c, 2)
    return out


def alternate(rgb, masks, stops=1.0):
    """Odd faces' people up a stop, even faces' down: every seam between neighbours shows."""
    lin = srgb_to_linear(rgb.astype(np.float32) / 255)
    gain = np.zeros(rgb.shape[:2], np.float32)
    for i, m in enumerate(masks):
        gain += m * (stops if i % 2 == 0 else -stops)
    out = lin * (2 ** gain)[..., None]
    return (linear_to_srgb(out) * 255).astype(np.uint8)


def jpeg(rgb, width=900):
    if rgb.shape[1] > width:
        rgb = cv2.resize(rgb, (width, round(rgb.shape[0] * width / rgb.shape[1])), interpolation=cv2.INTER_AREA)
    ok, b = cv2.imencode(".jpg", cv2.cvtColor(rgb, cv2.COLOR_RGB2BGR), [cv2.IMWRITE_JPEG_QUALITY, 85])
    return "data:image/jpeg;base64," + base64.b64encode(b.tobytes()).decode()


def strip(rgb, faces, masks, size=72):
    """The Portrait tool's strip: All (every face, tiled), then each face, largest first."""
    tiles = []
    squares = []
    for f in faces:
        x0, y0, side = face_square(f, rgb.shape)
        squares.append(cv2.resize(rgb[y0:y0 + side, x0:x0 + side], (size, size), interpolation=cv2.INTER_AREA))
    if squares:
        n = min(len(squares), 4)
        grid = 2 if n > 1 else 1
        cell = size // grid
        allt = np.full((size, size, 3), 40, np.uint8)
        for i in range(min(n, grid * grid)):
            allt[(i // grid) * cell:(i // grid + 1) * cell, (i % grid) * cell:(i % grid + 1) * cell] = cv2.resize(squares[i], (cell, cell))
        tiles.append(("All", allt))
    for i, s in enumerate(squares):
        tiles.append((str(i + 1), s))
    return tiles


# MARK: Main

def main():
    samples = json.loads((HERE / "samples.json").read_text())
    only = sys.argv[1:]
    OUT.mkdir(exist_ok=True)
    rows = []
    for s in samples:
        path = HERE / "samples" / s["file"]
        if not path.exists() or (only and s["file"] not in only):
            continue
        t0 = time.time()
        rgb = load(path)
        faces = detect_faces(rgb)
        for f in faces:
            poly, meshed = outline(rgb, f)
            f["outline"], f["meshed"] = poly, meshed
            x0, y0 = poly.min(0)
            x1, y1 = poly.max(0)
            f["bounds"] = (float(x0), float(y0), float(x1 - x0), float(y1 - y0))
        # FaceParts sorts by the detector's box; the strip goes largest first by outline width.
        faces.sort(key=lambda f: -f["bounds"][2])
        person = segment_everyone(rgb, faces)
        people = people_instances(rgb)
        skeletons = poses(rgb)
        t_measure = time.time() - t0
        variants = {}
        for name, kw in [("A faces", {}), ("B + skeletons", {"found": skeletons}),
                         ("C + instances", {"found": skeletons, "instances": people[:MAX_INSTANCES]}),
                         ("D + crop instances", {"found": skeletons, "instances": people[:MAX_INSTANCES] + crop_instances(rgb, faces, people)})]:
            t1 = time.time()
            masks, faceless = split(rgb, person, faces, **kw)
            variants[name] = (masks, faceless, time.time() - t1)
        pick = 1 if len(faces) > 1 else 0
        row = {"sample": s, "faces": len(faces), "meshed": sum(f["meshed"] for f in faces), "bodies": len(skeletons), "instances": len(people),
               "measure": t_measure, "strip": [(t, jpeg(im, 200)) for t, im in strip(rgb, faces, None)],
               "pick": pick + 1, "variants": []}
        for name, (masks, faceless, t) in variants.items():
            covered = sum(masks) if len(masks) else np.zeros_like(person)
            people_px = person > 0.5
            sure = float(((np.max(masks, 0) if len(masks) else covered) > 0.8 * person)[people_px].mean()) if people_px.any() else 0
            row["variants"].append({
                "name": name, "time": t,
                "split": jpeg(colours(rgb, masks, faceless, faces)),
                "bright": jpeg(alternate(rgb, masks)),
                "sure": sure,
                "faceless": float(faceless[people_px].mean()) if faceless is not None and people_px.any() else 0,
            })
            cv2.imwrite(str(OUT / f"{path.stem}-{name.split()[0]}-split.jpg"), cv2.cvtColor(colours(rgb, masks, faceless, faces), cv2.COLOR_RGB2BGR))
            cv2.imwrite(str(OUT / f"{path.stem}-{name.split()[0]}-bright.jpg"), cv2.cvtColor(alternate(rgb, masks), cv2.COLOR_RGB2BGR))
        cv2.imwrite(str(OUT / f"{path.stem}-person.jpg"), (person * 255).astype(np.uint8))
        rows.append(row)
        print(f'{s["file"]}: {len(faces)} faces ({row["meshed"]} meshed), {len(skeletons)} skeletons, {len(people)} instances, measured {t_measure:.1f}s, '
              + ", ".join(f'{v["name"].split()[0]} sure {v["sure"]:.0%} faceless {v["faceless"]:.0%} {v["time"]:.1f}s' for v in row["variants"]))
    (OUT / "index.html").write_text(page(rows))
    (OUT / "summary.json").write_text(json.dumps([{k: v for k, v in r.items() if k not in ("strip",)} | {
        "variants": [{k: v for k, v in x.items() if k in ("name", "time", "sure", "faceless")} for x in r["variants"]]} for r in rows], indent=1))


def page(rows):
    css = """:root{color-scheme:dark}*{box-sizing:border-box;min-width:0}
    body{font:16px/1.5 -apple-system,system-ui,sans-serif;background:#111;color:#ddd;margin:0 auto;padding:16px;max-width:1400px;overflow-x:clip}
    h1{font-size:36px;line-height:1.1;margin:8px 0 12px} h2{margin:40px 0 4px} p,li{max-width:75ch} .note{color:#aaa;margin-bottom:8px}
    .strip{display:flex;gap:6px;margin:10px 0;overflow-x:auto} .tile{position:relative;flex:none}
    .tile img{width:56px;height:56px;border-radius:8px;display:block;border:2px solid transparent}
    .tile span{position:absolute;bottom:2px;left:5px;font-size:13px;color:#fff;text-shadow:0 0 3px #000}
    .grid{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:10px} .grid img{width:100%;border-radius:4px;display:block}
    figure{margin:0} figcaption{color:#aaa;font-size:13px;margin:4px 0 8px} b{color:#f5c542;font-weight:600}
    @media(max-width:800px){.grid{grid-template-columns:repeat(2,minmax(0,1fr))}}"""
    out = [f"<!DOCTYPE html><html><head><meta charset=utf-8><meta name=viewport content='width=device-width,initial-scale=1'>"
           "<title>Person split spike</title><meta name='claude:search' content='Results of a spike that splits a photo&#39;s "
           "person mask between the faces in it, on group photos. Each photo shows a strip of face squares, four coloured "
           "splits, and the same four with alternate people brightened and darkened to show seams.'>"
           f"<style>{css}</style></head><body>",
           "<h1>One person per face: the spike</h1>"
           "<p><b>Use D.</b> Seeds from face outlines alone (A) hand bodies to the wrong neighbour wherever people touch, and "
           "give anyone whose face isn't found to someone else. Skeletons (B) make those people faceless, adjusted by All only. "
           "Instance masks (C) separate people in matching clothes, and running them again on crops (D) covers groups past "
           "four. The models are open stand-ins for Vision; the split is the part the app would own. Details: "
           "tools/person-split/README.md and docs/PER-PERSON-PLAN.md.</p>"
           "<p>Each photo: the Portrait strip (All, then faces largest first); each variant's split, a colour per face, "
           "<b>white</b> for people with no face; then each variant with odd faces' people up a stop and even faces' down, "
           "where seams show as light spilling onto a neighbour or cutting through a body.</p>"]
    for r in rows:
        s = r["sample"]
        out.append(f'<h2>{s["file"]}</h2><div class=note>{s["note"]} · {r["faces"]} faces, {r["bodies"]} skeletons, {r["instances"]} instances · '
                   f'Commons: {s["commons"]} ({s["license"]})</div><div class=strip>')
        for t, src in r["strip"]:
            sel = " sel" if t == str(r["pick"]) else ""
            out.append(f'<div class="tile{sel}"><img src="{src}"><span>{t}</span></div>')
        out.append("</div><div class=grid>")
        for v in r["variants"]:
            out.append(f'<figure><img src="{v["split"]}"><figcaption>{v["name"]}: '
                       f'{v["faceless"]:.0%} faceless, split in {v["time"]:.1f} s</figcaption></figure>')
        for v in r["variants"]:
            out.append(f'<figure><img src="{v["bright"]}"><figcaption>{v["name"]}: odd faces +1 stop, even −1</figcaption></figure>')
        out.append("</div>")
    out.append("</body></html>")
    return "\n".join(out)


if __name__ == "__main__":
    main()
