#!/usr/bin/env python3
"""Canonical-view last-try diagnostics (2026-10-10).

The canonical bake piecewise-affine-warps every frontal crop's 468 dense
landmarks ONTO the person template, so landmark geometry should be locked
EXACTLY. If canonical view still shimmers, the residual is one of:

  A. geometry not actually locked  (warp/measurement bug — fixable)
  B. expression smear              (mouth texture smeared into median shape)
  C. lighting flicker              (illumination changes; 2D-fixable via gain)
  D. mesh-boundary seam            (warped face over unwarped background)

This tool measures A (per-region landmark residual on CANONICAL pixels vs the
saved person template), B (mouth-vs-eye Laplacian sharpness ratio, canonical
vs frontal — smear lowers the mouth ratio), C (face-core/cheek/forehead luma
series over the chronological sample, in stops).

Usage:
  canonical_check.py --pk 12 [--sample 96] [--json OUT]

Reads: ~/Library/Application Support/Facelapse/index/Photos.sqlite (+wal/shm,
copied to /tmp first — never open the live library), cache tiers,
cache/raw/canonical-template-<pk>.json.
"""
import argparse
import json
import math
import os
import shutil
import sqlite3
import stat
import tempfile

import cv2
import numpy as np

import tool_paths

HOME = os.path.expanduser("~")
INDEX_DB = os.path.join(
    HOME, "Library/Application Support/Facelapse/index/Photos.sqlite")
CACHE = os.path.join(
    HOME, "Library/Application Support/Facelapse/cache")
MODEL = tool_paths.FACE_MODEL
SIZE = 512.0

# MediaPipe FaceMesh 468-pt region indices (standard layout).
REGIONS = {
    "eye_L": [33, 7, 163, 144, 145, 153, 154, 155, 133, 173, 157, 158, 159, 160, 161, 246],
    "eye_R": [362, 398, 384, 385, 386, 387, 388, 466, 263, 249, 390, 373, 374, 380, 381, 382],
    "brows": [70, 63, 105, 66, 107, 46, 53, 52, 65, 55, 285, 295, 282, 283, 276, 300, 293, 334, 296, 336],
    "nose": [168, 6, 197, 195, 5, 4, 1, 19, 94, 2, 164, 0, 13],
    "mouth_outer": [61, 185, 40, 39, 37, 0, 267, 269, 270, 409, 291, 375, 321, 405, 314, 17, 84, 181, 91, 146],
    "mouth_inner": [78, 191, 80, 81, 82, 13, 312, 311, 310, 415, 308, 324, 318, 402, 317, 14, 87, 178, 88, 95],
    "oval": [10, 338, 297, 332, 284, 251, 389, 356, 454, 323, 361, 288, 397, 365, 379, 378, 400, 377,
             152, 148, 176, 149, 150, 136, 172, 58, 132, 93, 234, 127, 162, 21, 54, 103, 67, 109],
}
ALL_REGION_PTS = sorted({i for idxs in REGIONS.values() for i in idxs})

EYE_L_CORNER, EYE_R_CORNER = 33, 362   # for inter-eye / core geometry
TMOUTH = [61, 291, 0, 17, 13, 78, 308]  # template ROI anchors (mouth)
TEYE = [33, 133, 362, 263, 159, 386]    # template ROI anchors (eyes)


def copy_db():
    tmp = tempfile.mkdtemp(prefix="facelapse-canondiag-")
    for ext in ("", "-wal", "-shm"):
        src = INDEX_DB + ext
        if os.path.exists(src):
            shutil.copy2(src, os.path.join(tmp, "Photos.sqlite" + ext))
            os.chmod(os.path.join(tmp, "Photos.sqlite" + ext),
                     stat.S_IRUSR | stat.S_IWUSR)
    return os.path.join(tmp, "Photos.sqlite")


def chronological_frames(pk):
    db = copy_db()
    con = sqlite3.connect(f"file:{db}?mode=ro", uri=True)
    rows = con.execute(
        """SELECT f.ZUUID, s.ZDATECREATED + 978307200
           FROM ZDETECTEDFACE f JOIN ZASSET s ON f.ZASSETFORFACE = s.Z_PK
           WHERE f.ZPERSONFORFACE = ? AND f.ZISINTRASH != 1 AND s.ZHIDDEN != 1
           ORDER BY 2""", (pk,)).fetchall()
    con.close()
    return rows


def tier_path(tier, uuid):
    return os.path.join(CACHE, tier, uuid[0], uuid + ".jpg")


def strat_sample(frames, n):
    if len(frames) <= n:
        return frames
    lo, hi = int(len(frames) * 0.05), int(len(frames) * 0.95)
    span = hi - lo
    idxs = sorted({lo + round(i * (span - 1) / (n - 1)) for i in range(n)})
    return [frames[i] for i in idxs]


def detect(lm, path):
    img = cv2.imread(path)
    if img is None:
        return None, None
    rgb = cv2.cvtColor(img, cv2.COLOR_BGR2RGB)
    res = lm.detect(__import__("mediapipe", fromlist=["Image"]).Image(
        image_format=__import__("mediapipe", fromlist=["ImageFormat"]).ImageFormat.SRGB,
        data=rgb))
    if not res.face_landmarks:
        return None, None
    pts = np.array([[p.x * SIZE, p.y * SIZE] for p in res.face_landmarks[0][:468]])
    return pts, img


def lap_var(gray, roi):
    x0, y0, x1, y1 = [int(v) for v in roi]
    x0, y0 = max(x0, 0), max(y0, 0)
    h, w = gray.shape
    x1, y1 = min(x1, w), min(y1, h)
    if x1 - x0 < 8 or y1 - y0 < 8:
        return None
    patch = gray[y0:y1, x0:x1]
    return float(cv2.Laplacian(patch, cv2.CV_64F).var())


def main():
    from mediapipe.tasks import python as mp_tasks
    from mediapipe.tasks.python.vision import FaceLandmarker, FaceLandmarkerOptions, RunningMode

    ap = argparse.ArgumentParser()
    ap.add_argument("--pk", type=int, required=True)
    ap.add_argument("--sample", type=int, default=96)
    ap.add_argument("--json", default="/tmp/facelapse/canonical-lasttry/diag.json")
    a = ap.parse_args()

    tpath = os.path.join(CACHE, "raw", f"canonical-template-{a.pk}.json")
    template = np.array(json.load(open(tpath))["points"], dtype=float)
    inter = float(np.linalg.norm(template[EYE_R_CORNER] - template[EYE_L_CORNER]))
    eye_mid = (template[EYE_L_CORNER] + template[EYE_R_CORNER]) / 2

    # ROI boxes from the TEMPLATE (fixed across frames, scene-invariant ratios).
    def bbox(idxs, pad=1.4):
        p = template[idxs]
        c = p.mean(axis=0)
        r = np.linalg.norm(p - c, axis=1).max() * pad
        return (c[0] - r, c[1] - r, c[0] + r, c[1] + r)
    mouth_roi = bbox(TMOUTH)
    eye_roi = bbox(TEYE)

    frames = [(u, d) for (u, d) in chronological_frames(a.pk)
              if os.path.exists(tier_path("canonical", u))]
    sample = strat_sample(frames, a.sample)
    print(f"person {a.pk}: {len(frames)} canonical-covered frames, sampling {len(sample)}")

    # luma patches: core circle + cheeks + forehead, in template space
    cheek_dx = inter * 0.75
    patches = {
        "core": ("circle", eye_mid, inter * 1.15),
        "cheek_L": ("box", (eye_mid[0] - cheek_dx, eye_mid[1] + inter * 0.55), inter * 0.45),
        "cheek_R": ("box", (eye_mid[0] + cheek_dx, eye_mid[1] + inter * 0.55), inter * 0.45),
        "forehead": ("box", (eye_mid[0], eye_mid[1] - inter * 0.75), inter * 0.45),
    }

    opts = FaceLandmarkerOptions(
        base_options=mp_tasks.BaseOptions(model_asset_path=MODEL),
        running_mode=RunningMode.IMAGE, num_faces=1)
    rows = []
    with FaceLandmarker.create_from_options(opts) as lm:
        for uuid, date in sample:
            row = {"uuid": uuid, "date": date}
            for tier in ("canonical", "frontal", "even"):
                p = tier_path(tier, uuid)
                if not os.path.exists(p):
                    row[tier] = None
                    continue
                pts, img = detect(lm, p)
                if pts is None:
                    row[tier] = {"status": "no-face"}
                    continue
                gray = cv2.cvtColor(img, cv2.COLOR_BGR2GRAY)
                d = np.linalg.norm(pts - template, axis=1)
                entry = {"status": "ok"}
                for name, idxs in REGIONS.items():
                    entry[f"res_{name}"] = round(float(d[idxs].mean()), 2)
                entry["res_global_p50"] = round(float(np.percentile(d, 50)), 2)
                entry["res_global_p90"] = round(float(np.percentile(d, 90)), 2)
                mv, ev = lap_var(gray, mouth_roi), lap_var(gray, eye_roi)
                entry["sharp_mouth"] = round(mv, 1) if mv else None
                entry["sharp_eye"] = round(ev, 1) if ev else None
                entry["smear_ratio"] = round(mv / ev, 3) if mv and ev else None
                luma = {}
                for pname, (kind, c, r) in patches.items():
                    if kind == "circle":
                        m = np.zeros(gray.shape, np.uint8)
                        cv2.circle(m, (int(c[0]), int(c[1])), int(r), 255, -1)
                        val = cv2.mean(gray, mask=m)[0]
                    else:
                        val = float(gray[int(c[1] - r):int(c[1] + r),
                                         int(c[0] - r):int(c[0] + r)].mean())
                    luma[pname] = round(val, 1)
                entry["luma"] = luma
                row[tier] = entry
            rows.append(row)

    def series(tier, fn):
        vals = [fn(r[tier]) for r in rows if r.get(tier) and r[tier].get("status") == "ok"]
        return vals

    def stops(vals):
        vals = [v for v in vals if v and v > 0]
        if len(vals) < 3:
            return None
        return round(float(math.log2(max(vals) / min(vals))), 2)

    summary = {}
    for tier in ("canonical", "frontal", "even"):
        ok = [r[tier] for r in rows if r.get(tier) and r[tier].get("status") == "ok"]
        if not ok:
            continue
        s = {"n_ok": len(ok)}
        for name in REGIONS:
            vals = [e[f"res_{name}"] for e in ok]
            s[f"res_{name}_p50"] = round(float(np.percentile(vals, 50)), 2)
        g = [e["res_global_p50"] for e in ok]
        s["res_global_p50_of_p50"] = round(float(np.percentile(g, 50)), 2)
        s["res_global_p90_of_p50"] = round(float(np.percentile(g, 90)), 2)
        sr = [e["smear_ratio"] for e in ok if e.get("smear_ratio")]
        s["smear_ratio_p50"] = round(float(np.percentile(sr, 50)), 3) if sr else None
        for pname in patches:
            s[f"luma_range_stops_{pname}"] = stops([e["luma"][pname] for e in ok])
        cl = [e["luma"]["cheek_L"] for e in ok]
        cr = [e["luma"]["cheek_R"] for e in ok]
        ratios = [l / r_ for l, r_ in zip(cl, cr) if l > 0 and r_ > 0]
        s["cheek_LR_ratio_range"] = (round(min(ratios), 2), round(max(ratios), 2)) if ratios else None
        summary[tier] = s

    os.makedirs(os.path.dirname(a.json), exist_ok=True)
    json.dump({"pk": a.pk, "template": tpath, "summary": summary, "rows": rows},
              open(a.json, "w"), indent=1)
    print(json.dumps(summary, indent=2))
    print(f"\nwrote {a.json}")


if __name__ == "__main__":
    main()
