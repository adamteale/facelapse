"""Crash-safe bookkeeping for relit bakes (stdlib only — see test_bake_state.py).

Two facts the app and relight_tier.py must agree on. The Swift twin is
Sources/FacelapseCore/RelitBakeState.swift; change them together.

Is a bake running?  Whoever holds the lock on `relit-bake.lock` is the one
  live bake (one GPU, one bake, any person). The kernel drops the lock when
  the process dies, however it dies. `running: true` in a state file proves
  nothing: a killed bake never gets to clear it.

Is a relit file current?  It is when it was written at or after
  `recipe_since`, the moment the tier switched to its present recipe. The
  state's recipe name is stamped when a bake STARTS, so on its own it would
  vouch for every old file an interrupted or timeline-scoped sweep never
  reached.

What comes first?  Photos someone is looking at. The app's light chooser
  lists them in `relit-wanted.json`, in any light; a bake re-reads it before
  every photo.
"""
import fcntl
import json
import os

LOCK_NAME = "relit-bake.lock"
WANTED_NAME = "relit-wanted.json"

# How the relit light is put onto the photo (relight_blend.py) and what the
# model is shown. blend3, 2026-12-24: the light covers the whole photo rather
# than a pasted face, and golden is warm (it was lit blue) and bright enough.
BLEND = "blend3"


def recipe_name(feather=14.0, gamma=1.0, strength=1.0):
    """Names everything that shapes a relit file. The app expects the default
    one: AppModel.currentRelitRecipe."""
    return f"feather{feather:g}-g{gamma:g}-s{strength:g}-srcladder-{BLEND}"


def acquire_bake_lock(cache_dir):
    """Take the machine-wide bake lock, or return None if a bake holds it.
    Keep the returned file open for the life of the process."""
    os.makedirs(cache_dir, exist_ok=True)
    # POSIX (lockf) rather than flock: the app asks for the holder's pid
    # with F_GETLK, without ever taking the lock itself.
    handle = open(os.path.join(cache_dir, LOCK_NAME), "a+")
    try:
        fcntl.lockf(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        handle.close()
        return None
    return handle


def load_state(path):
    """The previous bake's state, or {} when missing or unreadable."""
    try:
        with open(path) as f:
            state = json.load(f)
        return state if isinstance(state, dict) else {}
    except (OSError, ValueError):
        return {}


def load_wanted(cache_dir, pk):
    """The (photo, light) pairs being looked at, most wanted first, and
    whether someone is still there to ask for more."""
    wanted = load_state(os.path.join(cache_dir, WANTED_NAME))
    if wanted.get("pk") != pk:
        return [], False
    photos = wanted.get("photos")
    pairs = [(p["uuid"], p["light"]) for p in photos if isinstance(p, dict)
             and isinstance(p.get("uuid"), str) and isinstance(p.get("light"), str)
             ] if isinstance(photos, list) else []
    return pairs, wanted.get("stay") is True


def next_photo(wanted, sweep, finished):
    """The next (photo, light) pair to relight: wanted ones, then the sweep
    (a deque, which this uses up). None when there is nothing left."""
    for pair in wanted:
        if pair not in finished:
            return pair
    while sweep:
        pair = sweep.popleft()
        if pair not in finished:
            return pair
    return None


def recipe_since(previous, recipe, now):
    """When this tier switched to `recipe`. Unchanged recipe keeps its
    original timestamp, so a resumed sweep still sees the files it missed.
    (States from before this field existed: trust the files, as they did.)"""
    if previous.get("recipe") == recipe:
        return float(previous.get("recipe_since", 0.0))
    return float(now)


def is_current(path, since):
    """True when the relit file exists and was baked under this recipe."""
    try:
        return os.path.getmtime(path) >= since
    except OSError:
        return False


def write_bytes_atomic(path, data):
    """Never leave a half-written file: the app polls state files, and a
    truncated crop from a killed bake would count as done."""
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = f"{path}.{os.getpid()}.tmp"
    with open(tmp, "wb") as f:
        f.write(data)
    os.replace(tmp, path)


def write_json_atomic(path, obj):
    write_bytes_atomic(path, json.dumps(obj).encode())
