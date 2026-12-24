#!/usr/bin/env python3
"""Measure frontal-tier eye geometry with MediaPipe (read-only).

The Swift realign diagnostic must measure neural-rendered tier pixels with
the SAME instrument that realigned them: Vision landmarks on neural renders
carry constant ~1-inter-eye errors (measured 2026-10-11: +44px down, eyes
x-swapped) and are blind to realign quality. MediaPipe on the same pixels
reads the canonical placement this tier actually has.

For each image: iris-eye centers (corner fallback), assignment-agnostic
error vs the canonical eye positions L(0.38, 0.45) R(0.62, 0.45) at the
image's own size — same targets as tools/mp_realign.py.

Usage:
  measure_tier_eyes.py [--limit N] [--stride K] FILE...

Prints one JSON object:
  {"n": measured, "skipped": n, "errors": [per-frame min-assignment err
   sums in px], "worst": float, "p50": float, "p95": float}
Exit 0 always on measurements; missing faces count as skipped.
"""
import argparse
import json
import math
import sys


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--limit", type=int, default=0, help="max frames to measure")
    ap.add_argument("--stride", type=int, default=1, help="take every Kth file")
    ap.add_argument("--list", help="file with one image path per line")
    ap.add_argument("files", nargs="*")
    args, _ = ap.parse_known_args(sys.argv[1:])

    if args.list:
        with open(args.list) as fh:
            all_files = [ln.rstrip("\n") for ln in fh if ln.strip()]
    else:
        all_files = args.files
    files = all_files[:: max(1, args.stride)]
    if args.limit > 0:
        files = files[: args.limit]

    import cv2
    import numpy as np
    import tool_paths
    from mediapipe.tasks import python as mp_tasks
    from mediapipe.tasks.python.vision import (
        FaceLandmarker, FaceLandmarkerOptions, RunningMode)

    model = tool_paths.FACE_MODEL
    opts = FaceLandmarkerOptions(
        base_options=mp_tasks.BaseOptions(model_asset_path=model),
        running_mode=RunningMode.IMAGE, num_faces=1)

    errors, skipped = [], 0
    with FaceLandmarker.create_from_options(opts) as lm:
        for path in files:
            img = cv2.imread(path)
            if img is None:
                skipped += 1
                continue
            h, w = img.shape[:2]
            res = lm.detect(
                __import__("mediapipe").Image(
                    image_format=__import__("mediapipe").ImageFormat.SRGB,
                    data=cv2.cvtColor(img, cv2.COLOR_BGR2RGB)))
            if not res.face_landmarks:
                skipped += 1
                continue
            pts = res.face_landmarks[0]

            def px(i):
                return (pts[i].x * w, pts[i].y * h)

            L = ((px(33)[0] + px(133)[0]) / 2, (px(33)[1] + px(133)[1]) / 2)
            R = ((px(362)[0] + px(263)[0]) / 2, (px(362)[1] + px(263)[1]) / 2)
            tL = (0.38 * w, 0.45 * h)
            tR = (0.62 * w, 0.45 * h)
            straight = math.hypot(L[0] - tL[0], L[1] - tL[1]) \
                + math.hypot(R[0] - tR[0], R[1] - tR[1])
            swapped = math.hypot(L[0] - tR[0], L[1] - tR[1]) \
                + math.hypot(R[0] - tL[0], R[1] - tL[1])
            errors.append(min(straight, swapped))

    errors.sort()
    n = len(errors)

    def pct(p):
        return errors[min(n - 1, int(n * p))] if n else 0.0

    print(json.dumps({
        "n": n, "skipped": skipped,
        "worst": errors[-1] if n else 0.0,
        "p50": pct(0.5), "p95": pct(0.95),
        "errors": errors,
    }))


if __name__ == "__main__":
    import os
    main()
