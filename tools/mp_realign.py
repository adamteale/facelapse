#!/usr/bin/env python3
"""Realign S3 frontal-tier renders to the canonical eye line (MediaPipe).

The LivePortrait pasteback preserves the source framing but pose retargeting
physically moves the face inside the frame (measured 2026-10-09 on one person's
tier: eye-midpoint off canonical p50 ~57px, 80% downward, tails ~160px).
Vision landmarks on these renders are
too noisy to correct by (constant ~1-inter-eye errors), MediaPipe is not:
eye-line roll p50 0.30° on renders vs 0.25° on real photos, 0 side swaps.

For every image this script:
  1. detects a face (MediaPipe FaceLandmarker, 478-pt with iris),
  2. takes iris-eye centers (corner-eye fallback), assignment-agnostic,
  3. gates the measurement for plausibility (a bad measure would warp the
     crop somewhere worse than no warp):
       |roll| ≤ 10°           (renders are near-frontal, near-zero roll)
       inter-eye 0.65–1.45 ×  canonical (122.88px at 512)
       off-target  ≤ 200px
  4. fits a 2-point similarity (rotation + uniform scale + translation —
     no distortion, FaceAligner-class rigid eye pinning) onto the canonical
     eye positions L(0.38, 0.45) R(0.62, 0.45) and warps in place,
  5. skips files already aligned (off ≤ 4px and |roll| ≤ 1.5°) so re-runs
     and resumed harvests never double-warp.

Usage:
  mp_realign.py <dir>                 # every *.jpg in dir (staging)
  mp_realign.py --list <list.txt>     # one image path per line (tier pass)
  mp_realign.py --list <l> --dense-root <dir>   # also dump 468-pt dense
      MediaPipe landmark sidecars (<uuid>.dense.json under dir/<shard>/)
      for the morph mesh; no warping is implied by --dense alone
  mp_realign.py --dense-only --list <l> --dense-root <dir>   # measure + dump, never warp
Options: --model <task> --size 512 --quality 90
Output: one JSON object on stdout:
  {"n": int, "ok": int, "already": int, "fail": int,
   "results": [{"file":…, "uuid":…, "status": "ok|already|fail",
                "reason"?:…, "off_px"?:…, "roll_deg"?:…, "scale"?:…}]}
"""
import json
import math
import os
import sys

import cv2
import numpy as np
import mediapipe as mp

import tool_paths

DEFAULT_MODEL = tool_paths.FACE_MODEL

SIZE = 512.0
TARGET_L = np.array([0.38 * SIZE, 0.45 * SIZE])
TARGET_R = np.array([0.62 * SIZE, 0.45 * SIZE])
CANON_INTER_EYE = float(np.linalg.norm(TARGET_R - TARGET_L))  # 122.88

GATE_ROLL_DEG = 25.0
GATE_ROLL_AGREE_DEG = 2.0   # iris vs corner roll must agree this closely
# Scale band — RELATIVE to each render's own source crop (2026-10-12):
# frontalization itself widens the projected inter-eye by 1/cos(turn): a
# 40°-turned face frontalizes to ~1.3–1.45× its source inter-eye, so the
# old fixed 0.65–1.45×canonical band rejected exactly the strong turns
# the pass exists for (one batch of new photos: 14/25 scale-rejected).
# The warp's similarity fit normalizes scale anyway; the band only has to
# reject garbage renders. Fallback band (source unmeasurable) is absolute.
GATE_REL_SCALE_MIN = 0.5    # × source inter-eye
GATE_REL_SCALE_MAX = 2.0
GATE_SCALE_MIN = 0.65       # × canonical, when no source inter-eye known
GATE_SCALE_MAX = 1.45
GATE_OFF_MAX = 200.0
ALREADY_OFF_PX = 4.0

# MediaPipe FaceMesh indices.
IRIS = {"L": 468, "R": 473}          # iris centers (refined landmarks)
CORNERS = {"L": (33, 133), "R": (362, 263)}  # eye corner means


def parse_args(argv):
    args = {"model": DEFAULT_MODEL, "size": SIZE, "quality": 90,
            "dense_root": None, "dense_only": False,
            "raw_root": os.path.expanduser(
                "~/Library/Application Support/Facelapse/cache/raw")}
    pos = []
    i = 0
    while i < len(argv):
        a = argv[i]
        if a == "--model":
            args["model"] = argv[i + 1]; i += 2
        elif a == "--size":
            args["size"] = float(argv[i + 1]); i += 2
        elif a == "--quality":
            args["quality"] = int(argv[i + 1]); i += 2
        elif a == "--dense-root":
            args["dense_root"] = argv[i + 1]; i += 2
        elif a == "--dense-only":
            args["dense_only"] = True; i += 1
        elif a == "--raw-root":
            args["raw_root"] = argv[i + 1]; i += 2
        elif a == "--list":
            pos.append(("list", argv[i + 1])); i += 2
        else:
            pos.append(("dir", a)); i += 1
    return args, pos


def collect_images(pos):
    files = []
    for kind, p in pos:
        if kind == "list":
            with open(p) as f:
                files += [l.strip() for l in f if l.strip()]
        else:
            for name in sorted(os.listdir(p)):
                if name.lower().endswith(".jpg"):
                    files.append(os.path.join(p, name))
    return files


def eye_geometry(pts):
    """Iris centers with corner-mean fallback; per-side measure kind.
    Both measures are always returned when available — the gates use the
    better of the two (iris roll carries a small per-face bias on some
    renders; see the ALREADY skip note below)."""
    out = {}
    kind = {}
    for side in ("L", "R"):
        if len(pts) > IRIS[side]:
            out[side] = np.array([pts[IRIS[side]].x * SIZE, pts[IRIS[side]].y * SIZE])
            kind[side] = "iris"
        else:
            a, b = CORNERS[side]
            if len(pts) <= max(a, b):
                return None, None
            out[side] = np.array(
                [(pts[a].x + pts[b].x) / 2 * SIZE, (pts[a].y + pts[b].y) / 2 * SIZE])
            kind[side] = "corner"
    corners = {}
    for side in ("L", "R"):
        a, b = CORNERS[side]
        if len(pts) > max(a, b):
            corners[side] = np.array(
                [(pts[a].x + pts[b].x) / 2 * SIZE, (pts[a].y + pts[b].y) / 2 * SIZE])
    return out, {"kind": kind, "corners": corners}


def min_assignment(meas, target_l, target_r):
    """Distance of a measured L/R pair to target pair, trying both label
    assignments (detector side labels can swap on re-rendered faces)."""
    d_direct = np.linalg.norm(meas["L"] - target_l) + np.linalg.norm(meas["R"] - target_r)
    d_swap = np.linalg.norm(meas["L"] - target_r) + np.linalg.norm(meas["R"] - target_l)
    if d_direct <= d_swap:
        return d_direct / 2, False
    return d_swap / 2, True


def uuid_of(path):
    """Face UUID from a staged/tier filename. Harvest staging names are
    '<uuid>--<driving>.jpg'; tier files are '<uuid>.jpg' — take the first
    '--' component, then strip any extension."""
    base = os.path.basename(path)
    return base.split("--")[0].split(".")[0]


def raw_path_for(uuid, raw_root):
    """Source raw crop for a staged render (cache sharding convention)."""
    return os.path.join(raw_root, uuid[0], uuid + ".jpg")


def source_inter_eye(uuid, raw_root, landmarker, memo):
    """Inter-eye of the render's source raw crop — the scale the render
    inherits (plus the 1/cos(turn) frontalization inflation). None when
    the source is missing or unreadable."""
    if uuid in memo:
        return memo[uuid]
    out = None
    src = raw_path_for(uuid, raw_root)
    if os.path.exists(src):
        img = cv2.imread(src)
        if img is not None:
            h, w = img.shape[:2]
            rgb = cv2.cvtColor(img, cv2.COLOR_BGR2RGB)
            res = landmarker.detect(
                mp.Image(image_format=mp.ImageFormat.SRGB, data=rgb))
            if res.face_landmarks:
                pts = res.face_landmarks[0]
                eyes, _ = eye_geometry(pts)
                if eyes is not None:
                    out = float(np.linalg.norm(eyes["R"] - eyes["L"]))
    memo[uuid] = out
    return out


def write_dense(path, uuid, pts, dense_root):
    """Dump the dense morph-geometry sidecar: MediaPipe points 0..467
    (478 minus the two 5-pt iris sets — iris must not warp with the eye)
    in crop-pixel space y-down. Written to <dense_root>/<shard>/<uuid>.dense.json."""
    coords = [[p.x * SIZE, p.y * SIZE] for p in pts[:468]]
    shard = os.path.join(dense_root, uuid[0])
    os.makedirs(shard, exist_ok=True)
    out = os.path.join(shard, uuid + ".dense.json")
    with open(out, "w") as f:
        json.dump({"points": coords, "source": "mediapipe-468"}, f)
    return out


def realign_image(path, landmarker, quality, args=None):
    """Returns one result dict; rewrites `path` in place on success."""
    uuid = uuid_of(path)
    img = cv2.imread(path)
    if img is None:
        return {"file": path, "uuid": uuid, "status": "fail", "reason": "unreadable"}
    rgb = cv2.cvtColor(img, cv2.COLOR_BGR2RGB)
    result = landmarker.detect(
        mp.Image(image_format=mp.ImageFormat.SRGB, data=rgb))
    if not result.face_landmarks:
        return {"file": path, "uuid": uuid, "status": "fail", "reason": "no-face"}
    pts = result.face_landmarks[0]
    eyes, geom = eye_geometry(pts)

    # Dense morph-geometry sidecar (independent of the realign gates — the
    # correspondence is valid whenever the face is detected at all).
    if args is not None and args.get("dense_root"):
        try:
            write_dense(path, uuid, pts, args["dense_root"])
        except Exception:
            pass  # dense is best-effort; never fail the pass over it

    if args is not None and args.get("dense_only"):
        return {"file": path, "uuid": uuid, "status": "already",
                "off_px": 0.0, "roll_deg": 0.0}

    if eyes is None:
        return {"file": path, "uuid": uuid, "status": "fail", "reason": "no-eyes"}

    # Assignment-agnostic: map measured pair onto targets, de-mirroring any
    # label swap by swapping the measured pair before the fit.
    off, swapped = min_assignment(eyes, TARGET_L, TARGET_R)
    meas = {"L": eyes["R"], "R": eyes["L"]} if swapped else eyes

    inter = float(np.linalg.norm(meas["R"] - meas["L"]))
    scale = inter / CANON_INTER_EYE
    v = meas["R"] - meas["L"]
    roll = math.degrees(math.atan2(v[1], v[0]))

    # Roll gating: the hard-pose tail legitimately renders with real head
    # roll (measured range on one person's photos: −21.6°…+16.5°), and a rolled
    # render is perfectly fixable by the same rigid warp — that is just
    # FaceAligner-style levelling. What we must NOT trust is a measurement
    # where the two instruments DISAGREE (detector locking onto different
    # features). So: fail on disagreement (|iris−corner| > 2°) or magnitude
    # beyond 25°; otherwise de-roll with the iris measure (corner fallback
    # when iris is missing, gate on corner alone then — no agreement check
    # possible).
    corner_roll = None
    if geom["corners"].get("L") is not None and geom["corners"].get("R") is not None:
        cv_ = geom["corners"]["R"] - geom["corners"]["L"]
        corner_roll = math.degrees(math.atan2(cv_[1], cv_[0]))
    if corner_roll is not None:
        if abs(roll - corner_roll) > GATE_ROLL_AGREE_DEG:
            return {"file": path, "uuid": uuid, "status": "fail", "reason": "roll-disagree",
                    "off_px": round(off, 1), "roll_deg": round(roll, 2)}
        if max(abs(roll), abs(corner_roll)) > GATE_ROLL_DEG:
            return {"file": path, "uuid": uuid, "status": "fail", "reason": "roll",
                    "off_px": round(off, 1), "roll_deg": round(roll, 2)}
    elif abs(roll) > GATE_ROLL_DEG:
        return {"file": path, "uuid": uuid, "status": "fail", "reason": "roll",
                "off_px": round(off, 1), "roll_deg": round(roll, 2)}
    scale_lo, scale_hi = (GATE_SCALE_MIN * CANON_INTER_EYE,
                          GATE_SCALE_MAX * CANON_INTER_EYE)
    if args is not None and args.get("raw_root"):
        s_ie = source_inter_eye(uuid, args["raw_root"], landmarker,
                                args.setdefault("_src_memo", {}))
        if s_ie:
            scale_lo, scale_hi = (GATE_REL_SCALE_MIN * s_ie,
                                  GATE_REL_SCALE_MAX * s_ie)
    if not (scale_lo <= inter <= scale_hi):
        return {"file": path, "uuid": uuid, "status": "fail", "reason": "scale",
                "off_px": round(off, 1), "roll_deg": round(roll, 2),
                "scale": round(scale, 3)}
    if off > GATE_OFF_MAX:
        return {"file": path, "uuid": uuid, "status": "fail", "reason": "off",
                "off_px": round(off, 1), "roll_deg": round(roll, 2)}
    # Skip on POSITION alone: a persistent iris-roll measurement bias must
    # not re-warp an in-position crop every pass (rotation would compound).
    # A genuinely rolled crop pushes its eye positions off-target well past
    # this threshold (~1.6px per degree at canonical inter-eye), so real
    # roll still gets corrected.
    if off <= ALREADY_OFF_PX:
        return {"file": path, "uuid": uuid, "status": "already",
                "off_px": round(off, 1), "roll_deg": round(roll, 2)}

    src = np.float32([meas["L"], meas["R"]]).reshape(2, 1, 2)
    dst = np.float32([TARGET_L, TARGET_R]).reshape(2, 1, 2)
    m, _ = cv2.estimateAffinePartial2D(src, dst)
    if m is None:
        return {"file": path, "uuid": uuid, "status": "fail", "reason": "fit"}
    warped = cv2.warpAffine(img, m, (int(SIZE), int(SIZE)),
                            flags=cv2.INTER_LINEAR,
                            borderMode=cv2.BORDER_REFLECT)
    ok = cv2.imwrite(path, warped, [cv2.IMWRITE_JPEG_QUALITY, quality])
    if not ok:
        return {"file": path, "uuid": uuid, "status": "fail", "reason": "write"}
    return {"file": path, "uuid": uuid, "status": "ok",
            "off_px": round(off, 1), "roll_deg": round(roll, 2),
            "scale": round(scale, 3)}


def main():
    from mediapipe.tasks import python as mp_tasks
    from mediapipe.tasks.python.vision import FaceLandmarker, FaceLandmarkerOptions, RunningMode

    args, pos = parse_args(sys.argv[1:])
    files = collect_images(pos)
    results = []
    opts = FaceLandmarkerOptions(
        base_options=mp_tasks.BaseOptions(model_asset_path=args["model"]),
        running_mode=RunningMode.IMAGE, num_faces=1)
    with FaceLandmarker.create_from_options(opts) as lm:
        for path in files:
            try:
                results.append(realign_image(path, lm, args["quality"], args))
            except Exception as exc:  # never let one image kill the batch
                results.append({"file": path,
                                "uuid": uuid_of(path),
                                "status": "fail", "reason": f"exc:{exc}"})
    counts = {"ok": 0, "already": 0, "fail": 0}
    for r in results:
        counts[r["status"]] += 1
    print(json.dumps({
        "n": len(results), **counts,
        "model": args["model"], "size": args["size"],
        "results": results,
    }))


if __name__ == "__main__":
    main()
