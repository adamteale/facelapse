#!/usr/bin/env python3
"""Strangeness gate (V3): score each frame's dense landmarks against the
person median template. Frames whose measured geometry deviates most are
the ones whose frontal renders look "strange" (LivePortrait artifacts that
passed the harvest gates) — the player can demote them to even/raw.

Score: mean L2 distance (px) between the frame's 468-pt dense set and the
person's canonical template (median). Also reports inter-eye distance ratio
(scale sanity). Writes:
  cache/raw/strangeness-<pk>.json   {"scores": {uuid: mean_px}, "p50":…, "p95":…}
  /tmp/facelapse/strangeness/index.html   worst-24 + best-8 calibration sheet

Usage: strangeness.py --pk 12
"""
import argparse
import datetime
import json
import math
import os
import shutil
import sqlite3
import stat
import tempfile

import cv2
import numpy as np

HOME = os.path.expanduser("~")
CACHE = os.path.join(HOME, "Library/Application Support/Facelapse/cache")
OUT = "/tmp/facelapse/strangeness"   # per-person sheets land in OUT/<pk>/


def chronological_frames(pk):
    tmp = tempfile.mkdtemp(prefix="strangeness-")
    for ext in ("", "-wal", "-shm"):
        src = os.path.join(HOME, "Library/Application Support/Facelapse/index/Photos.sqlite") + ext
        if os.path.exists(src):
            shutil.copy2(src, tmp + "/p.sqlite" + ext)
            os.chmod(tmp + "/p.sqlite" + ext, stat.S_IRUSR | stat.S_IWUSR)
    con = sqlite3.connect(f"file:{tmp}/p.sqlite?mode=ro", uri=True)
    rows = con.execute(
        """SELECT f.ZUUID, s.ZDATECREATED + 978307200
           FROM ZDETECTEDFACE f JOIN ZASSET s ON f.ZASSETFORFACE = s.Z_PK
           WHERE f.ZPERSONFORFACE = ? AND f.ZISINTRASH != 1 AND s.ZHIDDEN != 1
           ORDER BY 2""", (pk,)).fetchall()
    con.close()
    return rows


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--pk", type=int, required=True)
    a = ap.parse_args()

    tpl_path = os.path.join(CACHE, "raw", f"canonical-template-{a.pk}.json")
    if not os.path.exists(tpl_path):
        raise SystemExit("no person template — bake canonical first (median mode)")
    tpl = np.array(json.load(open(tpl_path))["points"], dtype=np.float64)
    inter = float(np.linalg.norm(tpl[362] - tpl[33]))

    frames = chronological_frames(a.pk)
    scores = {}
    eye_ratio = {}
    for uuid, date in frames:
        dp = os.path.join(CACHE, "raw", uuid[0], uuid + ".dense.json")
        if not os.path.exists(dp):
            continue
        pts = np.array(json.load(open(dp))["points"], dtype=np.float64)
        if len(pts) != 468:
            continue
        d = float(np.linalg.norm(pts - tpl, axis=1).mean())
        scores[uuid] = round(d, 2)
        er = float(np.linalg.norm(pts[362] - pts[33])) / inter
        eye_ratio[uuid] = round(er, 3)

    vals = np.array(sorted(scores.values()))
    p50 = float(np.percentile(vals, 50))
    p95 = float(np.percentile(vals, 95))
    p99 = float(np.percentile(vals, 99))
    out = {"pk": a.pk, "p50": round(p50, 2), "p95": round(p95, 2),
           "p99": round(p99, 2), "scores": scores}
    sp = os.path.join(CACHE, "raw", f"strangeness-{a.pk}.json")
    json.dump(out, open(sp, "w"))
    print(f"{len(scores)} scored · p50={p50:.2f} p95={p95:.2f} p99={p99:.2f} px")
    print(f"wrote {sp}")

    # calibration sheet: worst 24 + best 8. Thumbnails follow the SERVE
    # CHAIN: the frontal-tier render when the tier has the frame, else the
    # RAW crop — harvest-rejected frames have no frontal file, and raw is
    # what the player actually shows for them (2026-10-11: the old frontal-
    # only source 404'd those cells into black boxes, and 20/24 of the
    # WORST cells were exactly those frames — the tail IS the raw-fallback
    # population, so the sheet was black precisely where calibration
    # matters). Missing jpgs emit NO cell. Stale sheet jpgs are cleaned.
    out_dir = os.path.join(OUT, str(a.pk))
    os.makedirs(out_dir, exist_ok=True)
    for old in os.listdir(out_dir):
        if old.startswith(("w_", "b_")) and old.endswith(".jpg"):
            os.remove(os.path.join(OUT, old))
    ranked = sorted(scores.items(), key=lambda kv: -kv[1])
    worst = ranked[:24]
    best = ranked[-8:]
    for rank, (uuid, sc) in enumerate(worst + best):
        frontal = os.path.join(CACHE, "frontal", uuid[0], uuid + ".jpg")
        raw = os.path.join(CACHE, "raw", uuid[0], uuid + ".jpg")
        served_raw = not os.path.exists(frontal)
        img = cv2.imread(raw if served_raw else frontal)
        if img is None:
            continue   # no readable source — cells() must skip this one too
        # draw the template over the image for visual deviation read
        overlay = img.copy()
        cv2.polylines(overlay, [tpl.astype(np.int32).reshape(-1, 1, 2)],
                      True, (0, 200, 255), 1)
        blend = cv2.addWeighted(img, 0.75, overlay, 0.25, 0)
        tag = "_raw" if served_raw else ""
        cv2.imwrite(f"{out_dir}/{'w' if rank < 24 else 'b'}_{rank % 24:02d}_{sc:.0f}px{tag}.jpg",
                    blend, [cv2.IMWRITE_JPEG_QUALITY, 90])

    import datetime
    def cells(items, prefix):
        out = []
        for rank, (uuid, sc) in enumerate(items):
            served_raw = not os.path.exists(
                os.path.join(CACHE, "frontal", uuid[0], uuid + ".jpg"))
            fn = f"{prefix}_{rank % 24:02d}_{sc:.0f}px{'_raw' if served_raw else ''}.jpg"
            if not os.path.exists(os.path.join(out_dir, fn)):
                continue   # thumbnail skipped upstream — no empty cell
            d = dict(frames).get(uuid)
            lbl = datetime.datetime.fromtimestamp(d).strftime("%Y-%m") if d else "?"
            note = " · RAW fallback" if served_raw else ""
            out.append(f'<div class="cell"><img src="{fn}">'
                       f'<div class="cap">{lbl} · {sc:.0f}px{note}</div></div>')
        return "".join(out)

    person = f"pk {a.pk}"
    html = """<!DOCTYPE html><html><head><meta charset="utf-8"><title>strangeness</title>
<style>body{font-family:-apple-system,system-ui;margin:24px;background:#111;color:#ddd}
.row{display:flex;flex-wrap:wrap;gap:10px}.cell{text-align:center}
.cell img{width:150px;height:150px;object-fit:cover;background:#000;border-radius:4px}
.cap{font-size:11px;color:#aaa}h2{font-weight:600;margin:18px 0 8px}
</style></head><body>
<h1>Strangeness calibration (""" + person + """)</h1>
<p class="cap">Orange overlay = the person-median template. Frames whose dense landmarks
deviate most are the likely "strange face" renders. Thumbnails follow the serve
chain: the frontal render when the tier has the frame, else the RAW crop the player
actually shows (marked RAW fallback). Pick the threshold where bad
starts — the player gate will demote those frames to even/raw.</p>
<h2>WORST 24 (highest deviation)</h2><div class="row">""" + cells(worst, "w") + """</div>
<h2>BEST 8 (baseline)</h2><div class="row">""" + cells(best, "b") + """</div>
<p class="cap">p50=""" + f"{p50:.1f}" + """px · p95=""" + f"{p95:.1f}" + """px · p99=""" + f"{p99:.1f}" + """px</p>
</body></html>"""
    with open(f"{out_dir}/index.html", "w") as f:
        f.write(html)
    print(f"wrote {out_dir}/index.html")


if __name__ == "__main__":
    main()
