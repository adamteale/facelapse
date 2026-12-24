#!/usr/bin/env python3
"""The `even` pass: luminance/color consistency across the timelapse.

For every frontal-tier crop (chronological), measure face-hull Lab stats,
then retarget its tone curve toward the LOCAL timeline median (±W frames) —
within-session noise (flash, white-balance misses) cancels; era character
survives as gentle drift. The 2026-10-10 design:

  1. face hull from the dense 468-pt sidecar (eroded 8px to stay inside
     the face — no background/hair dilution of the statistics),
  2. L percentiles p5/p25/p50/p75/p95 inside the hull; piecewise-linear
     monotone LUT (0 and 255 anchored) source→reference,
  3. a/b: mean shift toward reference, capped (±6), SKIPPED for
     monochrome frames (saturation guard — B&W eras must stay B&W),
  4. clamps: LUT deviation from identity ≤ 32·strength L-units, LUT
     smoothed (5-tap) to avoid kinks,
  5. resumable bake into cache/even/<shard>/<uuid>.jpg (q90).

Usage:
  even_pass.py --pk 12 [--window 10] [--strength 1.0] [--force] [--limit N]
Output: JSON summary on stdout (per-frame L50 shift distribution, bw count).
"""
import argparse
import json
import os
import shutil
import sqlite3
import stat
import tempfile

import cv2
import numpy as np

HOME = os.path.expanduser("~")
INDEX_DB = os.path.join(HOME, "Library/Application Support/Facelapse/index/Photos.sqlite")
CACHE = os.path.join(HOME, "Library/Application Support/Facelapse/cache")

PCTL = [5, 25, 50, 75, 95]
AB_CAP = 6.0          # max a/b mean shift toward reference (Lab units)
SAT_BW_THRESHOLD = 10.0   # mean HSV-S below this = monochrome frame


def copy_db():
    tmp = tempfile.mkdtemp(prefix="facelapse-even-")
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


def hull_mask(shape, pts):
    m = np.zeros(shape[:2], np.uint8)
    hull = cv2.convexHull(pts.astype(np.int32))
    cv2.fillConvexPoly(m, hull, 255)
    k = cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (17, 17))
    return cv2.erode(m, k)


def frame_stats(img, mask):
    """L percentiles, a/b means, saturation mean inside the hull mask."""
    lab = cv2.cvtColor(img, cv2.COLOR_BGR2Lab)
    L, a, b = lab[..., 0], lab[..., 1], lab[..., 2]
    sel = mask > 0
    Lv = L[sel]
    if Lv.size < 500:
        return None
    p = np.percentile(Lv, PCTL)
    hsv = cv2.cvtColor(img, cv2.COLOR_BGR2HSV)
    return {
        "pct": [float(x) for x in p],
        "ab": [float(a[sel].mean()), float(b[sel].mean())],
        "sat": float(hsv[..., 1][sel].mean()),
    }


def build_lut(src_pct, ref_pct, strength):
    """Monotone 256-entry LUT mapping src L percentiles onto ref's."""
    xs = np.concatenate([[0], np.array(src_pct), [255]]).astype(float)
    ys = np.concatenate([[0], np.array(ref_pct), [255]]).astype(float)
    # enforce monotone targets, then sample the piecewise-linear map
    ys = np.maximum.accumulate(ys)
    x = np.arange(256, dtype=float)
    lut = np.interp(x, xs, ys)
    # blend toward identity by strength, then cap the deviation
    lut = x + (lut - x) * strength
    cap = 32.0 * strength
    lut = np.clip(lut, x - cap, x + cap)
    # smooth kinks, re-anchor endpoints, re-impose monotonicity
    k = np.ones(5) / 5.0
    lut = np.convolve(np.pad(lut, 2, mode="edge"), k, mode="valid")
    lut[0], lut[255] = 0.0, 255.0
    return np.maximum.accumulate(lut).astype(np.float32)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--pk", type=int, required=True)
    ap.add_argument("--window", type=int, default=10)
    ap.add_argument("--strength", type=float, default=1.0)
    ap.add_argument("--force", action="store_true")
    ap.add_argument("--limit", type=int, default=0)
    a = ap.parse_args()

    frames = []
    for uuid, date in chronological_frames(a.pk):
        fp = os.path.join(CACHE, "frontal", uuid[0], uuid + ".jpg")
        dp = os.path.join(CACHE, "raw", uuid[0], uuid + ".dense.json")
        ep = os.path.join(CACHE, "even", uuid[0], uuid + ".jpg")
        if os.path.exists(fp) and os.path.exists(dp):
            if not a.force and os.path.exists(ep):
                continue
            frames.append((uuid, date, fp, dp, ep))
    if a.limit:
        frames = frames[:a.limit]
    print(f"person {a.pk}: {len(frames)} frames to even", flush=True)

    # pass 1: stats
    entries = []
    for uuid, date, fp, dp, ep in frames:
        img = cv2.imread(fp)
        if img is None:
            continue
        try:
            pts = np.array(json.load(open(dp))["points"], dtype=np.float32)
        except Exception:
            continue
        st = frame_stats(img, hull_mask(img.shape, pts))
        if st is None:
            continue
        entries.append({"uuid": uuid, "ep": ep, "img_shape": img.shape, **st})
    print(f"stats: {len(entries)} frames measured", flush=True)

    # pass 2: local-median reference + bake
    n = len(entries)
    shifts = []
    bw_count = 0
    baked = 0
    for i, e in enumerate(entries):
        lo, hi = max(0, i - a.window), min(n, i + a.window + 1)
        neigh = entries[lo:hi]
        ref_pct = np.median([m["pct"] for m in neigh], axis=0)
        ref_ab = np.median([m["ab"] for m in neigh], axis=0)
        is_bw = e["sat"] < SAT_BW_THRESHOLD
        bw_count += int(is_bw)
        img = cv2.imread(os.path.join(CACHE, "frontal", e["uuid"][0], e["uuid"] + ".jpg"))
        if img is None:
            continue
        lab = cv2.cvtColor(img, cv2.COLOR_BGR2Lab).astype(np.float32)
        lut = build_lut(np.array(e["pct"]), ref_pct, a.strength)
        shifts.append(float(lut[np.clip(round(e["pct"][2]), 0, 255)] - e["pct"][2]))
        lab[..., 0] = lut[np.clip(lab[..., 0].astype(int), 0, 255)]
        if not is_bw:
            d = np.clip(ref_ab - np.array(e["ab"]), -AB_CAP, AB_CAP) * a.strength
            lab[..., 1] += d[0]
            lab[..., 2] += d[1]
        out = cv2.cvtColor(np.clip(lab, 0, 255).astype(np.uint8), cv2.COLOR_Lab2BGR)
        os.makedirs(os.path.dirname(e["ep"]), exist_ok=True)
        cv2.imwrite(e["ep"], out, [cv2.IMWRITE_JPEG_QUALITY, 90])
        baked += 1
        if baked % 400 == 0:
            print(f"  {baked}/{n}", flush=True)

    if shifts:
        s = np.array(shifts)
        print(json.dumps({
            "baked": baked, "bw_frames": bw_count,
            "L50_shift_px": {"p50": round(float(np.percentile(abs(s), 50)), 2),
                              "p90": round(float(np.percentile(abs(s), 90)), 2),
                              "max": round(float(abs(s).max()), 2)},
        }))
    else:
        print(json.dumps({"baked": 0, "bw_frames": 0}))


if __name__ == "__main__":
    main()
