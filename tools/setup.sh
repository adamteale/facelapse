#!/bin/bash
# Installs Facelapse's optional extras: straightening turned faces and
# relighting. The app works without them.
#
#   setup.sh straighten   LivePortrait and MediaPipe, about 2.5 GB
#   setup.sh relight      LBM, about 6.5 GB, NON-COMMERCIAL USE ONLY
#   setup.sh all
#
# Everything goes into one folder (FACELAPSE_TOOLS, or
# ~/Library/Application Support/Facelapse/tools). Delete it to uninstall.
# Safe to run again: finished parts are skipped.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="${FACELAPSE_TOOLS:-$HOME/Library/Application Support/Facelapse/tools}"
LIVEPORTRAIT_REPO="${LIVEPORTRAIT_REPO:-https://github.com/KwaiVGI/LivePortrait.git}"
LIVEPORTRAIT_COMMIT=9b294b3d0536135442ea73cb01e6cb3ca7029dd3
LIVEPORTRAIT_WEIGHTS=82a4fa6735ca58432b6ce39301b4b9ee066dea47
LBM_REPO="${LBM_REPO:-https://github.com/gojasper/LBM.git}"
LBM_COMMIT=cafebc46a9ac16dcc61691d289cc4676b5c75380
LBM_WEIGHTS=9bd5091f1768acac248528738c11c064cdc83b9c
FACE_MODEL_URL=https://storage.googleapis.com/mediapipe-models/face_landmarker/face_landmarker/float16/1/face_landmarker.task
FACE_MODEL_SHA=64184e229b263107bc2b804c6625db1341ff2bb731874b0bcc2fe6544e0bc9ff

usage() { sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
say() { printf '\n==> %s\n' "$*"; }

checkout() { # repo, commit, folder
    [ -d "$3/.git" ] || git clone --quiet "$1" "$3"
    git -C "$3" checkout --quiet "$2"
}

environment() { # folder, python version, requirements
    [ -x "$1/bin/python" ] || uv venv --quiet --python "$2" "$1"
    uv pip install --python "$1/bin/python" -r "$HERE/requirements/$3"
}

weights() { # python, repo, revision, folder, patterns...
    "$1" - "${@:2}" <<'PY'
import sys
from huggingface_hub import snapshot_download
repo, revision, folder, *patterns = sys.argv[1:]
snapshot_download(repo, revision=revision, local_dir=folder, allow_patterns=patterns)
PY
}

face_model() {
    local file="$ROOT/models/face_landmarker.task"
    [ -f "$file" ] && return
    say "Face landmark model"
    mkdir -p "$ROOT/models"
    curl -fL --progress-bar -o "$file.part" "$FACE_MODEL_URL"
    echo "$FACE_MODEL_SHA  $file.part" | shasum -a 256 -c - >/dev/null
    mv "$file.part" "$file"
}

straighten() {
    face_model
    say "MediaPipe"
    environment "$ROOT/mediapipe-venv" 3.11 mediapipe.txt
    say "LivePortrait"
    checkout "$LIVEPORTRAIT_REPO" "$LIVEPORTRAIT_COMMIT" "$ROOT/liveportrait"
    environment "$ROOT/liveportrait/.venv" 3.10 straighten.txt
    weights "$ROOT/liveportrait/.venv/bin/python" KlingTeam/LivePortrait \
        "$LIVEPORTRAIT_WEIGHTS" "$ROOT/liveportrait/pretrained_weights" \
        "liveportrait/*" "insightface/*"
}

relight() {
    face_model
    say "LBM relighting"
    checkout "$LBM_REPO" "$LBM_COMMIT" "$ROOT/LBM"
    environment "$ROOT/lbm-venv" 3.11 relight.txt
    weights "$ROOT/lbm-venv/bin/python" jasperai/LBM_relighting \
        "$LBM_WEIGHTS" "$ROOT/LBM/ckpts/relighting" config.yaml model.safetensors
    # The image encoder LBM builds on, into Hugging Face's own cache.
    "$ROOT/lbm-venv/bin/python" - <<'PY'
from huggingface_hub import snapshot_download
snapshot_download("stabilityai/stable-diffusion-xl-base-1.0", allow_patterns=[
    "scheduler/*", "vae/config.json", "vae/diffusion_pytorch_model.safetensors"])
PY
}

case "${1:-}" in straighten|relight|all) ;; *) usage ;; esac
[ "$(uname -m)" = arm64 ] || { echo "The extras need a Mac with Apple silicon." >&2; exit 1; }
for tool in git uv; do
    command -v $tool >/dev/null || {
        echo "$tool is missing. Install uv from https://docs.astral.sh/uv/ and git with: xcode-select --install" >&2
        exit 1
    }
done

if [ "$1" != straighten ]; then
    cat <<'TXT'
The relighting model (LBM, by Jasper AI) is licensed CC BY-NC 4.0: you may not
use it, or what it makes, commercially.
TXT
fi
echo "Installing to $ROOT"
mkdir -p "$ROOT"
[ "$1" = relight ] || straighten
[ "$1" = straighten ] || relight
say "Done. Reopen Facelapse to use it."
