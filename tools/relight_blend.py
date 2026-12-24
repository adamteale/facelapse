"""Carry the light the model put on a face over to the whole photo.

LBM sees a face cut out onto a synthetic backdrop, so it only says how the
light changed ON THE FACE. Pasting its face back (until 2026-12-24) left the
hair, neck and background in the old light: a visible patch, 0.2 stops off
for shade and over 3 for golden. Here its pixels are never shown. The change
is read off the skin, extended smoothly across the frame, and applied to the
photo's own pixels, so texture and likeness stay the camera's.
"""
import cv2
import numpy as np

# When the result changes, bump BLEND in bake_state.py: it is part of the
# recipe, so the app remakes what an older blend made.
SIZE = 512          # the light is smooth; working small loses nothing
# Share of the colour change kept away from the face. Skin says little about
# what the light does to a white wall, and all of it turns walls green.
FAR_COLOUR = 0.4
FAR = 60            # pixels from the face outline, at SIZE
LUMA = np.array([0.0722, 0.7152, 0.2126], np.float32)   # BGR


def to_linear(img):
    return np.power(np.clip(img, 0, 255) / 255.0, 2.2).astype(np.float32)


def to_display(linear):
    return np.clip(np.power(np.clip(linear, 0, None), 1 / 2.2) * 255, 0, 255)


def _blur(x, sigma):
    return cv2.GaussianBlur(x, (0, 0), sigma)


def light_change(photo, relit, face):
    """How the light changed, in stops per BGR channel, for every pixel.

    photo, relit: BGR 0-255, SIZE square, aligned. face: uint8 outline mask.
    None when too little skin is left to read.
    """
    before, after = to_linear(photo), to_linear(relit)
    inside = cv2.erode(face, np.ones((25, 25), np.uint8)) > 0
    if inside.sum() < 1000:
        return None
    # Eyes, brows and hair inside the outline say little about the light.
    luma = before @ LUMA
    skin = (inside & (luma > np.percentile(luma[inside], 15))).astype(np.float32)
    change = None
    # Coarse to fine: detail where there is skin to back it, and only the
    # broad trend far away from it.
    for sigma in (110, 55, 28, 14):
        weight = _blur(skin, sigma)
        stops = np.log2(
            (_blur(after * skin[..., None], sigma) + 1e-5)
            / (_blur(before * skin[..., None], sigma) + 1e-5))
        if change is None:
            change = stops
            continue
        trust = np.clip((weight - 0.15) / 0.45, 0, 1)[..., None]
        trust = trust * trust * (3 - 2 * trust)
        change = change * (1 - trust) + stops * trust
    change = _blur(change, 8)

    brightness = (change @ LUMA)[..., None]
    distance = cv2.distanceTransform((face == 0).astype(np.uint8), cv2.DIST_L2, 5)
    keep = _blur(1 - (1 - FAR_COLOUR) * np.clip(distance / FAR, 0, 1).astype(np.float32), 12)
    return brightness + (change - brightness) * keep[..., None]


def relight(photo, relit, face, strength=1.0, lift=0.0):
    """`photo` in the light of `relit`, at `photo`'s size. Any sizes in.
    `lift` brightens the light itself, in stops."""
    def small(img, how=cv2.INTER_AREA):
        return cv2.resize(img, (SIZE, SIZE), interpolation=how)
    change = light_change(small(photo), small(relit), small(face, cv2.INTER_NEAREST))
    if change is None:
        return None
    change = cv2.resize(change, photo.shape[1::-1], interpolation=cv2.INTER_LINEAR)
    return to_display(to_linear(photo) * np.exp2((change + lift) * strength))
