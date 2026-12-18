"""Skin smoothing prototype: today's Smooth Skin against a shading-safe version.

Runs on the sample portraits in samples/ (see samples.json and README.md) and writes, for each,
Original | Today | Proposed crops of the face and a page that shows them side by side
(out/index.html).

- "Today" is a NumPy port of `EditRenderer.smoothSkin` and its use in `faceEnhance`: the same
  sizes (shares of the face's width), the same encoded-stops curves and cuts. The edge-aware low
  layer (Core Image's CIEdgePreserveUpsampleFilter) is approximated by a joint bilateral upsample
  with the same spatial and luma sigmas, so it's close but not identical.
- "Proposed" leaves the face's light alone. Skin colour is split, in stops, into shading (the same
  in every channel), melanin and haemoglobin. Only haemoglobin (redness) is evened, and small round
  red spots (blemishes), found by the shape of their curvature, are healed from the skin round them.
  Freckles and moles (melanin) and creases or shading (long or broad shapes) are left.

Usage:
    python3 prototype.py [--amount 1.0] [--only name]
"""

import argparse
import html
import json
import os
import sys

import cv2
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
SAMPLES = os.path.join(HERE, "samples")
OUT = os.path.join(HERE, "out")
MODEL = os.path.join(HERE, ".cache", "face_landmarker.task")
SEGMENTER = os.path.join(HERE, ".cache", "selfie_multiclass_256x256.tflite")

# ---------------------------------------------------------------------------------------------
# Colour


def srgb_to_linear(v):
    return np.where(v <= 0.04045, v / 12.92, ((v + 0.055) / 1.055) ** 2.4)


def linear_to_srgb(v):
    v = np.clip(v, 0, 1)
    return np.where(v <= 0.0031308, v * 12.92, 1.055 * v ** (1 / 2.4) - 0.055)


def blur(img, sigma):
    if sigma < 0.3:
        return img
    out = cv2.GaussianBlur(img, (0, 0), sigmaX=float(sigma), borderType=cv2.BORDER_REFLECT)
    return out.reshape(img.shape)


def ramp(x, a, b):
    return np.clip((x - a) / (b - a), 0, 1)


# ---------------------------------------------------------------------------------------------
# Faces: MediaPipe Face Landmarker (the same Face Mesh the app converts), skin = oval minus eyes,
# brows and lips. Close-ups with no face found fall back to a colour skin mask on the whole frame.


def accessories(rgb8, bounds):
    """The app's FaceAccessories (`FaceParts.accessories`): the selfie multiclass segmenter's
    "others" class (glasses, hats, a mug or microphone), run on a square of 1.6 face-box sides
    centred on the face, counted by `sureAccessory` (0.15…0.5), faded over the square's last 8 %.
    Also its hair class, counted as the app counts its hair model (`sureHair`, 0.35…0.65)."""
    import mediapipe as mp
    from mediapipe.tasks import python as mpt
    from mediapipe.tasks.python import vision

    H, W = rgb8.shape[:2]
    x0, y0, x1, y1 = bounds
    side = 1.6 * max(x1 - x0, y1 - y0)
    cx, cy = (x0 + x1) / 2, (y0 + y1) / 2
    sx0, sy0 = int(round(cx - side / 2)), int(round(cy - side / 2))
    n = int(round(side))
    block = np.zeros((n, n, 3), np.uint8)
    ax0, ay0, ax1, ay1 = max(sx0, 0), max(sy0, 0), min(sx0 + n, W), min(sy0 + n, H)
    block[ay0 - sy0:ay1 - sy0, ax0 - sx0:ax1 - sx0] = rgb8[ay0:ay1, ax0:ax1]
    small = cv2.resize(block, (256, 256), interpolation=cv2.INTER_AREA)
    opts = vision.ImageSegmenterOptions(base_options=mpt.BaseOptions(model_asset_path=SEGMENTER),
                                        output_confidence_masks=True, output_category_mask=False)
    with vision.ImageSegmenter.create_from_options(opts) as seg:
        res = seg.segment(mp.Image(image_format=mp.ImageFormat.SRGB, data=np.ascontiguousarray(small)))
    conf = [m.numpy_view().astype(np.float32).reshape(256, 256) for m in res.confidence_masks]
    acc = ramp(conf[5], 0.15, 0.5)
    hair = ramp(conf[1], 0.35, 0.65)
    i = np.arange(256, dtype=np.float32)
    edge = np.minimum(i, 255 - i) / (256 * 0.08)
    fade = np.clip(np.minimum(edge[:, None], edge[None, :]), 0, 1)
    out = np.zeros((H, W), np.float32)
    big = cv2.resize(np.maximum(acc * fade, hair * fade), (n, n), interpolation=cv2.INTER_LINEAR)
    out[ay0:ay1, ax0:ax1] = big[ay0 - sy0:ay1 - sy0, ax0 - sx0:ax1 - sx0]
    return out


def face_skin(rgb8):
    import mediapipe as mp
    from mediapipe.tasks import python as mpt
    from mediapipe.tasks.python import vision

    opts = vision.FaceLandmarkerOptions(base_options=mpt.BaseOptions(model_asset_path=MODEL), num_faces=4)
    with vision.FaceLandmarker.create_from_options(opts) as lm:
        res = lm.detect(mp.Image(image_format=mp.ImageFormat.SRGB, data=np.ascontiguousarray(rgb8)))
    h, w = rgb8.shape[:2]
    C = vision.FaceLandmarksConnections
    faces = []
    for pts in res.face_landmarks:
        p = np.array([[q.x * w, q.y * h] for q in pts], np.float32)

        def poly(conns):
            idx = []
            for c in conns:
                idx += [c.start, c.end]
            hull = cv2.convexHull(p[sorted(set(idx))].astype(np.int32))
            m = np.zeros((h, w), np.uint8)
            cv2.fillConvexPoly(m, hull, 255)
            return m

        # The oval stops short of the hairline; the app widens skin to the whole head
        # (`FaceParts.with(skin:)`), so the forehead is carried up by a quarter of the face's
        # height here, and hair (the segmenter's hair class) taken out again below.
        ovi = sorted({c.start for c in C.FACE_LANDMARKS_FACE_OVAL} | {c.end for c in C.FACE_LANDMARKS_FACE_OVAL})
        ov = p[ovi]
        fh = float(p[:, 1].max() - p[:, 1].min())
        top = ov[ov[:, 1] < np.percentile(ov[:, 1], 35)].copy()
        top[:, 1] -= fh * 0.25
        oval = np.zeros((h, w), np.uint8)
        cv2.fillConvexPoly(oval, cv2.convexHull(np.concatenate([ov, top]).astype(np.int32)), 255)
        cut = np.zeros_like(oval)
        for part in (C.FACE_LANDMARKS_LEFT_EYE, C.FACE_LANDMARKS_RIGHT_EYE,
                     C.FACE_LANDMARKS_LEFT_EYEBROW, C.FACE_LANDMARKS_RIGHT_EYEBROW, C.FACE_LANDMARKS_LIPS):
            cut = np.maximum(cut, poly(part))
        fw = float(p[:, 0].max() - p[:, 0].min())
        cut = cv2.dilate(cut, None, iterations=max(1, int(fw * 0.015)))
        x0, y0 = p.min(0)
        x1, y1 = p.max(0)
        bare = 1 - accessories(rgb8, (x0, y0 - fh * 0.25, x1, y1))
        skin = ((oval > 0) & (cut == 0)).astype(np.float32) * bare
        # Nose tip and wings: round, often redder bumps of the face's own form, never healed.
        nose = np.zeros((h, w), np.float32)
        for i, r in ((1, 0.08), (4, 0.06), (2, 0.06), (94, 0.05), (98, 0.06), (327, 0.06), (129, 0.06), (358, 0.06),
                     (64, 0.05), (294, 0.05)):
            cv2.circle(nose, (int(p[i, 0]), int(p[i, 1])), int(fw * r), 1.0, -1)
        faces.append(dict(width=fw, bounds=(x0, y0 - fh * 0.25, x1, y1), skin=skin, nose=nose))
    return faces


def colour_skin(rgb8):
    """Close-ups: skin by colour (YCrCb box), cleaned up. The 'face' is the whole frame."""
    ycc = cv2.cvtColor(rgb8, cv2.COLOR_RGB2YCrCb)
    m = cv2.inRange(ycc, (30, 133, 77), (255, 180, 135))
    m = cv2.morphologyEx(m, cv2.MORPH_OPEN, np.ones((9, 9), np.uint8))
    m = cv2.morphologyEx(m, cv2.MORPH_CLOSE, np.ones((25, 25), np.uint8))
    h, w = m.shape
    return [dict(width=0.9 * max(h, w), bounds=(0, 0, w, h), skin=(m > 0).astype(np.float32))]


# ---------------------------------------------------------------------------------------------
# Today: EditRenderer.smoothSkin, ported.

TOE = 2.0 ** -8


def to_log(v):
    return (np.log2(np.maximum(v, 0) + TOE) + 14) / 16


def from_log(v):
    return np.maximum(2 ** (v * 16 - 14) - TOE, 0)


def cut_curve(band, frm, to):
    d = band - 0.5
    return d * ramp(np.abs(d) * 16, frm, to)


def joint_bilateral_upsample(small, guide, k, spatial_sigma=2.0, luma_sigma=0.06, radius=3):
    """CIEdgePreserveUpsampleFilter, approximately: each full-size pixel is the average of the
    small image's pixels round it, weighted by distance (small pixels) and by how far the guide's
    luma there is from its own."""
    H, W = guide.shape[:2]
    sh, sw = small.shape[:2]
    gl = guide @ np.array([0.2126, 0.7152, 0.0722], np.float32)
    gs = cv2.resize(gl, (sw, sh), interpolation=cv2.INTER_AREA)
    uy = (np.arange(H, dtype=np.float32) + 0.5) * sh / H - 0.5
    ux = (np.arange(W, dtype=np.float32) + 0.5) * sw / W - 0.5
    by, bx = np.floor(uy).astype(int), np.floor(ux).astype(int)
    acc = np.zeros((H, W, small.shape[2]), np.float32)
    wsum = np.zeros((H, W), np.float32)
    for dy in range(-radius + 1, radius + 1):
        iy = np.clip(by + dy, 0, sh - 1)
        wy = np.exp(-((iy - uy) ** 2) / (2 * spatial_sigma ** 2))
        for dx in range(-radius + 1, radius + 1):
            ix = np.clip(bx + dx, 0, sw - 1)
            wx = np.exp(-((ix - ux) ** 2) / (2 * spatial_sigma ** 2))
            g = gs[iy][:, ix]
            wt = wy[:, None] * wx[None, :] * np.exp(-((g - gl) ** 2) / (2 * luma_sigma ** 2))
            acc += small[iy][:, ix] * wt[..., None]
            wsum += wt
    # Where no small pixel is near the guide's luma (bright speculars: every weight underflows),
    # fall back to a plain bilinear enlargement rather than dividing by ~0.
    plain = cv2.resize(small, (W, H), interpolation=cv2.INTER_LINEAR).reshape(acc.shape)
    ok = (wsum > 1e-6)[..., None]
    return np.where(ok, acc / np.maximum(wsum, 1e-6)[..., None], plain)


def smooth_today(lin, skin, face_width, a):
    fine, coarse, wide = face_width * 0.008, face_width * 0.035, face_width * 0.12
    log = to_log(lin)
    detail = blur(log, fine) if fine >= 0.5 else log
    H, W = lin.shape[:2]
    k = max(coarse, 1)
    small = cv2.resize(blur(log, coarse * 0.5), (max(1, round(W / k)), max(1, round(H / k))), interpolation=cv2.INTER_AREA)
    low = joint_bilateral_upsample(small, lin, k)
    light_band = (detail - low).mean(2, keepdims=True) + 0.5
    m = skin[..., None]
    average = blur(log * m, wide) / (blur(m, wide) + 0.001)
    cb = detail - average
    colour_band = cb - cb.mean(2, keepdims=True) + 0.5
    cut = a * cut_curve(colour_band, 0.005, 0.04) + 0.75 * a * cut_curve(light_band, 0.05, 0.2)
    out = from_log(log - cut)
    # faceEnhance: laid over through the skin's core (shrunk by 1.5 × coarse, feathered by coarse).
    core = cv2.erode(skin, cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (2 * int(coarse * 1.5) + 1,) * 2))
    core = blur(core, coarse)[..., None]
    return out * core + lin * (1 - core)


# ---------------------------------------------------------------------------------------------
# Proposed.
#
# In stops (log2), a skin pixel is about   S = shading·(1,1,1) + melanin·M + haemoglobin·Hb + base.
# Shading (light, and the face's form) is the same in every channel, so it drops out of the
# channels' departure from their mean (the chroma plane). In that plane M and Hb are two fixed
# directions, from how much each pigment absorbs in red, green and blue (haemoglobin: green most,
# then blue, little red; melanin: blue most, falling toward red). The two are solved for per pixel.
# Starting directions, from published absorption spectra averaged over sRGB's bands; to tune
# (or estimate per face, Tsumura-style ICA) on more samples.

HB_OD = np.array([0.10, 1.00, 0.75], np.float32)
MEL_OD = np.array([0.40, 0.65, 1.00], np.float32)


def plane(v):
    s = -v  # absorbing more = fewer stops
    return s - s.mean()


HB = plane(HB_OD)
MEL = plane(MEL_OD)
# Solve chroma c (3-vector, sum 0) = h·HB + m·MEL by least squares.
_A = np.stack([HB, MEL], 1)
_PINV = np.linalg.pinv(_A).astype(np.float32)  # 2 × 3


def pigments(stops):
    c = stops - stops.mean(2, keepdims=True)
    hm = c @ _PINV.T  # H × W × 2
    return hm[..., 0], hm[..., 1]


def skin_average(x, m, sigma):
    return blur(x * m, sigma) / (blur(m, sigma) + 1e-4)


def hessian(img, sigma):
    """Scale-normalised Hessian of a single-channel image, at Gaussian scale sigma."""
    g = blur(img, sigma)
    gy, gx = np.gradient(g)
    gyy, gyx = np.gradient(gy)
    gxy, gxx = np.gradient(gx)
    s2 = sigma * sigma
    return gxx * s2, 0.5 * (gxy + gyx) * s2, gyy * s2


def spots(signal, skin, face_width, sign=+1):
    """Small round bumps of `signal` (sign +1: maxima), as a soft mask, and their strength.

    Round: both of the Hessian's eigenvalues have the bump's sign and are alike (the smaller at
    least 40 % of the larger). A crease or a shadow's edge curves one way only; broad shading
    barely curves at these sizes. Sizes from ~0.4 % to ~2 % of the face's width (σ)."""
    score = np.zeros(signal.shape, np.float32)
    radius = np.zeros(signal.shape, np.float32)
    for share in (0.004, 0.007, 0.012, 0.02):
        s = face_width * share
        if s < 0.8:
            continue
        xx, xy, yy = hessian(signal * sign, s)
        tr = xx + yy
        root = np.sqrt(((xx - yy) * 0.5) ** 2 + xy ** 2)
        l1, l2 = tr * 0.5 - root, tr * 0.5 + root  # l1 ≤ l2; a maximum has both < 0
        round_ = ramp(l2 / np.minimum(l1, -1e-6), 0.4, 0.7)  # l2/l1 in 0…1 when both negative
        strength = np.maximum(-tr, 0) * round_ * (l1 < 0) * (l2 < 0)
        better = strength > score
        score = np.where(better, strength, score)
        radius = np.where(better, s * 1.414, radius)
    # Keep only local maxima of the score as spot centres, then grow each to its radius.
    peak = (score == cv2.dilate(score, np.ones((5, 5), np.uint8))) & (score > 0)
    return score, radius, peak


def heal_mask(score, radius, peak, threshold, shape):
    H, W = shape
    m = np.zeros((H, W), np.float32)
    ys, xs = np.nonzero(peak & (score > threshold))
    for y, x in zip(ys, xs):
        r = radius[y, x] * 1.6
        a = float(ramp(score[y, x], threshold, threshold * 2.5))
        cv2.circle(m, (int(x), int(y)), max(1, int(round(r))), a, -1, lineType=cv2.LINE_AA)
    return m


def clean_skin(stops, skin, face_width):
    """The skin mask without deep holes (nostrils, a mouth's corner): anything more than 1.3 stops
    darker than the skin round it is taken out, with a margin, so the healing never reads from
    it. Glasses and hair are already out (the accessories model, as in the app)."""
    shade = stops.mean(2)
    avg = skin_average(shade, skin, face_width * 0.08)
    bad = (shade < avg - 1.3).astype(np.uint8)
    bad = cv2.dilate(bad, np.ones((3, 3), np.uint8), iterations=max(1, int(face_width * 0.01)))
    return skin * (1 - bad)


def blemishes(h, mel, shade, m, allowed, face_width, noise_gate=False):
    """Blemishes as a soft mask: patches clearly redder than the skin round them, any shape, as
    long as they're small.

    - Redder: haemoglobin's departure from the skin's average round it (2 % of the face's width)
      over 0.1, at a little above pore size (0.3 %); its strongest point 5 times the face's own
      spread of redness above its median (and over 0.16).
    - Not browner: a patch whose melanin departs more than its haemoglobin (a mole, a freckle,
      stubble) isn't one.
    - Not much darker (0.75 stops) than the skin round it: hair, holes.
    - Small: 0.5 % to 5 % of the face's width at its longest. Larger or long patches are a flush,
      a red crease or the light, left to the evening above.
    Each patch is grown by a little more than its own edge so the healing covers its halo."""
    near = face_width * 0.02
    h_out = blur(h, face_width * 0.003) - skin_average(h, m, near)
    mel_out = blur(mel, face_width * 0.003) - skin_average(mel, m, near)
    darker = skin_average(shade, m, near) - blur(shade, face_width * 0.003)
    core = (h_out > 0.1) & (h_out > np.maximum(mel_out, 0)) & (darker < 0.75) & allowed
    if noise_gate:
        # How noisy redness is right here: the spread of its finest detail (below pore size,
        # mostly sensor noise) over the skin round it, carried to the scale h_out is measured at
        # (a Gaussian of σ averages ~4πσ² pixels' worth of independent noise). A patch must stand
        # out by 4 times that, so shadows and high ISO make spots harder to find, not easier.
        fine_res = h - blur(h, 1.0)
        local = np.sqrt(skin_average(fine_res ** 2, m, face_width * 0.03))
        sig = max(face_width * 0.003, 0.5)
        core &= h_out > 4 * local / np.sqrt(4 * np.pi * sig ** 2) * 2.0
    # How much this face's redness varies anyway (robust spread over the skin a spot may be on):
    # a patch's strongest point must stand out by 5 times that, and by 0.16 at least.
    v = h_out[allowed & (m > 0.5)]
    med = float(np.median(v)) if v.size else 0.0
    sigma = 1.4826 * float(np.median(np.abs(v - med))) if v.size else 0.0
    peak_needed = max(0.16, med + 5 * sigma)
    n, labels, stats, _ = cv2.connectedComponentsWithStats(core.astype(np.uint8), connectivity=8)
    out = np.zeros(h.shape, np.float32)
    lo, hi = face_width * 0.005, face_width * 0.05
    for i in range(1, n):
        x, y, w, hgt, area = stats[i]
        if max(w, hgt) > hi or max(w, hgt) < lo:
            continue
        sel = labels[y:y + hgt, x:x + w] == i
        if h_out[y:y + hgt, x:x + w][sel].max() < peak_needed:
            continue
        # Long and thin (a crease): its area is small against its length squared.
        if area < 0.2 * max(w, hgt) ** 2 and max(w, hgt) > face_width * 0.015:
            continue
        out[y:y + hgt, x:x + w][sel] = 1
    grow = max(1, int(round(face_width * 0.005)))
    out = cv2.dilate(out, cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (2 * grow + 1,) * 2))
    return blur(out, max(1.0, face_width * 0.003))


# Brightness constants, as shares of the face's bright skin (its 85th percentile): the log toe
# 6 stops under it, the "too dark to trust" floor 3.6 stops under it. Relative, so an under- or
# overexposed picture finds the same blemishes (dark_test.py: identical down to −4 stops without
# noise; absolute constants found 53 % at −4). The bright skin, not the median: on a face half in
# shadow the median sits in the shadow, the floor drops into its noise, and false heals multiply.
REF_PERCENTILE = 85
TOE_SHARE = TOE / 0.25
FLOOR_SHARE = 0.02 / 0.25


def smooth_proposed(lin, skin, face_width, a, debug=None, avoid=None, toe=None, floor=None, noise_gate=True):
    fine = face_width * 0.008
    if toe is None or floor is None:
        bright = float(np.percentile(lin.mean(2)[skin > 0.5], REF_PERCENTILE)) if (skin > 0.5).any() else 0.25
        toe = TOE_SHARE * bright if toe is None else toe
        floor = FLOOR_SHARE * bright if floor is None else floor
    wide = face_width * 0.06
    stops = np.log2(np.maximum(lin, 0) + toe)
    m = clean_skin(stops, skin, face_width)
    h, mel = pigments(stops)

    # 1. Redness: haemoglobin's departure from the skin's own average round it, mid sizes only
    #    (finer than `fine` is pores, kept). Raised redness is taken away almost entirely, paler
    #    than average only a little (it's rarely a flaw). Only colour changes: the channels' mean
    #    (light, shading) is untouched.
    h_mid = blur(h, fine) - skin_average(h, m, wide)
    up = np.maximum(h_mid, 0)
    take = up * ramp(up, 0.03, 0.15) * 0.85 + np.minimum(h_mid, 0) * 0.2
    h_new = h - a * take
    evened = stops + ((h_new - h)[..., None] * HB)

    # 2. Blemishes: small red patches (`blemishes`) are healed: their light and colour filled in
    #    from the clean skin round them (normalised convolution), with pore-sized texture put back
    #    so they don't read as flat patches (only pores: a spot's head is coarser, and stays out).
    # Where a spot may be: well inside the skin (a mask's edge makes bumps of its own), lit
    # (deep shadow's colour is mostly noise), not across the light's own edges, not on the nose
    # tip and wings (round, red, and the face's own).
    inside = cv2.erode((skin > 0.5).astype(np.uint8), np.ones((3, 3), np.uint8), iterations=max(1, int(face_width * 0.02)))
    shade = stops.mean(2)
    s_ = blur(shade, face_width * 0.03)  # broader than a spot, so a raised spot's own relief doesn't count
    gy, gx = np.gradient(s_)
    lit = ((shade > np.log2(floor)) & (np.hypot(gx, gy) * face_width * 0.03 < 0.5)
           & (np.abs(s_ - skin_average(shade, m, face_width * 0.08)) < 0.5))
    allowed = (inside > 0) & lit
    if avoid is not None:
        allowed &= avoid < 0.5
    heal = blemishes(h, mel, shade, m, allowed, face_width, noise_gate=noise_gate)
    if debug is not None:
        debug["allowed"] = allowed
    keep = (1 - np.clip(heal * 1.5, 0, 1)) * m
    ring = max(2.0, face_width * 0.02)
    texture = evened - blur(evened, face_width * 0.003)
    filled = blur(evened * keep[..., None], ring) / (blur(keep, ring)[..., None] + 1e-4) + texture
    hw = a * heal[..., None]
    healed = evened * (1 - hw) + filled * hw
    out = np.maximum(2 ** healed - toe, 0)
    core = blur(cv2.erode(skin, np.ones((3, 3), np.uint8), iterations=max(1, int(face_width * 0.005))), face_width * 0.01)
    core = core[..., None]
    if debug is not None:
        debug["heal"] = heal
        debug["mask"] = m
    return out * core + lin * (1 - core)


# ---------------------------------------------------------------------------------------------


def crop_box(face, shape, pad=0.25):
    x0, y0, x1, y1 = face["bounds"]
    H, W = shape[:2]
    w, h = x1 - x0, y1 - y0
    return (int(max(0, x0 - w * pad)), int(max(0, y0 - h * pad)), int(min(W, x1 + w * pad)), int(min(H, y1 + h * pad)))


def save(path, lin):
    out = (linear_to_srgb(lin) * 255 + 0.5).astype(np.uint8)
    cv2.imwrite(path, cv2.cvtColor(out, cv2.COLOR_RGB2BGR), [cv2.IMWRITE_JPEG_QUALITY, 92])


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--amount", type=float, default=1.0)
    ap.add_argument("--only")
    args = ap.parse_args()
    meta = json.load(open(os.path.join(HERE, "samples.json")))
    os.makedirs(OUT, exist_ok=True)
    rows = []
    for s in meta:
        if args.only and args.only not in s["file"]:
            continue
        path = os.path.join(SAMPLES, s["file"])
        if not os.path.exists(path):
            print("missing", path, "(see README: fetch the samples)", file=sys.stderr)
            continue
        rgb8 = cv2.cvtColor(cv2.imread(path), cv2.COLOR_BGR2RGB)
        faces = face_skin(rgb8)
        found = bool(faces)
        if not faces:
            faces = colour_skin(rgb8)
        if "pick" in s:  # the face nearest a point (shares of the picture's width and height)
            px, py = s["pick"][0] * rgb8.shape[1], s["pick"][1] * rgb8.shape[0]
            face = min(faces, key=lambda f: (sum(f["bounds"][::2]) / 2 - px) ** 2 + (sum(f["bounds"][1::2]) / 2 - py) ** 2)
        else:
            face = max(faces, key=lambda f: f["width"])
        x0, y0, x1, y1 = crop_box(face, rgb8.shape)
        lin = srgb_to_linear(rgb8[y0:y1, x0:x1].astype(np.float32) / 255).astype(np.float32)
        skin = face["skin"][y0:y1, x0:x1]
        fw = face["width"]
        today = smooth_today(lin, skin, fw, args.amount)
        dbg = {}
        nose = face["nose"][y0:y1, x0:x1] if "nose" in face else None
        proposed = smooth_proposed(lin, skin, fw, args.amount, dbg, avoid=nose)
        stem = os.path.splitext(s["file"])[0]
        names = {}
        for tag, img in (("original", lin), ("today", today), ("proposed", proposed)):
            names[tag] = f"{stem}-{tag}.jpg"
            save(os.path.join(OUT, names[tag]), img)
        # Where Proposed heals spots (red), over the original, dimmed.
        over = linear_to_srgb(lin) * 0.6
        over[..., 0] = np.maximum(over[..., 0], dbg["heal"])
        names["spots"] = f"{stem}-spots.jpg"
        cv2.imwrite(os.path.join(OUT, names["spots"]), cv2.cvtColor((over * 255).astype(np.uint8), cv2.COLOR_RGB2BGR))
        # How much light (channel mean, stops) each changed: shading kept means near zero.
        def light_change(img):
            d = np.log2(img + TOE).mean(2) - np.log2(lin + TOE).mean(2)
            return float(np.abs(d)[skin > 0.5].mean())
        stats = dict(face=found, width=round(fw), today=light_change(today), proposed=light_change(proposed))
        print(stem, stats)
        rows.append((s, names, stats))
    page(rows)


def embedded(name, width=1000):
    """A picture of out/ as a data URI, at most `width` wide, so the page stands alone."""
    import base64
    img = cv2.imread(os.path.join(OUT, name))
    if img.shape[1] > width:
        img = cv2.resize(img, (width, round(img.shape[0] * width / img.shape[1])), interpolation=cv2.INTER_AREA)
    ok, buf = cv2.imencode(".jpg", img, [cv2.IMWRITE_JPEG_QUALITY, 88])
    return "data:image/jpeg;base64," + base64.b64encode(buf.tobytes()).decode()


def page(rows):
    cells = []
    for s, n, st in rows:
        cap = html.escape(f'{s["note"]}. Photo: {s["author"]}, {s["license"]}, via Wikimedia Commons ({s["commons"]}).')
        imgs = "".join(
            f'<figure><img src="{embedded(n[t])}" loading="lazy"><figcaption>{label}</figcaption></figure>'
            for t, label in (("original", "Original"), ("today", f"Today (light moved {st['today']:.3f} stops on average)"),
                             ("proposed", f"Proposed (light moved {st['proposed']:.3f} stops)"), ("spots", "Proposed: spots it heals"))
        )
        cells.append(f'<section><h2>{html.escape(s["file"])}</h2><p>{cap}</p><div class="row">{imgs}</div></section>')
    doc = f"""<!DOCTYPE html><html><head><meta charset="utf-8"><title>Skin smoothing prototype</title>
<style>
body{{font:14px/1.4 -apple-system,system-ui,sans-serif;margin:24px;background:#111;color:#ddd}}
h2{{font-size:15px;margin:28px 0 4px}} p{{margin:0 0 8px;color:#999}}
.row{{display:grid;grid-template-columns:repeat(4,1fr);gap:8px}}
figure{{margin:0}} img{{width:100%;display:block;cursor:zoom-in}} figcaption{{font-size:12px;color:#aaa;padding:4px 0}}
img.big{{position:fixed;inset:0;width:100vw;height:100vh;object-fit:contain;background:#000;z-index:9;cursor:zoom-out}}
</style></head><body>
<h1>Skin smoothing: today vs proposed (amount 1)</h1>
<p>Click a picture to see it full size. "Light moved" is the average change in each skin pixel's brightness (stops): a measure of how much shading was touched.</p>
{''.join(cells)}
<script>document.querySelectorAll('img').forEach(i=>i.onclick=()=>i.classList.toggle('big'))</script>
</body></html>"""
    with open(os.path.join(OUT, "index.html"), "w") as f:
        f.write(doc)


if __name__ == "__main__":
    main()
