"""Retarget source face crops to ONE canonical frontal pose defined by a
driving image. Uses LivePortrait in absolute (non-relative) mode with
animation_region="pose": driving frame contributes head pose; each source keeps its
own expression. Models load once; each source is timed individually.

Usage: python run_frontalize.py <driving.jpg> <sources.txt> <out_dir>
  sources.txt: one image path per line
"""
import sys, os, time

import tool_paths

LP = tool_paths.LIVEPORTRAIT
sys.path.insert(0, LP)
os.chdir(LP)

from src.config.argument_config import ArgumentConfig
from src.config.inference_config import InferenceConfig
from src.config.crop_config import CropConfig
from src.live_portrait_pipeline import LivePortraitPipeline


def partial_fields(target_class, kwargs):
    return target_class(**{k: v for k, v in kwargs.items() if hasattr(target_class, k)})


driving = sys.argv[1]
sources_file = sys.argv[2]
out_dir = sys.argv[3]
os.makedirs(out_dir, exist_ok=True)

with open(sources_file) as f:
    sources = [l.strip() for l in f if l.strip()]

pipeline = None
timings = []
failed = []
for idx, src in enumerate(sources, 1):
    args = ArgumentConfig(source=src, driving=driving, output_dir=out_dir)
    # canonical-pose normalization: absolute driving pose, keep source expression
    args.flag_relative_motion = False
    args.animation_region = "pose"
    args.flag_stitching = True
    args.flag_pasteback = True

    inf_cfg = partial_fields(InferenceConfig, args.__dict__)
    crop_cfg = partial_fields(CropConfig, args.__dict__)
    if pipeline is None:
        t0 = time.perf_counter()
        pipeline = LivePortraitPipeline(inference_cfg=inf_cfg, crop_cfg=crop_cfg)
        print(f"[init] pipeline load (models): {time.perf_counter()-t0:.1f}s")

    t0 = time.perf_counter()
    try:
        wfp, wfp_concat = pipeline.execute(args)
    except Exception as e:
        # Skip undetectable faces etc. instead of killing the worker and
        # stranding the rest of its batch (Swift harvest reports them missing).
        failed.append(os.path.basename(src))
        print(f"[{idx}/{len(sources)}] FAIL {os.path.basename(src)}: {type(e).__name__}: {e}", flush=True)
        continue
    if wfp_concat and os.path.exists(wfp_concat):
        os.remove(wfp_concat)  # keep only the single frontal result
    dt = time.perf_counter() - t0
    timings.append((os.path.basename(src), dt))
    print(f"[{idx}/{len(sources)}] {os.path.basename(src)}: {dt:.2f}s -> {wfp}")

print(f"\n=== {len(failed)} failed / {len(sources)} sources ===")
for name in failed:
    print(f"  FAIL {name}")
print("\n=== per-source wall time (incl. source crop + driving template per run) ===")
for name, dt in timings:
    print(f"  {name}: {dt:.2f}s")
warm = [d for _, d in timings[1:]]
if warm:
    print(f"warm mean: {sum(warm)/len(warm):.2f}s over {len(warm)} runs")
