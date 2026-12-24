"""Run: python3 -m unittest discover -s tools"""
import collections
import json
import os
import signal
import subprocess
import sys
import tempfile
import unittest

TOOLS = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, TOOLS)
import bake_state

HOLD_LOCK = """
import sys, time
sys.path.insert(0, sys.argv[1])
import bake_state
lock = bake_state.acquire_bake_lock(sys.argv[2])
print("locked" if lock else "refused", flush=True)
time.sleep(60)
"""


class BakeStateTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = tmp.name

    def touch(self, name, mtime):
        path = os.path.join(self.dir, name)
        open(path, "w").close()
        os.utime(path, (mtime, mtime))
        return path

    def test_interrupted_rebake_resumes_with_the_files_it_missed(self):
        old = self.touch("old.jpg", 100)
        since = bake_state.recipe_since({"recipe": "v1"}, "v2", now=200)
        self.assertFalse(bake_state.is_current(old, since))
        baked = self.touch("baked.jpg", 210)

        # Killed here; the state file already says v2. The next run:
        since = bake_state.recipe_since(
            {"recipe": "v2", "recipe_since": since}, "v2", now=300)
        self.assertTrue(bake_state.is_current(baked, since))
        self.assertFalse(bake_state.is_current(old, since))
        self.assertFalse(bake_state.is_current(os.path.join(self.dir, "none"), since))

    def test_state_without_recipe_since_keeps_its_files(self):
        done = self.touch("done.jpg", 100)
        since = bake_state.recipe_since({"recipe": "v1"}, "v1", now=200)
        self.assertTrue(bake_state.is_current(done, since))

    def test_the_app_expects_this_recipe(self):
        # Out of step, the app would remake every photo, or none.
        app = os.path.join(TOOLS, "..", "Sources", "facelapse-player", "AppModel.swift")
        with open(app) as f:
            self.assertIn(f'currentRelitRecipe = "{bake_state.recipe_name()}"', f.read())

    def test_photos_being_looked_at_come_first(self):
        path = os.path.join(self.dir, bake_state.WANTED_NAME)
        self.assertEqual(bake_state.load_wanted(self.dir, 1), ([], False))
        bake_state.write_json_atomic(path, {"pk": 1, "stay": True, "photos": [
            {"uuid": "C", "light": "shade"}, {"uuid": "A", "light": "golden"},
            {"uuid": 5}, "junk"]})
        self.assertEqual(bake_state.load_wanted(self.dir, 2), ([], False))
        wanted, stay = bake_state.load_wanted(self.dir, 1)
        self.assertTrue(stay)

        sweep = collections.deque([("A", "shade"), ("B", "shade"), ("C", "shade")])
        finished, order = set(), []
        while (pair := bake_state.next_photo(wanted, sweep, finished)):
            finished.add(pair)
            order.append(pair)
        self.assertEqual(order, [("C", "shade"), ("A", "golden"),
                                 ("A", "shade"), ("B", "shade")])

    def test_load_state_survives_missing_and_corrupt_files(self):
        path = os.path.join(self.dir, "state.json")
        self.assertEqual(bake_state.load_state(path), {})
        with open(path, "w") as f:
            f.write('{"recipe": "v')
        self.assertEqual(bake_state.load_state(path), {})
        bake_state.write_json_atomic(path, {"recipe": "v1"})
        self.assertEqual(bake_state.load_state(path), {"recipe": "v1"})
        self.assertEqual(os.listdir(self.dir), ["state.json"])

    def test_one_bake_at_a_time_and_a_kill_frees_the_lock(self):
        holder = subprocess.Popen([sys.executable, "-B", "-c", HOLD_LOCK, TOOLS, self.dir],
                                  stdout=subprocess.PIPE, text=True)
        self.addCleanup(holder.stdout.close)
        self.assertEqual(holder.stdout.readline().strip(), "locked")
        self.assertIsNone(bake_state.acquire_bake_lock(self.dir))
        holder.send_signal(signal.SIGKILL)
        holder.wait()
        lock = bake_state.acquire_bake_lock(self.dir)
        self.assertIsNotNone(lock)
        lock.close()


if __name__ == "__main__":
    unittest.main()
