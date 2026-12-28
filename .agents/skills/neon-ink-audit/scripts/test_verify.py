# /// script
# requires-python = ">=3.11"
# dependencies = ["pillow>=11,<14", "pydantic>=2.10,<3"]
# ///
"""Run with uv run test_verify.py and the NODE_PATH from references/report.md."""
import json
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from PIL import Image

SKILL = Path(__file__).resolve().parents[1]
SVG = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10"><text x="1" y="5">{}</text></svg>'


class VerifyTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.skill = self.root / "skill"
        shutil.copytree(SKILL, self.skill, ignore=shutil.ignore_patterns("__pycache__"))
        for name in ("captures", "art", "proposals"):
            (self.root / name).mkdir()
        example = (SKILL / "references/report.md").read_text()
        data = json.loads(example.split("```json")[1].split("```")[0])
        screen = data["screens"][0]
        for key in ("quick-empty", "launch"):
            Image.new("RGB", (1280, 940)).save(self.root / f"captures/{key}.png")
        # Opposite corners, so neither crop has a reason to reach the other box.
        screen["findings"][0].update(box=[20, 20, 80, 40], witness=[1100, 860, 80, 40])
        data["plan"] = dict(
            label="Next", title="Plan", intro="Later", steps=[dict(title="Step", text="Text")],
            concepts=[dict(key=key, title="Same title", idea="Idea") for key in ("first", "second")],
        )
        for key in ("first", "second"):
            (self.root / f"proposals/{key}.svg").write_text(SVG.format(key))
        (self.root / "audit.json").write_text(json.dumps(data))

    def verify(self, *mutation):
        if mutation:
            script = self.skill / "assets/report.js"
            text = script.read_text()
            self.assertEqual(text.count(mutation[0]), 1)
            script.write_text(text.replace(*mutation))
        out = self.root / "result"
        subprocess.run(
            [sys.executable, "-B", self.skill / "scripts/audit.py", "build", self.root, "--out", out],
            check=True, capture_output=True,
        )
        return subprocess.run(
            ["node", self.skill / "scripts/verify.cjs", self.root, out], capture_output=True, text=True,
        )

    def test_accepts_a_report_with_a_multiline_finding_title(self):
        path = self.root / "audit.json"
        data = json.loads(path.read_text())
        data["screens"][-1]["findings"][-1]["title"] = "Missing\nbutton"
        path.write_text(json.dumps(data))
        result = self.verify()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_rejects_the_first_drawing_for_every_concept(self):
        result = self.verify("proposed ? study(key)", "proposed ? study(plan.concepts[0].key)")
        self.assertEqual(result.returncode, 1)
        self.assertIn("Viewer shows the wrong design: second", result.stderr)

    def test_rejects_the_whole_capture_as_a_detail(self):
        result = self.verify('viewBox="${crop.join(" ")}"', 'viewBox="0 0 ${w} ${h}"')
        self.assertEqual(result.returncode, 1)
        self.assertIn("Detail includes the other marked area", result.stderr)


if __name__ == "__main__":
    unittest.main()
