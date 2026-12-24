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
FACE_MODEL = os.environ.get(
    "FACELAPSE_MP_MODEL", os.path.join(root(), "models/face_landmarker.task"))
