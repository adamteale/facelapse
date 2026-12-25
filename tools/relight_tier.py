#!/usr/bin/env python3
"""Bake the `relit/` tier: LBM relighting with a fixed lighting recipe.

Every frontal-tier crop is relit toward a CONSTANT structured background
(the recipe) via LBM on MPS-fp32 (~4.5s/frame). The model's picture is only
measured: relight_blend.py applies the change in light it made to the face to
the whole original photo. B&W frames are guarded
(saturation check — no relit file is written, playback falls back to
frontal). Resumable: existing relit files are skipped unless --force.

Usage:
  relight_tier.py --pk 12 [--target window] [--strength 1.0]
                  [--force] [--limit N]
Targets: window | shade | softbox | golden
Output: per-recipe tier `cache/relit-<target>/<shard>/<uuid>.jpg` (q92) —
recipes accumulate; switching recipe in the player is an instant view
flip, no re-bake needed.
"""
import argparse
import collections
import json
import math
import os
import sqlite3
import stat
import subprocess
import sys
import tempfile
import time

import bake_state
import tool_paths

HOME = os.path.expanduser("~")
CACHE = os.path.join(HOME, "Library/Application Support/Facelapse/cache")

# Before the slow torch import: from here on the app sees this bake, and a
# second one bows out instead of sharing the GPU.
if __name__ == "__main__":
    BAKE_LOCK = bake_state.acquire_bake_lock(CACHE)
    if BAKE_LOCK is None:
        raise SystemExit("another relit bake is already running — one at a "
                         "time (single GPU)")

LBM_ROOT = tool_paths.LBM
sys.path.insert(0, os.path.join(LBM_ROOT, "src"))

import cv2
import numpy as np
import torch
from PIL import Image
from torchvision.transforms import ToTensor, ToPILImage

import relight_blend

INDEX_DB = os.path.join(HOME, "Library/Application Support/Facelapse/index/Photos.sqlite")
MODEL = tool_paths.FACE_MODEL
SIZE = 1024
EYE_L, EYE_R = 33, 362
SAT_BW_THRESHOLD = 10.0


# The backdrops below are RGB. Until 2026-12-24 they reached the model with
# red and blue swapped. Window and shade are written the way that came out,
# slightly warm: the cool light first intended turned skin grey-blue.

def softbox(h, w):
    ys, xs = np.mgrid[0:h, 0:w].astype(np.float32)
    d = np.sqrt((xs - w * 0.5) ** 2 + (ys - h * 0.30) ** 2) / (0.7 * max(h, w))
    g = 0.72 - 0.30 * np.clip(d, 0, 1)
    return np.stack([g, g, g], -1) * 255


def window(h, w):
    ys, xs = np.mgrid[0:h, 0:w].astype(np.float32)
    t = np.clip(1.0 - xs / (w * 0.85), 0, 1) ** 1.4
    g = 0.16 + 0.72 * t
    return np.stack([np.clip(g + 0.10 * t, 0, 1), g,
                     np.clip(g - 0.06 * t, 0, 1)], -1) * 255


def golden(h, w):
    ys, xs = np.mgrid[0:h, 0:w].astype(np.float32)
    d = np.sqrt((xs - w * 0.85) ** 2 + (ys - h * 0.12) ** 2) / (1.05 * max(h, w))
    t = np.clip(1.0 - d, 0, 1) ** 1.2
    g = 0.14 + 0.66 * t
    return np.stack([np.clip(g + 0.16 * t, 0, 1), g,
                     np.clip(g - 0.10 * t, 0, 1)], -1) * 255


def shade(h, w):
    ys, xs = np.mgrid[0:h, 0:w].astype(np.float32)
    t = np.clip(1.0 - ys / (h * 1.25), 0, 1)
    g = 0.38 + 0.34 * t
    return np.stack([np.clip(g + 0.08 * t, 0, 1), g,
                     np.clip(g - 0.04 * t, 0, 1)], -1) * 255


TARGETS = {"window": window, "shade": shade, "softbox": softbox, "golden": golden}
# Golden's dark backdrop makes the model take 2.5 to 4 stops off a face.
LIFT = {"golden": 2.2}


def copy_db(tmp):
    for ext in ("", "-wal", "-shm"):
        src = INDEX_DB + ext
        if os.path.exists(src):
            # -c clones: instant, and no second 5 GB on disk.
            subprocess.run(["cp", "-c", src, tmp + "/p.sqlite" + ext], check=True)
            os.chmod(tmp + "/p.sqlite" + ext, stat.S_IRUSR | stat.S_IWUSR)
    return tmp + "/p.sqlite"


# How long a --wanted run keeps the model loaded for the next request while
# the light chooser stays open. Loading it takes longer than several photos.
LINGER = 45


def load_model():
    """LBM asks Hugging Face for the newest image encoder by name each time.
    Give it the folder with the version setup.sh installed instead."""
    from lbm.inference import utils
    build = utils._get_model_from_config
    encoder = tool_paths.image_encoder()
    utils._get_model_from_config = lambda **config: build(
        **{**config, "backbone_signature": encoder})
    return utils.get_model(os.path.join(LBM_ROOT, "ckpts", "relighting"),
                           torch_dtype=torch.float32, device="mps")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--pk", type=int, required=True)
    ap.add_argument("--target", default="window", choices=list(TARGETS))
    ap.add_argument("--strength", type=float, default=1.0)
    ap.add_argument("--force", action="store_true")
    ap.add_argument("--limit", type=int, default=0)
    ap.add_argument("--feather", type=float, default=14.0,
                    help="face-hull mask blur sigma (512-space). 4 was the "
                         "original — a ~20px ramp at 1024 that read as a "
                         "cutout edge; 14 gives ~±28px gradual blend into "
                         "the background (2026-10-11)")
    ap.add_argument("--gamma", type=float, default=1.0,
                    help="relit-output gamma applied to the composite face "
                         "before pasteback (1.0 neutral, >1 brightens "
                         "midtones — corrects LBM's brightness shift per "
                         "bake without touching the original background)")
    ap.add_argument("--size", type=int, default=1024,
                    help="ONLY 1024 accepted. The checkpoint is "
                         "resolution-locked: 512-inference renders dark "
                         "mud (face-core luma ~47 vs ~116 at native "
                         "1024²) — the 'fast rung' idea is retired; the "
                         "fast path = timelining scoping (~5 min).")
    ap.add_argument("--source", default="even", choices=["even", "frontal"],
                    help="the crop tier LBM relights. 'even' (default, "
                         "2026-10-12) = tone-matched inputs — the relit "
                         "output inherits the temporal tone match, so "
                         "gamma/lighting drifts way less across years; "
                         "falls back to frontal where even isn't baked.")
    ap.add_argument("--scope", default="playlist", choices=["playlist", "all"],
                    help="bake only the CURRENT TIMELINE (playlist-<pk>.json "
                         "written by the app — curation + filters + pins; "
                         "don't spend the GPU on frames "
                         "nobody watches) or every frontal-eligible frame.")
    ap.add_argument("--wanted", action="store_true",
                    help="relight only what the app's light chooser asks "
                         "for (relit-wanted.json), not the whole timeline")
    ap.add_argument("--state", default="on", choices=["on", "off"],
                    help="off = don't write bake-state-<pk>.json (probe "
                         "runs: a limited probe overwriting the real "
                         "sweep's progress file made the UI lie)")
    a = ap.parse_args()
    if a.size != 1024:
        raise SystemExit("--size rungs retired: the checkpoint renders "
                         "dark mud below its native 1024. Use --size 1024.")
    SIZE = a.size
    recipe_version = bake_state.recipe_name(a.feather, a.gamma, a.strength)

    import lbm.inference  # noqa: F401  fail now, not at the first photo
    import mediapipe as mp
    from mediapipe.tasks import python as mp_tasks
    from mediapipe.tasks.python.vision import FaceLandmarker, FaceLandmarkerOptions, RunningMode

    class Tier:
        """One light's folder, bookkeeping and progress."""

        def __init__(self, light):
            self.light = light
            self.dir = os.path.join(CACHE, f"relit-{light}")
            self.state_path = os.path.join(self.dir, f"bake-state-{a.pk}.json")
            # Recipe-version awareness: files baked with an older recipe (mask
            # feather, gamma, strength) don't count as done. Judged per FILE, by
            # whether it postdates the recipe switch — so a killed or
            # timeline-scoped re-bake resumes with the files it hadn't reached.
            # The app's bake launcher never needs --force for this.
            previous = bake_state.load_state(self.state_path)
            self.since = bake_state.recipe_since(previous, recipe_version, time.time())
            same = previous.get("recipe") == recipe_version
            if previous and not same:
                print(f"bake recipe changed ({previous.get('recipe') or 'pre-versioned'} → "
                      f"{recipe_version}) — older files get re-baked", flush=True)
            # Black and white, or no readable face: never worth another try.
            self.unlit = set(previous.get("unlit") or []) if same else set()
            self.total = self.baked = self.bw = self.skipped = 0
            self.bg = None

        def path(self, uuid):
            return os.path.join(self.dir, uuid[0], uuid + ".jpg")

        def write_state(self, running):
            if a.state == "off":
                return
            bake_state.write_json_atomic(self.state_path, {
                "pk": a.pk, "target": self.light, "strength": a.strength,
                "gamma": a.gamma, "feather": a.feather,
                "recipe": recipe_version, "recipe_since": self.since,
                "total": max(self.total, self.baked), "done": self.baked,
                "bw_guarded": self.bw, "skipped": self.skipped,
                "unlit": sorted(self.unlit), "wanted_only": a.wanted,
                "running": running, "pid": os.getpid()})

    tiers = {a.target: Tier(a.target)}
    main_tier = tiers[a.target]
    # The index is 5 GB: a copy left behind by every bake filled the disk.
    with tempfile.TemporaryDirectory(prefix="relight-tier-") as tmp:
        con = sqlite3.connect(f"file:{copy_db(tmp)}?mode=ro", uri=True)
        rows = con.execute(
            """SELECT f.ZUUID, f.ZPOSEYAW FROM ZDETECTEDFACE f JOIN ZASSET s ON f.ZASSETFORFACE = s.Z_PK
               WHERE f.ZPERSONFORFACE = ? AND f.ZISINTRASH != 1 AND s.ZHIDDEN != 1""",
            (a.pk,)).fetchall()
        con.close()
    # (2026-10-13) SOURCE LADDER: even → frontal → raw-if-near-frontal.
    # Relit coverage used to end at the POSE-ELIGIBLE subset (the bake only
    # sourced frontal renders) — over half a timeline would look identical
    # served-vs-original because near-frontal frames (|yaw| ≤ 5°) never
    # got frontalized AND never got relit. LBM handles slight turns fine;
    # a ≤5° raw crop IS already frontal. (This is why split view read
    # 'relit looks the same' across those eras — it was serving truth.)
    YAW_FRONTAL_ENOUGH = 5 * math.pi / 180
    playlist_scope = None
    pl_path = os.path.join(CACHE, f"playlist-{a.pk}.json")
    if a.scope == "playlist" and os.path.exists(pl_path):
        try:
            playlist_scope = set(json.load(open(pl_path))["uuids"])
        except Exception:
            playlist_scope = None
    sources = {}
    todo = []
    for (uuid, yaw) in rows:
        even = os.path.join(CACHE, "even", uuid[0], uuid + ".jpg")
        fr = os.path.join(CACHE, "frontal", uuid[0], uuid + ".jpg")
        rwtier = os.path.join(CACHE, "raw", uuid[0], uuid + ".jpg")
        if a.source == "even" and os.path.exists(even):
            src = even
        elif os.path.exists(fr):
            src = fr
        elif os.path.exists(rwtier) and abs(yaw or 0) <= YAW_FRONTAL_ENOUGH:
            src = rwtier
        else:
            continue   # strong turn without a frontal render: pose stage's job
        sources[uuid] = src
        if playlist_scope is not None and uuid not in playlist_scope:
            continue   # not on the timeline — nobody would watch it
        if not a.wanted and (a.force or not (
                uuid in main_tier.unlit
                or bake_state.is_current(main_tier.path(uuid), main_tier.since))):
            todo.append((uuid, a.target))
    if playlist_scope is not None:
        print(f"timeline-scoped: {len(sources)} frame(s) exist; "
              f"{len(playlist_scope)} on the timeline", flush=True)
    if a.limit:
        todo = todo[:a.limit]
    print(f"person {a.pk}: " + ("photos being compared" if a.wanted else
          f"{len(todo)} frames to relight (tier=relit-{a.target}, "
          f"strength={a.strength})"), flush=True)
    # Before the model load: the 5GB safetensors load can sit for minutes on
    # a busy machine, and the UI's x/y used to show a lying stuck 0/65 for
    # that whole silent phase (2026-10-13).
    main_tier.total = len(todo) if not a.wanted else sum(
        1 for _, light in bake_state.load_wanted(CACHE, a.pk)[0] if light == a.target)
    lumas: list[float] = []   # face-core luma per baked frame (temporal drift report)
    main_tier.write_state(True)

    opts = FaceLandmarkerOptions(
        base_options=mp_tasks.BaseOptions(model_asset_path=MODEL),
        running_mode=RunningMode.IMAGE, num_faces=1)
    lm = FaceLandmarker.create_from_options(opts)
    model = None   # loaded for the first photo that needs it

    def face_mask(img):
        """The face outline, and a soft version for cutting it out."""
        rgb = cv2.cvtColor(img, cv2.COLOR_BGR2RGB)
        res = lm.detect(mp.Image(image_format=mp.ImageFormat.SRGB, data=rgb))
        if not res.face_landmarks:
            return None, None
        pts = np.array([[p.x * img.shape[1], p.y * img.shape[0]]
                        for p in res.face_landmarks[0][:468]]).astype(np.int32)
        m = np.zeros(img.shape[:2], np.uint8)
        cv2.fillConvexPoly(m, cv2.convexHull(pts), 255)
        soft = cv2.erode(m, cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (5, 5)))
        return m, cv2.GaussianBlur(soft, (0, 0), a.feather).astype(np.float32) / 255.0

    def relight(uuid, tier):
        """One photo in one light. False when it can't be done."""
        nonlocal model
        img = cv2.imread(sources[uuid])
        if img is None:
            tier.skipped += 1
            return False
        outline, m512 = face_mask(img)
        if m512 is None:
            tier.skipped += 1
            tier.unlit.add(uuid)
            return False
        hsv = cv2.cvtColor(img, cv2.COLOR_BGR2HSV)[..., 1][m512 > 0].mean()
        if hsv < SAT_BW_THRESHOLD:
            tier.bw += 1
            tier.unlit.add(uuid)
            return False  # B&W guard: no relit file → playback falls back to frontal
        if model is None:
            model = load_model()
        if tier.bg is None:
            # To BGR, like the photos.
            tier.bg = TARGETS[tier.light](SIZE, SIZE)[..., ::-1].astype(np.float32)
        fg = cv2.resize(img, (SIZE, SIZE), interpolation=cv2.INTER_CUBIC).astype(np.float32)
        m = cv2.resize(m512, (SIZE, SIZE), interpolation=cv2.INTER_LINEAR)
        comp = (fg * m[..., None] + tier.bg * (1 - m[..., None])).astype(np.uint8)
        x = (ToTensor()(Image.fromarray(cv2.cvtColor(comp, cv2.COLOR_BGR2RGB)))
             .unsqueeze(0) * 2 - 1).to("mps", torch.float32)
        with torch.no_grad():
            out = model.sample(z=model.vae.encode(x), num_steps=1,
                               conditioner_inputs={model.source_key: x},
                               max_samples=1).clamp(-1, 1)
            torch.mps.synchronize()
        rel = np.array(ToPILImage()((out[0].float().cpu() + 1) / 2))[:, :, ::-1].astype(np.float32)
        if rel[SIZE // 2 - 50:SIZE // 2 + 50, SIZE // 2 - 50:SIZE // 2 + 50].mean() < 10:
            print(f"  !! {uuid[:8]} black face output — skipped", flush=True)
            tier.skipped += 1
            return False
        relit = relight_blend.relight(
            fg, rel, outline, a.strength, LIFT.get(tier.light, 0.0))
        if relit is None:
            print(f"  !! {uuid[:8]} too little face to read — skipped", flush=True)
            tier.skipped += 1
            tier.unlit.add(uuid)
            return False
        if a.gamma != 1.0:
            relit = np.power(np.clip(relit, 0, 255) / 255.0,
                             1.0 / a.gamma) * 255.0
        face_mean = float(relit[SIZE // 2 - 50:SIZE // 2 + 50,
                                SIZE // 2 - 50:SIZE // 2 + 50].mean())
        if tier is main_tier:
            lumas.append(face_mean)
        _, jpg = cv2.imencode(".jpg", np.clip(relit, 0, 255).astype(np.uint8),
                              [cv2.IMWRITE_JPEG_QUALITY, 92])
        bake_state.write_bytes_atomic(tier.path(uuid), jpg.tobytes())
        tier.baked += 1
        return True

    t0 = last = time.time()
    sweep, finished = collections.deque(todo), set()
    shown = main_tier   # the tier whose state says "running"
    while True:
        asked, stay = bake_state.load_wanted(CACHE, a.pk)
        asked = [(u, light) for u, light in asked if u in sources and light in TARGETS]
        pair = bake_state.next_photo(asked, sweep, finished)
        if pair is None:
            if not (a.wanted and stay) or time.time() - last > LINGER:
                break
            time.sleep(0.3)
            continue
        finished.add(pair)
        uuid, light = pair
        if light not in tiers:
            tiers[light] = Tier(light)
        tier = tiers[light]
        if pair in asked and (uuid in tier.unlit
                              or bake_state.is_current(tier.path(uuid), tier.since)):
            continue
        if a.wanted:
            tier.total = tier.baked + sum(
                1 for p in asked if p[1] == light and p not in finished) + 1
            if shown is not tier:
                shown.write_state(False)
                shown = tier
        # First, so the new file is judged by the recipe it is made with.
        if a.wanted or tier is not main_tier:
            tier.write_state(tier is shown)
        relight(uuid, tier)
        last = time.time()
        # Straight away where someone is watching.
        if a.wanted or tier is not main_tier or tier.baked % 5 == 0:
            tier.write_state(tier is shown)
        if tier is main_tier and tier.baked and tier.baked % 25 == 0:
            rate = tier.baked / (time.time() - t0)
            print(f"  {tier.baked}/{tier.total} · {rate:.2f} f/s · "
                  f"ETA {len(sweep) / max(rate, 1e-9) / 60:.0f} min", flush=True)

    for tier in tiers.values():
        tier.write_state(False)
    luma_stats = {}
    if lumas:
        ls = sorted(lumas)
        def pct(p): return ls[min(len(ls) - 1, int(len(ls) * p))]
        luma_stats = {"p10": round(pct(0.10), 1), "p50": round(pct(0.5), 1),
                      "p90": round(pct(0.90), 1),
                      "stops": round(math.log2(max(pct(0.9), 1) / max(pct(0.1), 1)), 2)}
        # same face-core metric family as the even pass — comparable
    print(json.dumps({"baked": sum(t.baked for t in tiers.values()),
                      "bw_guarded": sum(t.bw for t in tiers.values()),
                      "skipped": sum(t.skipped for t in tiers.values()),
                      "minutes": round((time.time() - t0) / 60, 1),
                      "luma": luma_stats}))
    if not a.wanted:
        json.dump(luma_stats, open(os.path.join(main_tier.dir, f"luma-{a.pk}.json"), "w"))


if __name__ == "__main__":
    main()
