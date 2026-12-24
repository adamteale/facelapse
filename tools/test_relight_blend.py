"""Needs numpy and OpenCV, so run it with the relighting venv:
~/code/facelapse-tools/lbm-venv/bin/python -m unittest discover -s tools"""
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
try:
    import cv2
    import numpy as np
    import relight_blend as blend
except ImportError:
    blend = None


@unittest.skipIf(blend is None, "numpy/OpenCV not installed")
class RelightBlendTests(unittest.TestCase):
    def setUp(self):
        n = blend.SIZE
        self.face = np.zeros((n, n), np.uint8)
        cv2.ellipse(self.face, (n // 2, n // 2), (120, 160), 0, 0, 360, 255, -1)
        rng = np.random.default_rng(1)
        skin = np.full((n, n, 3), (120, 150, 200), np.float32)
        wall = np.full((n, n, 3), (150, 150, 150), np.float32)
        self.photo = np.where(self.face[..., None] > 0, skin, wall)
        self.photo += rng.normal(0, 4, self.photo.shape).astype(np.float32)

    def pasted(self, stops):
        """What the model gives back: only the face changed."""
        lit = blend.to_display(blend.to_linear(self.photo) * np.exp2(np.float32(stops)))
        return np.where(self.face[..., None] > 0, lit, self.photo)

    def stops(self, out, where):
        a = blend.to_linear(self.photo)[where].mean(0)
        return np.log2(blend.to_linear(out)[where].mean(0) / a)

    def test_the_whole_photo_follows_the_face(self):
        for amount in (-3.0, -0.5, 0.3):
            out = blend.relight(self.photo, self.pasted([amount] * 3), self.face)
            for where in (self.face > 0, self.face == 0):
                np.testing.assert_allclose(self.stops(out, where), amount, atol=0.06)

    def test_colour_fades_away_from_the_face(self):
        out = blend.relight(self.photo, self.pasted([0.5, 0.0, -0.5]), self.face)
        near = self.stops(out, self.face > 0)
        corner = np.zeros_like(self.face, bool)
        corner[:60, :60] = True
        far = self.stops(out, corner)
        self.assertAlmostEqual(near[0] - near[2], 1.0, delta=0.1)
        self.assertAlmostEqual(far[0] - far[2], blend.FAR_COLOUR, delta=0.1)

    def test_no_change_leaves_the_photo_alone(self):
        out = blend.relight(self.photo, self.photo, self.face)
        self.assertLess(np.abs(out - self.photo).max(), 0.5)
        out = blend.relight(self.photo, self.pasted([-1] * 3), self.face, strength=0)
        self.assertLess(np.abs(out - self.photo).max(), 0.5)

    def test_a_dark_light_can_be_lifted(self):
        out = blend.relight(self.photo, self.pasted([-2.5] * 3), self.face, lift=2)
        np.testing.assert_allclose(self.stops(out, self.face > 0), -0.5, atol=0.06)

    def test_works_at_the_models_size(self):
        big = cv2.resize(self.photo, (1024, 1024), interpolation=cv2.INTER_CUBIC)
        relit = cv2.resize(self.pasted([-0.5] * 3), (1024, 1024))
        out = blend.relight(big, relit, self.face)
        self.assertEqual(out.shape, (1024, 1024, 3))

    def test_no_readable_skin(self):
        self.assertIsNone(blend.relight(self.photo, self.photo, np.zeros_like(self.face)))


if __name__ == "__main__":
    unittest.main()
