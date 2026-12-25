"""Where the optional helpers' models and environments live. The app passes
FACELAPSE_TOOLS; run by hand, the rules match ToolPaths.swift."""
import os

HOME = os.path.expanduser("~")


def root():
    if os.environ.get("FACELAPSE_TOOLS"):
        return os.path.expanduser(os.environ["FACELAPSE_TOOLS"])
    installed = os.path.join(HOME, "Library/Application Support/Facelapse/tools")
    checkout = os.path.join(HOME, "code/facelapse-tools")
    return checkout if not os.path.exists(installed) and os.path.exists(checkout) else installed


LBM = os.path.join(root(), "LBM")
LIVEPORTRAIT = os.path.join(root(), "liveportrait")
# The Stable Diffusion parts LBM builds on, in Hugging Face's own cache.
IMAGE_ENCODER = "stabilityai/stable-diffusion-xl-base-1.0"
IMAGE_ENCODER_VERSION = "462165984030d82259a11f4367a4eed129e94a7b"
FACE_MODEL = os.environ.get(
    "FACELAPSE_MP_MODEL", os.path.join(root(), "models/face_landmarker.task"))


def image_encoder():
    """The folder holding that exact version, downloaded if it's missing."""
    from huggingface_hub import snapshot_download
    return snapshot_download(IMAGE_ENCODER, revision=IMAGE_ENCODER_VERSION, allow_patterns=[
        "scheduler/*", "vae/config.json", "vae/diffusion_pytorch_model.safetensors"])
