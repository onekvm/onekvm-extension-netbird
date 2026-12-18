"""Exercise the NetBird release checker offline against a copy of the recipe."""

import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
RECIPES = Path("oe-recipes/recipes-onekvm/netbird")


class ReleaseTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = Path(directory.name)
        self.script = root / "scripts/check-netbird-version.py"
        self.script.parent.mkdir()
        shutil.copy(ROOT / "scripts" / self.script.name, self.script)
        source, = (ROOT / RECIPES).glob("onekvm-extension-netbird_*.bb")
        self.recipe = root / RECIPES / source.name
        self.recipe.parent.mkdir(parents=True)
        shutil.copy(source, self.recipe)
        self.version = self.recipe.stem.removeprefix("onekvm-extension-netbird_")
        major, minor, patch = self.version.split(".")
        self.next_version = f"{major}.{minor}.{int(patch) + 1}"

    def check(self, *args, version=None, revision="a" * 40):
        return subprocess.run(
            [sys.executable, self.script, *args],
            env={**os.environ, "UPSTREAM_VERSION": version or "v" + self.next_version,
                 "UPSTREAM_SRCREV": revision, "GITHUB_OUTPUT": ""},
            capture_output=True, text=True,
        )

    def test_upgrade_and_recheck(self):
        for args in (["--update"], [], ["--update"]):
            result = self.check(*args)
            self.assertEqual(result.returncode, 0, result.stderr)
        updated = self.recipe.with_name(f"onekvm-extension-netbird_{self.next_version}.bb")
        self.assertEqual(list(self.recipe.parent.glob("*.bb")), [updated])
        self.assertIn('SRCREV_upstream = "' + "a" * 40 + '"', updated.read_text())
        self.assertIn('PE = "1"', updated.read_text())
        self.assertIn('netbird (= ${EXTENDPKGV})', updated.read_text())
        self.assertEqual(self.check("--print-version").stdout.strip(), self.next_version)

    def test_pinned_checks_revision_independently_of_latest_release(self):
        self.assertIn("SRCREV_upstream", self.check("--pinned").stderr)
        self.assertEqual(self.check("--update", version=self.version).returncode, 0)
        self.assertEqual(self.check("--pinned").returncode, 0)
        self.assertIn("version is", self.check().stderr)

    def test_refuse_downgrade(self):
        original = self.recipe.read_bytes()
        result = self.check("--update", version="0.0.0")
        self.assertIn("refusing to downgrade", result.stderr)
        self.assertEqual(self.recipe.read_bytes(), original)

    def test_refuse_ambiguous_recipe(self):
        self.recipe.with_name(f"onekvm-extension-netbird_{self.next_version}.bb").touch()
        result = self.check("--update")
        self.assertIn("expected one NetBird recipe", result.stderr)
        self.assertTrue(self.recipe.exists())

    def test_invalid_release_cannot_modify_recipe(self):
        original = self.recipe.read_bytes()
        for options in ({"version": "v1.0.0-rc.1"}, {"revision": "not-a-commit"}):
            with self.subTest(options=options):
                result = self.check("--update", **options)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(self.recipe.read_bytes(), original)

    def test_reject_conflicting_version_sources(self):
        original = self.recipe.read_text()
        for extra in ('PV = "1.0.0"', 'SRCREV_upstream = "' + "b" * 40 + '"'):
            with self.subTest(extra=extra):
                self.recipe.write_text(original + "\n" + extra + "\n")
                self.assertNotEqual(self.check("--print-version").returncode, 0)
