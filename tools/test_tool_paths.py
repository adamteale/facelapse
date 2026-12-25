"""Run: python3 -m unittest discover -s tools"""
import os
import sys
import types
import unittest
from unittest import mock

TOOLS = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, TOOLS)
import tool_paths


class ImageEncoderTests(unittest.TestCase):
    def test_asks_for_one_exact_version(self):
        asked = []
        hub = types.ModuleType("huggingface_hub")
        hub.snapshot_download = lambda repo, **options: asked.append((repo, options)) or "/folder"
        with mock.patch.dict(sys.modules, huggingface_hub=hub):
            self.assertEqual(tool_paths.image_encoder(), "/folder")
        self.assertEqual(asked[0][0], "stabilityai/stable-diffusion-xl-base-1.0")
        self.assertRegex(asked[0][1]["revision"], r"^[0-9a-f]{40}$")

    def test_setup_and_relighting_both_use_it(self):
        for name in ("setup.sh", "relight_tier.py"):
            with open(os.path.join(TOOLS, name)) as file:
                text = file.read()
            self.assertIn("tool_paths.image_encoder()", text, name)
            self.assertNotIn("stable-diffusion", text, name)


if __name__ == "__main__":
    unittest.main()
